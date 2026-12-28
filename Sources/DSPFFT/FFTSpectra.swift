// FFTSpectra - Spectra of one RealFFT, kept in the backend's own layout.
//
// The bin-by-bin `forward`/`inverse` of RealFFT convert every transform to
// N/2 + 1 split bins. Work that only combines whole spectra never needs
// that form: fast convolution transforms a block, multiplies it by stored
// spectra, sums and transforms back. FFTSpectra lets it do all of that in
// whatever layout the backend reads and writes natively:
//
//   vDSP: N/2 split bins, the Nyquist bin's real part in place of bin 0's
//         imaginary part, scaled by 2.
//   FFTW: N/2 + 1 split bins.
//
// Both are split (real parts, then imaginary parts), which is what the
// multiply loops run fastest on; see SplitSpectrumMath.
//
// The layout and scale stay private. What callers rely on is the product
// rule: for signals a and b of N samples,
//
//   inverse(forward(a) · forward(b)) · productScale = a ⊛ b
//
// (circular convolution), so scaling one operand by `productScale` once,
// for example a filter's response when it is built, makes the result exact.
//
// Storage is a plain array, so FFTSpectra is a value type like the filters
// that own it. Every operation is allocation-free and lock-free.

/// A fixed number of spectra of one `RealFFT` length, in the backend's
/// native layout. Create with `RealFFT.makeSpectra(count:)`; all start at 0.
public struct FFTSpectra<Scalar: FFTScalar>: Sendable {
  /// Time-domain length N of the transform the spectra belong to.
  public let length: Int
  /// Number of spectra.
  public let count: Int
  /// Scalars per spectrum in `storage`.
  let stride: Int
  /// Spectrum `i` occupies `i * stride ..< (i + 1) * stride`.
  var storage: [Scalar]

  init(length: Int, count: Int, stride: Int) {
    precondition(count >= 0, "FFTSpectra: negative count")
    self.length = length
    self.count = count
    self.stride = stride
    storage = [Scalar](repeating: 0, count: count * stride)
  }

  /// Copy every spectrum of `source`, which must have the same length and
  /// count. Allocation-free when `self` is uniquely referenced.
  public mutating func copy(from source: FFTSpectra<Scalar>) {
    precondition(
      source.length == length && source.count == count,
      "FFTSpectra.copy: shapes differ")
    var to = storage.mutableSpan
    let from = source.storage.span
    for i in 0..<from.count { to[i] = from[i] }
  }

  /// Set spectrum `index` to 0.
  public mutating func clear(_ index: Int) {
    let range = bounds(index)
    var to = storage.mutableSpan
    for i in range { to[i] = 0 }
  }

  /// Calls `body` with spectrum `index`.
  mutating func withSpectrum<R>(_ index: Int, _ body: (inout MutableSpan<Scalar>) -> R) -> R {
    let range = bounds(index)
    return storage.withUnsafeMutableBufferPointer { buffer in
      var spectrum = unsafe buffer.extracting(range).mutableSpan
      return body(&spectrum)
    }
  }

  func bounds(_ index: Int) -> Range<Int> {
    precondition(index >= 0 && index < count, "FFTSpectra: index \(index) out of 0..<\(count)")
    return index * stride..<(index + 1) * stride
  }
}

extension RealFFT {
  /// `count` zero spectra in this transform's native layout. Allocates.
  public func makeSpectra(count: Int) -> FFTSpectra<Scalar> {
    FFTSpectra(length: length, count: count, stride: engine.spectrumStride)
  }

  /// The factor that turns the inverse of a product of two native spectra
  /// into the circular convolution of their signals (see FFTSpectra).
  public var productScale: Scalar { engine.productScale }

