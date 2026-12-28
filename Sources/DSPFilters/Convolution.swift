import DSPAudio
import DSPConfig
import DSPFFT

/// The transformed impulse response of a convolution filter: the response
/// cut into segments of `segmentLength` taps, each zero-padded to
/// `fftLength` and transformed. Read-only once built, so every channel
/// using the same response can share one.
public struct ConvolutionKernel: Sendable {
  public let segmentLength: Int
  public let fftLength: Int
  public let segments: Int
  /// Spectrum `s` is segment `s`, in the FFT backend's native layout and
  /// scaled by its `productScale`, so a product with an input block's
  /// spectrum transforms back to the exact convolution.
  let spectra: FFTSpectra<Sample>

  /// Transforms `taps` for blocks of `segmentLength` samples. Not for the
  /// IO thread.
  public init(taps: [Double], segmentLength: Int) throws {
    guard segmentLength > 0 else {
      throw ConfigError.invalidFilter("Convolution needs a positive chunk size")
    }
    guard !taps.isEmpty else {
      throw ConfigError.invalidFilter("Conv filter has no coefficients")
    }
    let fftLength = RealFFT<Sample>.goodLength(atLeast: 2 * segmentLength)
    let fft = try RealFFT<Sample>(length: fftLength)
    self.segmentLength = segmentLength
    self.fftLength = fftLength
    segments = (taps.count + segmentLength - 1) / segmentLength
    var spectra = fft.makeSpectra(count: segments)
    var segment = [Sample](repeating: 0, count: segmentLength)
    let scale = fft.productScale
    for s in 0..<segments {
      let start = s * segmentLength
      let count = min(segmentLength, taps.count - start)
      for i in 0..<count { segment[i] = Sample(taps[start + i]) * scale }
      fft.forward(segment.span.extracting(0..<count), into: &spectra, at: s)
    }
    self.spectra = spectra
  }
}

/// Builds each distinct convolution kernel once while a pipeline is built,
/// so the channels of a step (and repeated uses of one filter) share the
/// transform instead of reading and transforming the response again.
///
/// Lives for one build only: a file read in an earlier build may have
/// changed since.
public final class ConvolutionKernelCache {
  private var kernels: [Key: ConvolutionKernel] = [:]

  private struct Key: Hashable {
    var parameters: ConvParameters
    var segmentLength: Int
  }

  public init() {}

  public func kernel(_ parameters: ConvParameters, segmentLength: Int) throws
    -> ConvolutionKernel
  {
    let key = Key(parameters: parameters, segmentLength: segmentLength)
    if let kernel = kernels[key] { return kernel }
    let kernel = try ConvolutionKernel(
      taps: ImpulseResponse.coefficients(parameters), segmentLength: segmentLength)
    kernels[key] = kernel
    return kernel
  }
}

/// A `Conv` filter: uniformly partitioned overlap-add FIR convolution.
///
/// The input is cut into blocks of `segmentLength` samples, each
/// zero-padded and transformed once. The spectra of the last `segments`
/// blocks are kept in a ring; the output spectrum pairs the newest block
/// with segment 0 of the response, the one before with segment 1, and so
/// on. Its inverse transform covers two blocks: the first is output now
/// (plus the tail carried from the previous block), the second is carried
/// to the next.
///
/// Calls may carry any number of samples. A call that fills exactly one
/// block takes the path above. Shorter calls fill a block bit by bit: when
/// one starts, what the finished blocks contribute to it is worked out
/// once, and every call then adds what the block so far, convolved with
/// segment 0, gives for its own samples. Each call costs a transform pair
/// more that way, but the result is the same as with whole blocks.
///
/// The latency is zero: each output sample depends only on input up to it.
/// All buffers are allocated when the filter is built.
public struct ConvolutionFilter: Filter {
  public let kernel: ConvolutionKernel
  /// Not reentrant, so copied on write like the buffers: a copy of the
  /// filter makes its own before it first processes (see `process`). That
  /// keeps each one with a single user, which makes sending it safe.
  nonisolated(unsafe) private var fft: RealFFT<Sample>
  /// Spectra of past input blocks, one per kernel segment; `newest` is the
  /// latest (while a block is being filled: that block so far).
  private var history: FFTSpectra<Sample>
  private var newest = 0
  /// The output spectrum being accumulated (scratch).
  private var sum: FFTSpectra<Sample>
  /// Inverse transform of `sum`: two blocks.
  private var result: [Sample]
  /// Second half of the last inverse transform, added to the next output.
  private var overlap: [Sample]
  /// Samples of the block being filled; `filled` of them so far.
  private var pending: [Sample]
  private var filled = 0
  /// While a block is being filled: what the finished blocks add to it,
  /// tail included (`base`), and to the block after it (`pastTail`).
  private var base: [Sample]
  private var pastTail: [Sample]

  public init(kernel: ConvolutionKernel) throws {
    self.kernel = kernel
    let fft = try RealFFT<Sample>(length: kernel.fftLength)
    unsafe self.fft = fft
    history = fft.makeSpectra(count: kernel.segments)
    sum = fft.makeSpectra(count: 1)
    result = [Sample](repeating: 0, count: kernel.fftLength)
    overlap = [Sample](repeating: 0, count: kernel.segmentLength)
    pending = [Sample](repeating: 0, count: kernel.segmentLength)
    base = [Sample](repeating: 0, count: kernel.segmentLength)
    pastTail = [Sample](repeating: 0, count: kernel.segmentLength)
  }

