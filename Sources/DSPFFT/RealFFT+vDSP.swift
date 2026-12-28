// RealFFT backend on vDSP's real-to-complex DFT (Apple systems).
//
// vDSP takes the signal as N/2 complex values (even samples as the real
// part, odd samples as the imaginary part) and returns N/2 bins scaled by 2,
// with the real part of bin N/2 packed into the imaginary part of bin 0. The
// inverse takes the same packed layout and returns the signal scaled by N.
//
// That packed form is the native layout of FFTSpectra: the real parts
// (N/2), then the imaginary parts (N/2). A product of two forward spectra
// is scaled by 4, and its inverse by a further N, so productScale is
// 1 / (4N). Products use the split loops of SplitSpectrumMath; bin 0 is
// two real values, so they fix it up separately.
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
  protocol VDSPScalar: SplitSpectrumMath {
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
    /// `evens[i] = src[2i]`, `odds[i] = src[2i + 1]` for `i < pairs`.
    static func deinterleave(
      _ src: UnsafePointer<Self>, _ evens: UnsafeMutablePointer<Self>,
      _ odds: UnsafeMutablePointer<Self>, _ pairs: Int)
    /// `dst[2i] = evens[i]`, `dst[2i + 1] = odds[i]` for `i < pairs`.
    static func interleave(
      _ evens: UnsafePointer<Self>, _ odds: UnsafePointer<Self>,
      _ dst: UnsafeMutablePointer<Self>, _ pairs: Int)
    static func clear(_ dst: UnsafeMutablePointer<Self>, _ count: Int)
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
    static func deinterleave(
      _ src: UnsafePointer<Double>, _ evens: UnsafeMutablePointer<Double>,
      _ odds: UnsafeMutablePointer<Double>, _ pairs: Int
    ) {
      var split = unsafe DSPDoubleSplitComplex(realp: evens, imagp: odds)
      unsafe src.withMemoryRebound(to: DSPDoubleComplex.self, capacity: pairs) { c in
        unsafe vDSP_ctozD(c, 2, &split, 1, vDSP_Length(pairs))
      }
    }
    static func interleave(
      _ evens: UnsafePointer<Double>, _ odds: UnsafePointer<Double>,
      _ dst: UnsafeMutablePointer<Double>, _ pairs: Int
    ) {
      var split = unsafe DSPDoubleSplitComplex(
        realp: UnsafeMutablePointer(mutating: evens), imagp: UnsafeMutablePointer(mutating: odds))
      unsafe dst.withMemoryRebound(to: DSPDoubleComplex.self, capacity: pairs) { c in
        unsafe vDSP_ztocD(&split, 1, c, 2, vDSP_Length(pairs))
      }
    }
    static func clear(_ dst: UnsafeMutablePointer<Double>, _ count: Int) {
      unsafe vDSP_vclrD(dst, 1, vDSP_Length(count))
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
    static func deinterleave(
      _ src: UnsafePointer<Float>, _ evens: UnsafeMutablePointer<Float>,
      _ odds: UnsafeMutablePointer<Float>, _ pairs: Int
    ) {
      var split = unsafe DSPSplitComplex(realp: evens, imagp: odds)
      unsafe src.withMemoryRebound(to: DSPComplex.self, capacity: pairs) { c in
        unsafe vDSP_ctoz(c, 2, &split, 1, vDSP_Length(pairs))
      }
    }
    static func interleave(
      _ evens: UnsafePointer<Float>, _ odds: UnsafePointer<Float>,
      _ dst: UnsafeMutablePointer<Float>, _ pairs: Int
    ) {
      var split = unsafe DSPSplitComplex(
        realp: UnsafeMutablePointer(mutating: evens), imagp: UnsafeMutablePointer(mutating: odds))
      unsafe dst.withMemoryRebound(to: DSPComplex.self, capacity: pairs) { c in
        unsafe vDSP_ztoc(&split, 1, c, 2, vDSP_Length(pairs))
      }
    }
    static func clear(_ dst: UnsafeMutablePointer<Float>, _ count: Int) {
      unsafe vDSP_vclr(dst, 1, vDSP_Length(count))
    }
  }

  @safe final class VDSPEngine<T: VDSPScalar>: FFTEngine {
    private let half: Int
    // C pointers are never Sendable, but executing a setup only reads it, so
    // sharing one between threads is safe.
    nonisolated(unsafe) private let forwardSetup: OpaquePointer
    nonisolated(unsafe) private let inverseSetup: OpaquePointer

    /// Up to three buffers of N/2: the packed signal and spectrum.
    var scratchLength: Int { 3 * half }

    init?(length n: Int) {
      guard let forward = unsafe T.dftCreate(nil, n, .FORWARD) else { return nil }
      guard let inverse = unsafe T.dftCreate(forward, n, .INVERSE) else {
        unsafe T.dftDestroy(forward)
        return nil
      }
      half = n / 2
      unsafe forwardSetup = forward
      unsafe inverseSetup = inverse
    }

    deinit {
      unsafe T.dftDestroy(inverseSetup)
      unsafe T.dftDestroy(forwardSetup)
    }

    // MARK: Split bins 0...N/2

    @specialized(where T == Double)
    @specialized(where T == Float)
    func forward(
      _ input: Span<T>, real: inout MutableSpan<T>, imag: inout MutableSpan<T>,
      scratch: inout MutableSpan<T>
    ) {
      let half = half
      scratch.withUnsafeMutableBufferPointer { scratch in
        let evens = scratch.baseAddress!
        let odds = unsafe scratch.baseAddress! + half
        input.withUnsafeBufferPointer { x in
          unsafe T.deinterleave(x.baseAddress!, evens, odds, half)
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
    }

    @specialized(where T == Double)
    @specialized(where T == Float)
    func inverse(
      real: Span<T>, imag: Span<T>, into output: inout MutableSpan<T>,
      scratch: inout MutableSpan<T>
    ) {
      let half = half
      scratch.withUnsafeMutableBufferPointer { scratch in
        let packedImag = scratch.baseAddress!
        let evens = unsafe scratch.baseAddress! + half
        let odds = unsafe scratch.baseAddress! + 2 * half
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
          unsafe T.interleave(evens, odds, y.baseAddress!, half)
        }
      }
    }

    // MARK: Native (packed) spectra

    var spectrumStride: Int { 2 * half }

    var productScale: T { 1 / T(8 * half) }

    @specialized(where T == Double)
    @specialized(where T == Float)
    func forward(
      _ input: Span<T>, spectrum: inout MutableSpan<T>, scratch: inout MutableSpan<T>
    ) {
      let half = half
      scratch.withUnsafeMutableBufferPointer { scratch in
        let evens = scratch.baseAddress!
        let odds = unsafe scratch.baseAddress! + half
        let pairs = input.count / 2
        var filled = pairs
        input.withUnsafeBufferPointer { x in
          guard let x = x.baseAddress else { return }
          unsafe T.deinterleave(x, evens, odds, pairs)
          if input.count % 2 == 1 {
            unsafe evens[pairs] = x[2 * pairs]
            unsafe odds[pairs] = 0
            filled += 1
          }
        }
        unsafe T.clear(evens + filled, half - filled)
        unsafe T.clear(odds + filled, half - filled)
        let setup = unsafe forwardSetup
        spectrum.withUnsafeMutableBufferPointer { s in
          let re = s.baseAddress!
          unsafe T.dftExecute(setup, evens, odds, re, re + half)
        }
      }
    }

    @specialized(where T == Double)
    @specialized(where T == Float)
    func inverse(
      spectrum: inout MutableSpan<T>, into output: inout MutableSpan<T>,
      scratch: inout MutableSpan<T>
    ) {
      let half = half
      scratch.withUnsafeMutableBufferPointer { scratch in
        let evens = scratch.baseAddress!
        let odds = unsafe scratch.baseAddress! + half
        let setup = unsafe inverseSetup
        spectrum.withUnsafeBufferPointer { s in
          let re = s.baseAddress!
          unsafe T.dftExecute(setup, re, re + half, evens, odds)
        }
        output.withUnsafeMutableBufferPointer { y in
          unsafe T.interleave(evens, odds, y.baseAddress!, half)
        }
      }
    }

    /// Bin 0 packs DC and Nyquist, which the shared loops handle.
    private var layout: SplitLayout {
      SplitLayout(imag: half, bins: half, stride: 2 * half, packed: true)
    }

    @specialized(where T == Double)
    @specialized(where T == Float)
    func multiply(_ x: Span<T>, _ y: Span<T>, into z: inout MutableSpan<T>, accumulate: Bool) {
      let layout = layout
      x.withUnsafeBufferPointer { x in
        y.withUnsafeBufferPointer { y in
          z.withUnsafeMutableBufferPointer { z in
            unsafe T.multiply(
              x.baseAddress!, y.baseAddress!, into: z.baseAddress!, layout,
              accumulate: accumulate)
          }
        }
      }
    }

    @specialized(where T == Double)
    @specialized(where T == Float)
    func multiplySum(
      ring x: Span<T>, count ring: Int, newest: Int, by y: Span<T>, terms: Int,
      into z: inout MutableSpan<T>
    ) {
      let layout = layout
      x.withUnsafeBufferPointer { x in
        y.withUnsafeBufferPointer { y in
          z.withUnsafeMutableBufferPointer { z in
            unsafe T.multiplySum(
              ring: x.baseAddress!, count: ring, newest: newest, by: y.baseAddress!,
              terms: terms, into: z.baseAddress!, layout)
          }
        }
      }
    }
  }

#endif
