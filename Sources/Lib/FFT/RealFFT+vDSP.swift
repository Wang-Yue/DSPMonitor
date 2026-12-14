// RealFFT backend on vDSP's real-to-complex DFT (Apple systems).
//
// vDSP takes the signal as N/2 complex values (even samples as the real
// part, odd samples as the imaginary part) and returns N/2 bins scaled by 2,
// with the real part of bin N/2 packed into the imaginary part of bin 0. The
// inverse takes the same packed layout and returns the signal scaled by N.

#if !FFTW && canImport(Accelerate)

  import Accelerate

  @safe final class FFTBackend {
    static let name = "vDSP"

    private let half: Int
    private let forwardSetup: vDSP_DFT_SetupD
    private let inverseSetup: vDSP_DFT_SetupD
    private let inReal: UnsafeMutablePointer<Double>
    private let inImag: UnsafeMutablePointer<Double>
    private let outReal: UnsafeMutablePointer<Double>
    private let outImag: UnsafeMutablePointer<Double>

    static func isSupported(length n: Int) -> Bool {
      // f·2^k, f in {1, 3, 5, 15}, k >= 4.
      var m = n
      var k = 0
      while m % 2 == 0 {
        m /= 2
        k += 1
      }
      return k >= 4 && [1, 3, 5, 15].contains(m)
    }

    static func isFast(length: Int) -> Bool { true }

    init?(length n: Int) {
      guard
        let forward = unsafe vDSP_DFT_zrop_CreateSetupD(nil, vDSP_Length(n), .FORWARD)
      else { return nil }
      guard
        let inverse = unsafe vDSP_DFT_zrop_CreateSetupD(forward, vDSP_Length(n), .INVERSE)
      else {
        unsafe vDSP_DFT_DestroySetupD(forward)
        return nil
      }
      half = n / 2
      unsafe forwardSetup = forward
      unsafe inverseSetup = inverse
      unsafe inReal = .allocate(capacity: half)
      unsafe inImag = .allocate(capacity: half)
      unsafe outReal = .allocate(capacity: half)
      unsafe outImag = .allocate(capacity: half)
      unsafe inReal.initialize(repeating: 0, count: half)
      unsafe inImag.initialize(repeating: 0, count: half)
      unsafe outReal.initialize(repeating: 0, count: half)
      unsafe outImag.initialize(repeating: 0, count: half)
    }

    deinit {
      unsafe vDSP_DFT_DestroySetupD(inverseSetup)
      unsafe vDSP_DFT_DestroySetupD(forwardSetup)
      unsafe inReal.deallocate()
      unsafe inImag.deallocate()
      unsafe outReal.deallocate()
      unsafe outImag.deallocate()
    }

    func forward(
      _ input: Span<Double>, real: inout MutableSpan<Double>, imag: inout MutableSpan<Double>
    ) {
      for k in 0..<half {
        unsafe inReal[k] = input[2 * k]
        unsafe inImag[k] = input[2 * k + 1]
      }
      unsafe vDSP_DFT_ExecuteD(forwardSetup, inReal, inImag, outReal, outImag)
      real[0] = unsafe 0.5 * outReal[0]
      imag[0] = 0
      real[half] = unsafe 0.5 * outImag[0]
      imag[half] = 0
      for k in 1..<half {
        real[k] = unsafe 0.5 * outReal[k]
        imag[k] = unsafe 0.5 * outImag[k]
      }
    }

    func inverse(real: Span<Double>, imag: Span<Double>, into output: inout MutableSpan<Double>) {
      unsafe inReal[0] = real[0]
      unsafe inImag[0] = real[half]
      for k in 1..<half {
        unsafe inReal[k] = real[k]
        unsafe inImag[k] = imag[k]
      }
      unsafe vDSP_DFT_ExecuteD(inverseSetup, inReal, inImag, outReal, outImag)
      for k in 0..<half {
        output[2 * k] = unsafe outReal[k]
        output[2 * k + 1] = unsafe outImag[k]
      }
    }
  }

#endif
