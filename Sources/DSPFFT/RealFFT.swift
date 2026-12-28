// RealFFT - Forward and inverse FFT of a real signal of even length N, in
// single or double precision (`RealFFT<Float>`, `RealFFT<Double>`).
//
//   forward: the unscaled DFT X[k] = Σ x[n]·e^(-2πi·kn/N) for k = 0...N/2
//            (N/2 + 1 bins), as separate real and imaginary parts. The
//            imaginary parts of bin 0 and bin N/2 are always 0.
//   inverse: bins 0...N/2 back to N samples, unscaled, so
//            inverse(forward(x)) = N·x.
//
// The backend is vDSP on Apple systems and FFTW elsewhere, or everywhere
// with the `FFTW` package trait. Both precisions use the same backend.
//
// The bin-by-bin form above costs vDSP a conversion (it packs N/2 bins,
// scaled by 2) and FFTW a copy. Work that only combines whole spectra
// (convolution) should use `FFTSpectra` instead, which keeps each backend's
// own layout and transforms straight into and out of it.
//
// Creating a RealFFT allocates and plans, so do it off the IO thread.
// `forward` and `inverse` neither allocate nor lock, so they are safe on the
// IO thread. A RealFFT is a value: copies share the immutable plan, and each
// has its own scratch buffer (copied on write, so a copy allocates the first
// time it transforms).

/// A sample type RealFFT transforms: `Float` or `Double`.
public protocol FFTScalar: BinaryFloatingPoint, BitwiseCopyable, Sendable {}

extension Float: FFTScalar {}
extension Double: FFTScalar {}

/// One backend's transform of one length and precision. The backends work
/// on whole vectors, so calls through this protocol cost a dispatch per
/// transform, not per sample.
///
/// An engine is immutable, so any number of threads can use one at once.
/// The transforms work in the caller's `scratch`: `scratchLength` scalars,
/// whose contents mean nothing between calls.
///
/// The transform and product methods here and in RealFFT are `@specialized`
/// for both precisions: run as unspecialized generics, their span and closure
/// steps cost metadata lookups and retains on every call, which is
/// noticeable for short blocks.
protocol FFTEngine<Scalar>: AnyObject, Sendable {
  associatedtype Scalar: FFTScalar
  /// Scalars of scratch space each transform needs.
  var scratchLength: Int { get }
  func forward(
    _ input: Span<Scalar>, real: inout MutableSpan<Scalar>, imag: inout MutableSpan<Scalar>,
    scratch: inout MutableSpan<Scalar>)
  func inverse(
    real: Span<Scalar>, imag: Span<Scalar>, into output: inout MutableSpan<Scalar>,
    scratch: inout MutableSpan<Scalar>)

  // Native layout (see FFTSpectra). Spans of spectra hold exactly
  // `spectrumStride` scalars; RealFFT checks every count.

  /// Scalars one native spectrum occupies, padding included.
  var spectrumStride: Int { get }
  /// `inverse(forward(a) · forward(b)) · productScale` is the circular
  /// convolution of `a` and `b`.
  var productScale: Scalar { get }
  /// `input` (at most N samples) zero-padded to N, into `spectrum`.
  func forward(
    _ input: Span<Scalar>, spectrum: inout MutableSpan<Scalar>,
    scratch: inout MutableSpan<Scalar>)
  /// `spectrum` back to N samples. May overwrite `spectrum`.
  func inverse(
    spectrum: inout MutableSpan<Scalar>, into output: inout MutableSpan<Scalar>,
    scratch: inout MutableSpan<Scalar>)
  /// `z = x · y`, or `z += x · y` when `accumulate`, bin by bin.
  func multiply(
    _ x: Span<Scalar>, _ y: Span<Scalar>, into z: inout MutableSpan<Scalar>, accumulate: Bool)
  /// `z = Σ x[(newest − s) mod ring] · y[s]` for `s < terms`, where `x`
  /// holds `ring` spectra and `y` at least `terms`, back to back.
  func multiplySum(
    ring x: Span<Scalar>, count ring: Int, newest: Int, by y: Span<Scalar>, terms: Int,
    into z: inout MutableSpan<Scalar>)
}