  public mutating func process(_ samples: inout MutableSpan<Sample>) {
    if unsafe !isKnownUniquelyReferenced(&fft) {
      // The length was accepted when this filter was built.
      unsafe fft = try! RealFFT<Sample>(length: kernel.fftLength)
    }
    let n = kernel.segmentLength
    var start = 0
    while start < samples.count {
      let count = min(n - filled, samples.count - start)
      if filled == 0 && count == n {
        processBlock(&samples, start: start)
      } else {
        processPart(&samples, start: start, count: count)
      }
      start += count
    }
  }

  /// One whole block, starting on a block boundary.
  private mutating func processBlock(_ samples: inout MutableSpan<Sample>, start: Int) {
    let n = kernel.segmentLength
    newest = newest + 1 == kernel.segments ? 0 : newest + 1
    let fft = unsafe fft

    // 1. Transform the block into history slot `newest`.
    fft.forward(samples.span.extracting(start..<start + n), into: &history, at: newest)

    // 2. Multiply-accumulate: the block `s` blocks ago times segment `s`.
    fft.multiplySum(ring: history, newest: newest, by: kernel.spectra, into: &sum, 0)

    // 3. Back to time, then overlap-add.
    Self.overlapAdd(
      &samples, start: start, segmentLength: n, fft: fft, sum: &sum, result: &result,
      overlap: &overlap)
  }

  private static func overlapAdd(
    _ samples: inout MutableSpan<Sample>, start: Int, segmentLength n: Int,
    fft: RealFFT<Sample>, sum: inout FFTSpectra<Sample>, result: inout [Sample],
    overlap: inout [Sample]
  ) {
    var out = result.mutableSpan
    fft.inverse(&sum, at: 0, into: &out)
    var tail = overlap.mutableSpan
    for i in 0..<n { samples[start + i] = out[i] + tail[i] }
    for i in 0..<n { tail[i] = out[n + i] }
  }

  /// `count` samples that continue the block being filled, without going
  /// past its end.
  private mutating func processPart(
    _ samples: inout MutableSpan<Sample>, start: Int, count: Int
  ) {
    let n = kernel.segmentLength
    let fft = unsafe fft
    if filled == 0 { beginBlock() }
    let at = filled
    do {
      var block = pending.mutableSpan
      for i in 0..<count { block[at + i] = samples[start + i] }
    }
    filled += count

    // The block so far, zero-padded, is its spectrum in the ring; times
    // segment 0 it gives the new samples' share of the current block.
    fft.forward(pending.span.extracting(0..<filled), into: &history, at: newest)
    fft.multiply(history, newest, by: kernel.spectra, 0, into: &sum, 0)
    let done = filled == n
    if done { filled = 0 }
    Self.addPart(
      &samples, start: start, count: count, at: at, segmentLength: n, done: done, fft: fft,
      sum: &sum, result: &result, base: base, pastTail: pastTail, overlap: &overlap)
  }

  /// Output `count` samples of the block being filled, from position `at`:
  /// the finished blocks' share plus the inverse of `sum`. With `done`,
  /// also set the tail for the next block.
  private static func addPart(
    _ samples: inout MutableSpan<Sample>, start: Int, count: Int, at: Int,
    segmentLength n: Int, done: Bool, fft: RealFFT<Sample>, sum: inout FFTSpectra<Sample>,
    result: inout [Sample], base: [Sample], pastTail: [Sample], overlap: inout [Sample]
  ) {
    var out = result.mutableSpan
    fft.inverse(&sum, at: 0, into: &out)
    let past = base.span
    for i in 0..<count { samples[start + i] = past[at + i] + out[at + i] }
    guard done else { return }
    // Block done: its spectrum stays in the ring, and the next block gets
    // its tail plus that of the older blocks.
    var tail = overlap.mutableSpan
    let older = pastTail.span
    for i in 0..<n { tail[i] = older[i] + out[n + i] }
  }

  /// Start filling a block: work out what the finished blocks add to it
  /// and to the one after it.
  private mutating func beginBlock() {
    let fft = unsafe fft
    newest = newest + 1 == kernel.segments ? 0 : newest + 1
    // With the new block still empty, the sum covers only older blocks.
    history.clear(newest)
    fft.multiplySum(ring: history, newest: newest, by: kernel.spectra, into: &sum, 0)
    Self.splitPast(
      segmentLength: kernel.segmentLength, fft: fft, sum: &sum, result: &result,
      overlap: overlap, base: &base, pastTail: &pastTail)
  }

  private static func splitPast(
    segmentLength n: Int, fft: RealFFT<Sample>, sum: inout FFTSpectra<Sample>,
    result: inout [Sample], overlap: [Sample], base: inout [Sample], pastTail: inout [Sample]
  ) {
    var out = result.mutableSpan
    fft.inverse(&sum, at: 0, into: &out)
    var now = base.mutableSpan
    var next = pastTail.mutableSpan
    let tail = overlap.span
    for i in 0..<n {
      now[i] = out[i] + tail[i]
      next[i] = out[n + i]
    }
  }

  /// Continue from `source` after a rebuild. The pending tail (and a
  /// partly filled block) carries over whenever the block length is the
  /// same; the input history only when the segment count matches too (it
  /// is indexed by segment). Allocation-free.
  mutating func takeState(from source: ConvolutionFilter) {
    guard source.kernel.segmentLength == kernel.segmentLength,
      source.kernel.fftLength == kernel.fftLength
    else { return }
    for i in overlap.indices {
      overlap[i] = source.overlap[i]
      pending[i] = source.pending[i]
      base[i] = source.base[i]
      pastTail[i] = source.pastTail[i]
    }
    filled = source.filled
    guard source.kernel.segments == kernel.segments else {
      // The block being filled has no slot here yet: start one, keeping
      // what the old blocks add to it.
      if filled > 0 {
        newest = 0
        history.clear(0)
      }
      return
    }
    history.copy(from: source.history)
    newest = source.newest
  }
}