  /// Transforms `input` (at most N samples, zero-padded to N) into
  /// spectrum `index` of `spectra`.
  @specialized(where Scalar == Double)
  @specialized(where Scalar == Float)
  public mutating func forward(
    _ input: Span<Scalar>, into spectra: inout FFTSpectra<Scalar>, at index: Int
  ) {
    check(spectra)
    precondition(input.count <= length, "RealFFT.forward: input exceeds \(length) samples")
    let engine = engine
    var work = scratch.mutableSpan
    spectra.withSpectrum(index) { engine.forward(input, spectrum: &$0, scratch: &work) }
  }

  /// Transforms spectrum `index` of `spectra` into `output` (N samples).
  /// The spectrum is used as scratch: its contents afterwards are undefined.
  @specialized(where Scalar == Double)
  @specialized(where Scalar == Float)
  public mutating func inverse(
    _ spectra: inout FFTSpectra<Scalar>, at index: Int, into output: inout MutableSpan<Scalar>
  ) {
    check(spectra)
    precondition(output.count == length, "RealFFT.inverse: output must have \(length) samples")
    let engine = engine
    var work = scratch.mutableSpan
    spectra.withSpectrum(index) { engine.inverse(spectrum: &$0, into: &output, scratch: &work) }
  }

  /// Spectrum `k` of `z` becomes spectrum `i` of `x` times spectrum `j` of
  /// `y`, bin by bin.
  @specialized(where Scalar == Double)
  @specialized(where Scalar == Float)
  public func multiply(
    _ x: FFTSpectra<Scalar>, _ i: Int, by y: FFTSpectra<Scalar>, _ j: Int,
    into z: inout FFTSpectra<Scalar>, _ k: Int
  ) {
    multiply(x, i, y, j, &z, k, accumulate: false)
  }

  /// Spectrum `i` of `x` times spectrum `j` of `y`, bin by bin, added to
  /// spectrum `k` of `z`.
  public func multiplyAdd(
    _ x: FFTSpectra<Scalar>, _ i: Int, by y: FFTSpectra<Scalar>, _ j: Int,
    into z: inout FFTSpectra<Scalar>, _ k: Int
  ) {
    multiply(x, i, y, j, &z, k, accumulate: true)
  }

  /// Spectrum `k` of `z` becomes the sum, over every spectrum `y[s]` of
  /// `y`, of `y[s]` times `x[(newest − s) mod x.count]`: `x` read as a ring
  /// of past spectra, newest first. This is the whole multiply-accumulate of
  /// a partitioned convolution (`x` the input blocks, `y` the response's
  /// segments) in one call, which costs far less than one `multiplyAdd` per
  /// segment. `x` needs at least as many spectra as `y`.
  @specialized(where Scalar == Double)
  @specialized(where Scalar == Float)
  public func multiplySum(
    ring x: FFTSpectra<Scalar>, newest: Int, by y: FFTSpectra<Scalar>,
    into z: inout FFTSpectra<Scalar>, _ k: Int
  ) {
    check(x)
    check(y)
    check(z)
    precondition(y.count > 0 && x.count >= y.count, "RealFFT.multiplySum: ring too short")
    precondition(newest >= 0 && newest < x.count, "RealFFT.multiplySum: newest out of range")
    z.withSpectrum(k) {
      engine.multiplySum(
        ring: x.storage.span, count: x.count, newest: newest, by: y.storage.span,
        terms: y.count, into: &$0)
    }
  }

  @specialized(where Scalar == Double)
  @specialized(where Scalar == Float)
  private func multiply(
    _ x: FFTSpectra<Scalar>, _ i: Int, _ y: FFTSpectra<Scalar>, _ j: Int,
    _ z: inout FFTSpectra<Scalar>, _ k: Int, accumulate: Bool
  ) {
    check(x)
    check(y)
    check(z)
    let xs = x.storage.span.extracting(x.bounds(i))
    let ys = y.storage.span.extracting(y.bounds(j))
    z.withSpectrum(k) { engine.multiply(xs, ys, into: &$0, accumulate: accumulate) }
  }

  private func check(_ spectra: borrowing FFTSpectra<Scalar>) {
    precondition(
      spectra.length == length,
      "RealFFT: spectra of length \(spectra.length) used with a length \(length) transform")
  }
}
