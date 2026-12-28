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
// The engine works on spans. Only the wrappers in VDSPScalar, which check
// sizes once per call, turn them into the pointers vDSP takes.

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
    /// `evens[i] = src[2i]`, `odds[i] = src[2i + 1]` for `i < pairs`.
    static func deinterleave(
      _ src: UnsafePointer<Self>, _ evens: UnsafeMutablePointer<Self>,
      _ odds: UnsafeMutablePointer<Self>, _ pairs: Int)
    /// `dst[2i] = evens[i]`, `dst[2i + 1] = odds[i]` for `i < pairs`.
    static func interleave(
      _ evens: UnsafePointer<Self>, _ odds: UnsafePointer<Self>,
      _ dst: UnsafeMutablePointer<Self>, _ pairs: Int)
  }

  /// The same on spans. A `packed` span holds two parts of equal length back
  /// to back: evens and odds of a signal, or the real and imaginary parts of
  /// a spectrum.
  extension VDSPScalar {
    /// `setup`, made for 2 · `half` samples, from `input` to `output`.
    @inline(__always)
    static func dftExecute(
      _ setup: OpaquePointer, half: Int, packed input: Span<Self>,
      into output: inout MutableSpan<Self>
    ) {
      precondition(
        input.count == 2 * half && output.count == 2 * half, "vDSP DFT: wrong buffer size")
      input.withUnsafeBufferPointer { x in
        output.withUnsafeMutableBufferPointer { y in
          let (x, y) = (x.baseAddress!, y.baseAddress!)
          unsafe dftExecute(setup, x, x + half, y, y + half)
        }
      }
    }

    /// The same, with the parts of the output in separate spans.
    @inline(__always)
    static func dftExecute(
      _ setup: OpaquePointer, half: Int, packed input: Span<Self>,
      real: inout MutableSpan<Self>, imag: inout MutableSpan<Self>
    ) {
      precondition(
        input.count == 2 * half && real.count >= half && imag.count >= half,
        "vDSP DFT: wrong buffer size")
      input.withUnsafeBufferPointer { x in
        real.withUnsafeMutableBufferPointer { re in
          imag.withUnsafeMutableBufferPointer { im in
            let x = x.baseAddress!
            unsafe dftExecute(setup, x, x + half, re.baseAddress!, im.baseAddress!)
          }
        }
      }
    }

    /// The same, with the parts of the input in separate spans.
    @inline(__always)
    static func dftExecute(
      _ setup: OpaquePointer, half: Int, real: Span<Self>, imag: Span<Self>,
      into output: inout MutableSpan<Self>
    ) {
      precondition(
        real.count >= half && imag.count >= half && output.count == 2 * half,
        "vDSP DFT: wrong buffer size")
      real.withUnsafeBufferPointer { re in
        imag.withUnsafeBufferPointer { im in
          output.withUnsafeMutableBufferPointer { y in
            let y = y.baseAddress!
            unsafe dftExecute(setup, re.baseAddress!, im.baseAddress!, y, y + half)
          }
        }
      }
    }

    /// The whole pairs of `input` to the starts of the two parts of `packed`.
    @inline(__always)
    static func deinterleave(_ input: Span<Self>, into packed: inout MutableSpan<Self>) {
      precondition(input.count <= packed.count, "vDSP deinterleave: input too long")
      let (half, pairs) = (packed.count / 2, input.count / 2)
      guard pairs > 0 else { return }
      input.withUnsafeBufferPointer { x in
        packed.withUnsafeMutableBufferPointer { p in
          let p = p.baseAddress!
          unsafe deinterleave(x.baseAddress!, p, p + half, pairs)
        }
      }
    }

    /// The two parts of `packed` to alternating samples of `output`.
    @inline(__always)
    static func interleave(_ packed: Span<Self>, into output: inout MutableSpan<Self>) {
      precondition(packed.count == output.count, "vDSP interleave: sizes differ")
      let half = packed.count / 2
      packed.withUnsafeBufferPointer { p in
        output.withUnsafeMutableBufferPointer { y in
          let p = p.baseAddress!
          unsafe interleave(p, p + half, y.baseAddress!, half)
        }
      }
    }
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
  }

  @safe final class VDSPEngine<T: VDSPScalar>: FFTEngine {
    private let half: Int
    // C pointers are never Sendable, but executing a setup only reads it, so
    // sharing one between threads is safe.
    nonisolated(unsafe) private let forwardSetup: OpaquePointer
    nonisolated(unsafe) private let inverseSetup: OpaquePointer

    /// One packed signal.
    var scratchLength: Int { 2 * half }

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
      T.deinterleave(input, into: &scratch)
      // Bins 0..<N/2, with bin N/2's real part in imag[0].
      unsafe T.dftExecute(
        forwardSetup, half: half, packed: scratch.span, real: &real, imag: &imag)
      real[half] = imag[0]
      imag[0] = 0
      imag[half] = 0
      for k in real.indices { real[k] *= 0.5 }
      for k in imag.indices { imag[k] *= 0.5 }
    }

    @specialized(where T == Double)
    @specialized(where T == Float)
    func inverse(
      real: Span<T>, imag: Span<T>, into output: inout MutableSpan<T>,
      scratch: inout MutableSpan<T>
    ) {
      // Bin N/2's real part goes in the imaginary part of bin 0. `output`
      // has room for that copy of the imaginary parts.
      output[0] = real[half]
      for k in 1..<half { output[k] = imag[k] }
      unsafe T.dftExecute(
        inverseSetup, half: half, real: real, imag: output.span, into: &scratch)
      T.interleave(scratch.span, into: &output)
    }

    // MARK: Native (packed) spectra

    var spectrumStride: Int { 2 * half }

    var productScale: T { 1 / T(8 * half) }

    @specialized(where T == Double)
    @specialized(where T == Float)
    func forward(
      _ input: Span<T>, spectrum: inout MutableSpan<T>, scratch: inout MutableSpan<T>
    ) {
      T.deinterleave(input, into: &scratch)
      var filled = input.count / 2
      if input.count % 2 == 1 {
        scratch[filled] = input[input.count - 1]
        scratch[half + filled] = 0
        filled += 1
      }
      zero(&scratch, filled..<half)
      zero(&scratch, half + filled..<2 * half)
      unsafe T.dftExecute(forwardSetup, half: half, packed: scratch.span, into: &spectrum)
    }

    @specialized(where T == Double)
    @specialized(where T == Float)
    func inverse(
      spectrum: inout MutableSpan<T>, into output: inout MutableSpan<T>,
      scratch: inout MutableSpan<T>
    ) {
      unsafe T.dftExecute(inverseSetup, half: half, packed: spectrum.span, into: &scratch)
      T.interleave(scratch.span, into: &output)
    }

    /// Bin 0 packs DC and Nyquist, which the shared loops handle.
    private var layout: SplitLayout {
      SplitLayout(imag: half, bins: half, stride: 2 * half, packed: true)
    }

    @specialized(where T == Double)
    @specialized(where T == Float)
    func multiply(_ x: Span<T>, _ y: Span<T>, into z: inout MutableSpan<T>, accumulate: Bool) {
      T.multiply(x, y, into: &z, layout, accumulate: accumulate)
    }

    @specialized(where T == Double)
    @specialized(where T == Float)
    func multiplySum(
      ring x: Span<T>, count ring: Int, newest: Int, by y: Span<T>, terms: Int,
      into z: inout MutableSpan<T>
    ) {
      T.multiplySum(ring: x, count: ring, newest: newest, by: y, terms: terms, into: &z, layout)
    }
  }

#endif
