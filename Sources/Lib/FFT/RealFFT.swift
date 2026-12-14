// RealFFT - Forward and inverse FFT of a real signal of even length N.
//
//   forward: the unscaled DFT X[k] = Σ x[n]·e^(-2πi·kn/N) for k = 0...N/2
//            (N/2 + 1 bins), as separate real and imaginary parts. The
//            imaginary parts of bin 0 and bin N/2 are always 0.
//   inverse: bins 0...N/2 back to N samples, unscaled, so
//            inverse(forward(x)) = N·x.
//
// The backend is vDSP on Apple systems and FFTW elsewhere, or everywhere
// with the `FFTW` package trait.
//
// Creating a RealFFT allocates and plans, so do it off the IO thread.
// `forward` and `inverse` neither allocate nor lock, so they are safe on the
// IO thread. An instance owns its scratch buffers: use it from one thread at
// a time.

public enum RealFFTError: Error, Equatable, CustomStringConvertible {
  case unsupportedLength(Int)

  public var description: String {
    switch self {
    case .unsupportedLength(let n):
      "RealFFT: unsupported length \(n) for the \(RealFFT.backendName) backend"
    }
  }
}

public final class RealFFT: @unchecked Sendable {
  /// Time-domain length N.
  public let length: Int
  /// Number of complex bins, N/2 + 1.
  public var spectrumLength: Int { length / 2 + 1 }

  private let backend: FFTBackend

  /// Name of the backend in use, `"vDSP"` or `"FFTW"`.
  public static var backendName: String { FFTBackend.name }

  public init(length: Int) throws {
    guard Self.isSupported(length: length), let backend = FFTBackend(length: length) else {
      throw RealFFTError.unsupportedLength(length)
    }
    self.length = length
    self.backend = backend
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
  public func forward(
    _ input: Span<Double>, real: inout MutableSpan<Double>, imag: inout MutableSpan<Double>
  ) {
    precondition(input.count == length, "RealFFT.forward: input must have \(length) samples")
    precondition(
      real.count == spectrumLength && imag.count == spectrumLength,
      "RealFFT.forward: output must have \(spectrumLength) bins")
    backend.forward(input, real: &real, imag: &imag)
  }

  /// Transforms `real` and `imag` (N/2 + 1 bins each) into `output` (N
  /// samples), scaled by N. The imaginary parts of bin 0 and bin N/2 are
  /// ignored.
  public func inverse(
    real: Span<Double>, imag: Span<Double>, into output: inout MutableSpan<Double>
  ) {
    precondition(
      real.count == spectrumLength && imag.count == spectrumLength,
      "RealFFT.inverse: input must have \(spectrumLength) bins")
    precondition(output.count == length, "RealFFT.inverse: output must have \(length) samples")
    backend.inverse(real: real, imag: imag, into: &output)
  }
}

/// 2·3·5·7-smooth: the lengths FFTW transforms fastest.
func isSmooth(_ n: Int) -> Bool {
  var m = n
  for p in [2, 3, 5, 7] {
    while m % p == 0 { m /= p }
  }
  return m == 1
}
