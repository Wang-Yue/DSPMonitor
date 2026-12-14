// RealFFT backend on vDSP's real-to-complex DFT (Apple systems).
//
// vDSP takes the signal as N/2 complex values (even samples as the real
// part, odd samples as the imaginary part) and returns N/2 bins scaled by 2,
// with the real part of bin N/2 packed into the imaginary part of bin 0. The
// inverse takes the same packed layout and returns the signal scaled by N.
//
// Every step is a vDSP call (strided copies and scaling included), so one
// engine serves both precisions without per-sample generic code.

#if !FFTW && canImport(Accelerate)

  import Accelerate

  enum FFTBackend {
    static let name = "vDSP"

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

    static func engine<T: FFTScalar>(_: T.Type, length n: Int) -> (any FFTEngine<T>)? {
      if T.self == Double.self {
        return VDSPEngine<Double>(length: n).flatMap { $0 as? any FFTEngine<T> }
      }
      if T.self == Float.self {
        return VDSPEngine<Float>(length: n).flatMap { $0 as? any FFTEngine<T> }
      }
      return nil
    }
  }

  /// The vDSP routines the engine needs, in one precision.
  protocol VDSPScalar: FFTScalar {
    static func dftCreate(
      _ previous: OpaquePointer?, _ length: Int, _ direction: vDSP_DFT_Direction
    ) -> OpaquePointer?
    static func dftDestroy(_ setup: OpaquePointer)
    static func dftExecute(
      _ setup: OpaquePointer, _ inReal: UnsafePointer<Self>, _ inImag: UnsafePointer<Self>,
      _ outReal: UnsafeMutablePointer<Self>, _ outImag: UnsafeMutablePointer<Self>)
    /// `dst[i·dstStride] = k · src[i·srcStride]` for `i < count`.
    static func scale(
      _ src: UnsafePointer<Self>, _ srcStride: Int, _ k: Self,
      _ dst: UnsafeMutablePointer<Self>, _ dstStride: Int, _ count: Int)
  }

  extension Double: VDSPScalar {
    static func dftCreate(
      _ previous: OpaquePointer?, _ length: Int, _ direction: vDSP_DFT_Direction
    ) -> OpaquePointer? {
      unsafe vDSP_DFT_zrop_CreateSetupD(previous, vDSP_Length(length), direction)
    }
    static func dftDestroy(_ setup: OpaquePointer) { unsafe vDSP_DFT_DestroySetupD(setup) }
    static func dftExecute(
      _ setup: OpaquePointer, _ inReal: UnsafePointer<Double>, _ inImag: UnsafePointer<Double>,
      _ outReal: UnsafeMutablePointer<Double>, _ outImag: UnsafeMutablePointer<Double>
    ) {
      unsafe vDSP_DFT_ExecuteD(setup, inReal, inImag, outReal, outImag)
    }
    static func scale(
      _ src: UnsafePointer<Double>, _ srcStride: Int, _ k: Double,
      _ dst: UnsafeMutablePointer<Double>, _ dstStride: Int, _ count: Int
    ) {
      var k = k
      unsafe vDSP_vsmulD(src, srcStride, &k, dst, dstStride, vDSP_Length(count))
    }
  }

  extension Float: VDSPScalar {
    static func dftCreate(
      _ previous: OpaquePointer?, _ length: Int, _ direction: vDSP_DFT_Direction
    ) -> OpaquePointer? {
      unsafe vDSP_DFT_zrop_CreateSetup(previous, vDSP_Length(length), direction)
    }
    static func dftDestroy(_ setup: OpaquePointer) { unsafe vDSP_DFT_DestroySetup(setup) }
    static func dftExecute(
      _ setup: OpaquePointer, _ inReal: UnsafePointer<Float>, _ inImag: UnsafePointer<Float>,
      _ outReal: UnsafeMutablePointer<Float>, _ outImag: UnsafeMutablePointer<Float>
    ) {
      unsafe vDSP_DFT_Execute(setup, inReal, inImag, outReal, outImag)
    }
    static func scale(
      _ src: UnsafePointer<Float>, _ srcStride: Int, _ k: Float,
      _ dst: UnsafeMutablePointer<Float>, _ dstStride: Int, _ count: Int
    ) {
      var k = k
      unsafe vDSP_vsmul(src, srcStride, &k, dst, dstStride, vDSP_Length(count))
    }
  }

  @safe final class VDSPEngine<T: VDSPScalar>: FFTEngine {
    private let half: Int
    private let forwardSetup: OpaquePointer
    private let inverseSetup: OpaquePointer
    // N/2 values each: the packed signal and the packed spectrum.
    private let bufferA: UnsafeMutablePointer<T>
    private let bufferB: UnsafeMutablePointer<T>
    private let bufferC: UnsafeMutablePointer<T>

    init?(length n: Int) {
      guard let forward = unsafe T.dftCreate(nil, n, .FORWARD) else { return nil }
      guard let inverse = unsafe T.dftCreate(forward, n, .INVERSE) else {
        unsafe T.dftDestroy(forward)
        return nil
      }
      half = n / 2
      unsafe forwardSetup = forward
      unsafe inverseSetup = inverse
      unsafe bufferA = .allocate(capacity: half)
      unsafe bufferB = .allocate(capacity: half)
      unsafe bufferC = .allocate(capacity: half)
      unsafe bufferA.initialize(repeating: 0, count: half)
      unsafe bufferB.initialize(repeating: 0, count: half)
      unsafe bufferC.initialize(repeating: 0, count: half)
    }

    deinit {
      unsafe T.dftDestroy(inverseSetup)
      unsafe T.dftDestroy(forwardSetup)
      unsafe bufferA.deallocate()
      unsafe bufferB.deallocate()
      unsafe bufferC.deallocate()
    }

    func forward(_ input: Span<T>, real: inout MutableSpan<T>, imag: inout MutableSpan<T>) {
      let half = half
      let evens = unsafe bufferA
      let odds = unsafe bufferB
      input.withUnsafeBufferPointer { x in
        let x = x.baseAddress!
        unsafe T.scale(x, 2, 1, evens, 1, half)
        unsafe T.scale(x + 1, 2, 1, odds, 1, half)
      }
      let setup = unsafe forwardSetup
      real.withUnsafeMutableBufferPointer { re in
        imag.withUnsafeMutableBufferPointer { im in
          let re = re.baseAddress!
          let im = im.baseAddress!
          // Bins 0..<N/2, with bin N/2's real part in im[0].
          unsafe T.dftExecute(setup, evens, odds, re, im)
          unsafe re[half] = im[0]
          unsafe im[0] = 0
          unsafe im[half] = 0
          unsafe T.scale(re, 1, 0.5, re, 1, half + 1)
          unsafe T.scale(im, 1, 0.5, im, 1, half + 1)
        }
      }
    }

    func inverse(real: Span<T>, imag: Span<T>, into output: inout MutableSpan<T>) {
      let half = half
      let packedImag = unsafe bufferA
      let evens = unsafe bufferB
      let odds = unsafe bufferC
      let setup = unsafe inverseSetup
      real.withUnsafeBufferPointer { re in
        imag.withUnsafeBufferPointer { im in
          let re = re.baseAddress!
          // Bin N/2's real part goes in the imaginary part of bin 0.
          unsafe packedImag[0] = re[half]
          unsafe T.scale(im.baseAddress! + 1, 1, 1, packedImag + 1, 1, half - 1)
          unsafe T.dftExecute(setup, re, packedImag, evens, odds)
        }
      }
      output.withUnsafeMutableBufferPointer { y in
        let y = y.baseAddress!
        unsafe T.scale(evens, 1, 1, y, 2, half)
        unsafe T.scale(odds, 1, 1, y + 1, 2, half)
      }
    }
  }

#endif
