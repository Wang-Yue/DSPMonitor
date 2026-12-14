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
  /// Bins per segment (`fftLength / 2 + 1`).
  public let bins: Int
  /// Segment `s` occupies `s * bins ..< (s + 1) * bins`. Scaled by
  /// `1 / fftLength`, which cancels the gain of the unscaled inverse FFT.
  let real: [Double]
  let imag: [Double]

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
    bins = fft.spectrumLength
    var real = [Double](repeating: 0, count: segments * bins)
    var imag = [Double](repeating: 0, count: segments * bins)
    var block = [Double](repeating: 0, count: fftLength)
    var blockReal = [Double](repeating: 0, count: bins)
    var blockImag = [Double](repeating: 0, count: bins)
    let scale = 1 / Double(fftLength)
    for s in 0..<segments {
      for i in block.indices { block[i] = 0 }
      let start = s * segmentLength
      for i in 0..<min(segmentLength, taps.count - start) {
        block[i] = taps[start + i] * scale
      }
      var r = blockReal.mutableSpan
      var m = blockImag.mutableSpan
      fft.forward(block.span, real: &r, imag: &m)
      for k in 0..<bins {
        real[s * bins + k] = blockReal[k]
        imag[s * bins + k] = blockImag[k]
      }
    }
    self.real = real
    self.imag = imag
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
  /// Not reentrant; this filter is its only user.
  private let fft: RealFFT<Double>
  /// Spectra of past input blocks, `kernel.bins` per slot; slot `newest` is
  /// the latest.
  private var historyReal: [Double]
  private var historyImag: [Double]
  private var newest = 0
  private var block: [Double]
  private var sumReal: [Double]
  private var sumImag: [Double]
  private var result: [Double]
  /// Second half of the last inverse transform, added to the next output.
  private var overlap: [Double]

  public init(kernel: ConvolutionKernel) throws {
    self.kernel = kernel
    fft = try RealFFT<Double>(length: kernel.fftLength)
    historyReal = [Double](repeating: 0, count: kernel.segments * kernel.bins)
    historyImag = historyReal
    block = [Double](repeating: 0, count: kernel.fftLength)
    sumReal = [Double](repeating: 0, count: kernel.bins)
    sumImag = sumReal
    result = block
    overlap = [Double](repeating: 0, count: kernel.segmentLength)
  }

  public mutating func process(_ samples: inout MutableSpan<PrcFmt>) {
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
    newest = newest + 1 == kernel.segments ? 0 : newest + 1
    Self.convolve(
      &samples, start: start, count: count, kernel: kernel, fft: fft, newest: newest,
      block: &block, historyReal: &historyReal, historyImag: &historyImag,
      sumReal: &sumReal, sumImag: &sumImag, result: &result, overlap: &overlap)
  }

  /// The work of `processBlock`, with every buffer passed separately so
  /// their spans can be open at the same time.
  private static func convolve(
    _ samples: inout MutableSpan<PrcFmt>, start: Int, count: Int,
    kernel: ConvolutionKernel, fft: RealFFT<Double>, newest: Int,
    block: inout [Double], historyReal: inout [Double], historyImag: inout [Double],
    sumReal: inout [Double], sumImag: inout [Double], result: inout [Double],
    overlap: inout [Double]
  ) {
    let n = kernel.segmentLength
    let bins = kernel.bins
    let segments = kernel.segments
    let slot = newest * bins
    var sr = sumReal.mutableSpan
    var si = sumImag.mutableSpan

    // 1. Transform the zero-padded block into history slot `newest`.
    do {
      var b = block.mutableSpan
      for i in 0..<count { b[i] = samples[start + i] }
      for i in count..<b.count { b[i] = 0 }
    }
    fft.forward(block.span, real: &sr, imag: &si)
    do {
      var hr = historyReal.mutableSpan
      var hi = historyImag.mutableSpan
      for k in 0..<bins {
        hr[slot + k] = sr[k]
        hi[slot + k] = si[k]
      }
    }

    // 2. Multiply-accumulate: the block `s` blocks ago times segment `s`.
    let hr = historyReal.span
    let hi = historyImag.span
    let cr = kernel.real.span
    let ci = kernel.imag.span
    for k in 0..<bins {
      let xr = hr[slot + k]
      let xi = hi[slot + k]
      sr[k] = xr * cr[k] - xi * ci[k]
      si[k] = xr * ci[k] + xi * cr[k]
    }
    var h = newest
    for s in 1..<max(1, segments) {
      h = h == 0 ? segments - 1 : h - 1
      let x = h * bins
      let c = s * bins
      for k in 0..<bins {
        let xr = hr[x + k]
        let xi = hi[x + k]
        let yr = cr[c + k]
        let yi = ci[c + k]
        sr[k] += xr * yr - xi * yi
        si[k] += xr * yi + xi * yr
      }
    }

    // 3. Back to time, then overlap-add.
    var out = result.mutableSpan
    fft.inverse(real: sumReal.span, imag: sumImag.span, into: &out)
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
    for i in historyReal.indices {
      historyReal[i] = source.historyReal[i]
      historyImag[i] = source.historyImag[i]
    }
    newest = source.newest
  }
}