public enum RealFFTError: Error, Equatable, CustomStringConvertible {
  case unsupportedLength(Int)

  public var description: String {
    switch self {
    case .unsupportedLength(let n):
      "RealFFT: unsupported length \(n) for the \(FFTBackend.name) backend"
    }
  }
}

public struct RealFFT<Scalar: FFTScalar>: Sendable {
  /// Time-domain length N.
  public let length: Int
  /// Number of complex bins, N/2 + 1.
  public var spectrumLength: Int { length / 2 + 1 }

  let engine: any FFTEngine<Scalar>
  var scratch: [Scalar]

  /// Name of the backend in use, `"vDSP"` or `"FFTW"`.
  public static var backendName: String { FFTBackend.name }

  public init(length: Int) throws {
    guard Self.isSupported(length: length),
      let engine = FFTBackend.engine(Scalar.self, length: length)
    else {
      throw RealFFTError.unsupportedLength(length)
    }
    self.length = length
    self.engine = engine
    scratch = [Scalar](repeating: 0, count: engine.scratchLength)
  }

  /// Whether the backend can transform `length` samples. FFTW handles any
  /// even length; vDSP handles f·2^k for f in {1, 3, 5, 15} and k >= 4.
  public static func isSupported(length: Int) -> Bool {
    length >= 2 && length % 2 == 0 && FFTBackend.isSupported(length: length)
  }

  /// The smallest length at least `n` that the backend transforms quickly.
  public static func goodLength(atLeast n: Int) -> Int {
    var candidate = max(2, n)
    while !(isSupported(length: candidate) && FFTBackend.isFast(length: candidate)) {
      candidate += 1
    }
    return candidate
  }

  /// Transforms `input` (N samples) into `real` and `imag` (N/2 + 1 each).
  @specialized(where Scalar == Double)
  @specialized(where Scalar == Float)
  public mutating func forward(
    _ input: Span<Scalar>, real: inout MutableSpan<Scalar>, imag: inout MutableSpan<Scalar>
  ) {
    precondition(input.count == length, "RealFFT.forward: input must have \(length) samples")
    precondition(
      real.count == spectrumLength && imag.count == spectrumLength,
      "RealFFT.forward: output must have \(spectrumLength) bins")
    let engine = engine
    var work = scratch.mutableSpan
    engine.forward(input, real: &real, imag: &imag, scratch: &work)
  }

  /// Transforms `real` and `imag` (N/2 + 1 bins each) into `output` (N
  /// samples), scaled by N. The imaginary parts of bin 0 and bin N/2 are
  /// ignored.
  @specialized(where Scalar == Double)
  @specialized(where Scalar == Float)
  public mutating func inverse(
    real: Span<Scalar>, imag: Span<Scalar>, into output: inout MutableSpan<Scalar>
  ) {
    precondition(
      real.count == spectrumLength && imag.count == spectrumLength,
      "RealFFT.inverse: input must have \(spectrumLength) bins")
    precondition(output.count == length, "RealFFT.inverse: output must have \(length) samples")
    let engine = engine
    var work = scratch.mutableSpan
    engine.inverse(real: real, imag: imag, into: &output, scratch: &work)
  }
}

/// Set `range` of `span` to 0.
@inline(__always)
func zero<T: FFTScalar>(_ span: inout MutableSpan<T>, _ range: Range<Int>) {
  for i in range { span[i] = 0 }
}

/// 2·3·5·7-smooth: the lengths FFTW transforms fastest.
func isSmooth(_ n: Int) -> Bool {
  var m = n
  for p in [2, 3, 5, 7] {
    while m % p == 0 { m /= p }
  }
  return m == 1
}
