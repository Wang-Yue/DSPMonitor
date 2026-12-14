// RealFFT backend on FFTW (non-Apple systems, or the `FFTW` trait).
//
// Plans are split-format r2c and c2r transforms over buffers the backend
// owns, so the alignment FFTW planned for always holds. FFTW's planner is
// not thread-safe, so plan creation and destruction take a process-wide
// lock; executing a plan does not.

#if FFTW || !canImport(Accelerate)

  import CFFTW
  import Synchronization

  private let planner = Mutex(())

  @safe final class FFTBackend {
    static let name = "FFTW"

    private let length: Int
    private let bins: Int
    private let samples: UnsafeMutablePointer<Double>
    private let binReal: UnsafeMutablePointer<Double>
    private let binImag: UnsafeMutablePointer<Double>
    private let forwardPlan: fftw_plan
    private let inversePlan: fftw_plan

    static func isSupported(length: Int) -> Bool { length <= Int(Int32.max) }

    static func isFast(length: Int) -> Bool { isSmooth(length) }

    init?(length n: Int) {
      guard
        let samples = unsafe fftw_alloc_real(n),
        let binReal = unsafe fftw_alloc_real(n / 2 + 1),
        let binImag = unsafe fftw_alloc_real(n / 2 + 1)
      else { return nil }
      var dim = fftw_iodim(n: Int32(n), is: 1, os: 1)
      var forward: fftw_plan?
      var inverse: fftw_plan?
      planner.withLock { _ in
        unsafe forward = fftw_plan_guru_split_dft_r2c(
          1, &dim, 0, nil, samples, binReal, binImag, UInt32(FFTW_MEASURE))
        unsafe inverse = fftw_plan_guru_split_dft_c2r(
          1, &dim, 0, nil, binReal, binImag, samples, UInt32(FFTW_MEASURE))
      }
      guard let forward = unsafe forward, let inverse = unsafe inverse else {
        planner.withLock { _ in
          if let p = unsafe forward { unsafe fftw_destroy_plan(p) }
          if let p = unsafe inverse { unsafe fftw_destroy_plan(p) }
        }
        unsafe fftw_free(samples)
        unsafe fftw_free(binReal)
        unsafe fftw_free(binImag)
        return nil
      }
      length = n
      bins = n / 2 + 1
      unsafe self.samples = samples
      unsafe self.binReal = binReal
      unsafe self.binImag = binImag
      unsafe forwardPlan = forward
      unsafe inversePlan = inverse
    }

    deinit {
      planner.withLock { _ in
        unsafe fftw_destroy_plan(forwardPlan)
        unsafe fftw_destroy_plan(inversePlan)
      }
      unsafe fftw_free(samples)
      unsafe fftw_free(binReal)
      unsafe fftw_free(binImag)
    }

    func forward(
      _ input: Span<Double>, real: inout MutableSpan<Double>, imag: inout MutableSpan<Double>
    ) {
      for i in 0..<length { unsafe samples[i] = input[i] }
      unsafe fftw_execute(forwardPlan)
      for k in 0..<bins {
        real[k] = unsafe binReal[k]
        imag[k] = unsafe binImag[k]
      }
      imag[0] = 0
      imag[bins - 1] = 0
    }

    func inverse(real: Span<Double>, imag: Span<Double>, into output: inout MutableSpan<Double>) {
      for k in 0..<bins {
        unsafe binReal[k] = real[k]
        unsafe binImag[k] = imag[k]
      }
      unsafe binImag[0] = 0
      unsafe binImag[bins - 1] = 0
      unsafe fftw_execute(inversePlan)
      for i in 0..<length { output[i] = unsafe samples[i] }
    }
  }

#endif
