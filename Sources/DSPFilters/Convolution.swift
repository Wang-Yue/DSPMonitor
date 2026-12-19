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
  let spectra: FFTSpectra<Double>

  /// Transforms `taps` for blocks of `segmentLength` samples. Not for the
  /// IO thread.
  public init(taps: [Double], segmentLength: Int) throws {
    guard segmentLength > 0 else {
      throw ConfigError.invalidFilter("Convolution needs a positive chunk size")
    }
    guard !taps.isEmpty else {
      throw ConfigError.invalidFilter("Conv filter has no coefficients")
    }
    let fftLength = RealFFT<Double>.goodLength(atLeast: 2 * segmentLength)
    let fft = try RealFFT<Double>(length: fftLength)
    self.segmentLength = segmentLength
    self.fftLength = fftLength
    segments = (taps.count + segmentLength - 1) / segmentLength
    var spectra = fft.makeSpectra(count: segments)
    var segment = [Double](repeating: 0, count: segmentLength)
    let scale = fft.productScale
    for s in 0..<segments {
      let start = s * segmentLength
      let count = min(segmentLength, taps.count - start)
      for i in 0..<count { segment[i] = taps[start + i] * scale }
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
/// Every block of up to `segmentLength` input samples is zero-padded and
/// transformed once. The spectra of the last `segments` blocks are kept in a
/// ring; the output spectrum pairs the newest block with segment 0 of the
/// response, the one before with segment 1, and so on. Its inverse
/// transform covers two blocks: the first is output now (plus the tail
/// carried from the previous block), the second is carried to the next.
///
/// The latency is zero: each output block depends on the current input
/// block. All buffers are allocated when the filter is built.
public struct ConvolutionFilter: Filter {
  public let kernel: ConvolutionKernel
  /// Not reentrant, so copied on write like the buffers: a copy of the
  /// filter makes its own before it first processes (see `process`). That
  /// keeps each one with a single user, which makes sending it safe.
  nonisolated(unsafe) private var fft: RealFFT<Double>
  /// Spectra of past input blocks, one per kernel segment; `newest` is the
  /// latest.
  private var history: FFTSpectra<Double>
  private var newest = 0
  /// The output spectrum being accumulated (scratch).
  private var sum: FFTSpectra<Double>
  /// Inverse transform of `sum`: two blocks.
  private var result: [Double]
  /// Second half of the last inverse transform, added to the next output.
  private var overlap: [Double]

  public init(kernel: ConvolutionKernel) throws {
    self.kernel = kernel
    let fft = try RealFFT<Double>(length: kernel.fftLength)
    unsafe self.fft = fft
    history = fft.makeSpectra(count: kernel.segments)
    sum = fft.makeSpectra(count: 1)
    result = [Double](repeating: 0, count: kernel.fftLength)
    overlap = [Double](repeating: 0, count: kernel.segmentLength)
  }

  public mutating func process(_ samples: inout MutableSpan<PrcFmt>) {
    if unsafe !isKnownUniquelyReferenced(&fft) {
      // The length was accepted when this filter was built.
      unsafe fft = try! RealFFT<Double>(length: kernel.fftLength)
    }
    let n = kernel.segmentLength
    var start = 0
    while start < samples.count {
      let count = min(n, samples.count - start)
      processBlock(&samples, start: start, count: count)
      start += count
    }
  }

  /// One block of `count` (at most `segmentLength`) samples. A short block
  /// is treated as a full one followed by silence.
  private mutating func processBlock(_ samples: inout MutableSpan<PrcFmt>, start: Int, count: Int)
  {
    let n = kernel.segmentLength
    let segments = kernel.segments
    newest = newest + 1 == segments ? 0 : newest + 1
    let fft = unsafe fft

    // 1. Transform the zero-padded block into history slot `newest`.
    fft.forward(samples.span.extracting(start..<start + count), into: &history, at: newest)

    // 2. Multiply-accumulate: the block `s` blocks ago times segment `s`.
    fft.multiplySum(ring: history, newest: newest, by: kernel.spectra, into: &sum, 0)

    // 3. Back to time, then overlap-add.
    Self.overlapAdd(
      &samples, start: start, count: count, segmentLength: n, fft: fft, sum: &sum,
      result: &result, overlap: &overlap)
  }

  /// Step 3 of `processBlock`, with the buffers passed separately so their
  /// spans can be open at the same time.
  private static func overlapAdd(
    _ samples: inout MutableSpan<PrcFmt>, start: Int, count: Int, segmentLength n: Int,
    fft: RealFFT<Double>, sum: inout FFTSpectra<Double>, result: inout [Double],
    overlap: inout [Double]
  ) {
    var out = result.mutableSpan
    fft.inverse(&sum, at: 0, into: &out)
    var tail = overlap.mutableSpan
    for i in 0..<count { samples[start + i] = out[i] + tail[i] }
    for i in 0..<n { tail[i] = out[n + i] }
  }

  /// Continue from `source` after a rebuild. The pending tail carries over
  /// whenever the block length is the same; the input history only when the
  /// segment count matches too (it is indexed by segment). Allocation-free.
  mutating func takeState(from source: ConvolutionFilter) {
    guard source.kernel.segmentLength == kernel.segmentLength,
      source.kernel.fftLength == kernel.fftLength
    else { return }
    for i in overlap.indices { overlap[i] = source.overlap[i] }
    guard source.kernel.segments == kernel.segments else { return }
    history.copy(from: source.history)
    newest = source.newest
  }
}
