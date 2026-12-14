// RealFFT backend on FFTW (non-Apple systems, or the `FFTW` trait):
// libfftw3 for double precision, libfftw3f for single.
//
// Plans are split-format r2c and c2r transforms over buffers the backend
// owns, so the alignment FFTW planned for always holds. Samples move in and
// out of those buffers as raw memory copies. FFTW's planner is not
// thread-safe, so plan creation and destruction take a process-wide lock;
// executing a plan does not.

#if FFTW || !canImport(Accelerate)

  import CFFTW
  import Synchronization

  private let planner = Mutex(())

  enum FFTBackend {
    static let name = "FFTW"

    static func isSupported(length: Int) -> Bool { length <= Int(Int32.max) }

    static func isFast(length: Int) -> Bool { isSmooth(length) }

    static func engine<T: FFTScalar>(_: T.Type, length n: Int) -> (any FFTEngine<T>)? {
      if T.self == Double.self {
        return FFTWEngine<Double>(length: n).flatMap { $0 as? any FFTEngine<T> }
      }
      if T.self == Float.self {
        return FFTWEngine<Float>(length: n).flatMap { $0 as? any FFTEngine<T> }
      }
      return nil
    }
  }

  /// The FFTW routines the engine needs, in one precision.
  protocol FFTWScalar: FFTScalar {
    static func fftwAllocate(_ count: Int) -> UnsafeMutablePointer<Self>?
    static func fftwFree(_ pointer: UnsafeMutablePointer<Self>)
    static func planForward(
      _ dim: inout fftw_iodim, _ samples: UnsafeMutablePointer<Self>,
      _ real: UnsafeMutablePointer<Self>, _ imag: UnsafeMutablePointer<Self>
    ) -> OpaquePointer?
    static func planInverse(
      _ dim: inout fftw_iodim, _ real: UnsafeMutablePointer<Self>,
      _ imag: UnsafeMutablePointer<Self>, _ samples: UnsafeMutablePointer<Self>
    ) -> OpaquePointer?
    static func execute(_ plan: OpaquePointer)
    static func destroy(_ plan: OpaquePointer)
  }

  extension Double: FFTWScalar {
    static func fftwAllocate(_ count: Int) -> UnsafeMutablePointer<Double>? {
      unsafe fftw_alloc_real(count)
    }
    static func fftwFree(_ pointer: UnsafeMutablePointer<Double>) { unsafe fftw_free(pointer) }
    static func planForward(
      _ dim: inout fftw_iodim, _ samples: UnsafeMutablePointer<Double>,
      _ real: UnsafeMutablePointer<Double>, _ imag: UnsafeMutablePointer<Double>
    ) -> OpaquePointer? {
      unsafe fftw_plan_guru_split_dft_r2c(
        1, &dim, 0, nil, samples, real, imag, UInt32(FFTW_MEASURE))
    }
    static func planInverse(
      _ dim: inout fftw_iodim, _ real: UnsafeMutablePointer<Double>,
      _ imag: UnsafeMutablePointer<Double>, _ samples: UnsafeMutablePointer<Double>
    ) -> OpaquePointer? {
      unsafe fftw_plan_guru_split_dft_c2r(
        1, &dim, 0, nil, real, imag, samples, UInt32(FFTW_MEASURE))
    }
    static func execute(_ plan: OpaquePointer) { unsafe fftw_execute(plan) }
    static func destroy(_ plan: OpaquePointer) { unsafe fftw_destroy_plan(plan) }
  }

  extension Float: FFTWScalar {
    static func fftwAllocate(_ count: Int) -> UnsafeMutablePointer<Float>? {
      unsafe fftwf_alloc_real(count)
    }
    static func fftwFree(_ pointer: UnsafeMutablePointer<Float>) { unsafe fftwf_free(pointer) }
    static func planForward(
      _ dim: inout fftw_iodim, _ samples: UnsafeMutablePointer<Float>,
      _ real: UnsafeMutablePointer<Float>, _ imag: UnsafeMutablePointer<Float>
    ) -> OpaquePointer? {
      unsafe fftwf_plan_guru_split_dft_r2c(
        1, &dim, 0, nil, samples, real, imag, UInt32(FFTW_MEASURE))
    }
    static func planInverse(
      _ dim: inout fftw_iodim, _ real: UnsafeMutablePointer<Float>,
      _ imag: UnsafeMutablePointer<Float>, _ samples: UnsafeMutablePointer<Float>
    ) -> OpaquePointer? {
      unsafe fftwf_plan_guru_split_dft_c2r(
        1, &dim, 0, nil, real, imag, samples, UInt32(FFTW_MEASURE))
    }
    static func execute(_ plan: OpaquePointer) { unsafe fftwf_execute(plan) }
    static func destroy(_ plan: OpaquePointer) { unsafe fftwf_destroy_plan(plan) }
  }

  @safe final class FFTWEngine<T: FFTWScalar>: FFTEngine {
    private let length: Int
    private let bins: Int
    private let samples: UnsafeMutablePointer<T>
    private let binReal: UnsafeMutablePointer<T>
    private let binImag: UnsafeMutablePointer<T>
    private let forwardPlan: OpaquePointer
    private let inversePlan: OpaquePointer

    init?(length n: Int) {
      let bins = n / 2 + 1
      guard let samples = unsafe T.fftwAllocate(n) else { return nil }
      guard let binReal = unsafe T.fftwAllocate(bins) else {
        unsafe T.fftwFree(samples)
        return nil
      }
      guard let binImag = unsafe T.fftwAllocate(bins) else {
        unsafe T.fftwFree(samples)
        unsafe T.fftwFree(binReal)
        return nil
      }
      var dim = fftw_iodim(n: Int32(n), is: 1, os: 1)
      var forward: OpaquePointer?
      var inverse: OpaquePointer?
      planner.withLock { _ in
        unsafe forward = T.planForward(&dim, samples, binReal, binImag)
        unsafe inverse = T.planInverse(&dim, binReal, binImag, samples)
      }
      guard let forward = unsafe forward, let inverse = unsafe inverse else {
        planner.withLock { _ in
          if let p = unsafe forward { unsafe T.destroy(p) }
          if let p = unsafe inverse { unsafe T.destroy(p) }
        }
        unsafe T.fftwFree(samples)
        unsafe T.fftwFree(binReal)
        unsafe T.fftwFree(binImag)
        return nil
      }
      length = n
      self.bins = bins
      unsafe self.samples = samples
      unsafe self.binReal = binReal
      unsafe self.binImag = binImag
      unsafe forwardPlan = forward
      unsafe inversePlan = inverse
    }

    deinit {
      planner.withLock { _ in
        unsafe T.destroy(forwardPlan)
        unsafe T.destroy(inversePlan)
      }
      unsafe T.fftwFree(samples)
      unsafe T.fftwFree(binReal)
      unsafe T.fftwFree(binImag)
    }

    private var sampleBytes: Int { length * MemoryLayout<T>.stride }
    private var binBytes: Int { bins * MemoryLayout<T>.stride }

    func forward(_ input: Span<T>, real: inout MutableSpan<T>, imag: inout MutableSpan<T>) {
      input.withUnsafeBytes { x in
        unsafe UnsafeMutableRawPointer(samples).copyMemory(
          from: x.baseAddress!, byteCount: sampleBytes)
      }
      unsafe T.execute(forwardPlan)
      real.withUnsafeMutableBytes { re in
        unsafe re.baseAddress!.copyMemory(from: binReal, byteCount: binBytes)
      }
      imag.withUnsafeMutableBytes { im in
        unsafe im.baseAddress!.copyMemory(from: binImag, byteCount: binBytes)
      }
      imag[0] = 0
      imag[bins - 1] = 0
    }

    func inverse(real: Span<T>, imag: Span<T>, into output: inout MutableSpan<T>) {
      real.withUnsafeBytes { re in
        unsafe UnsafeMutableRawPointer(binReal).copyMemory(
          from: re.baseAddress!, byteCount: binBytes)
      }
      imag.withUnsafeBytes { im in
        unsafe UnsafeMutableRawPointer(binImag).copyMemory(
          from: im.baseAddress!, byteCount: binBytes)
      }
      unsafe binImag[0] = 0
      unsafe binImag[bins - 1] = 0
      unsafe T.execute(inversePlan)
      output.withUnsafeMutableBytes { y in
        unsafe y.baseAddress!.copyMemory(from: samples, byteCount: sampleBytes)
      }
    }
  }

#endif
