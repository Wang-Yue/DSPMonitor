// RealFFT backend on FFTW (non-Apple systems, or the `FFTW` trait):
// libfftw3 for double precision, libfftw3f for single.
//
// The native layout of FFTSpectra is split: N/2 + 1 real parts, then
// N/2 + 1 imaginary parts, each padded to a 64-byte multiple, because split
// spectra multiply faster (see SplitSpectrumMath). productScale is 1/N.
//
// The plans themselves are FFTW's ordinary interleaved r2c and c2r
// transforms, not its split (guru) ones: split plans take about twice as
// long (x86 with AVX2, N = 2048: 21 µs against 11 µs per forward and
// inverse), far more than the one pass that converts the engine's
// interleaved buffer to or from split bins. That conversion stays inside the
// engine, so callers see the same split layout as before.
//
// The plans are made on buffers the engine owns. The complex side always
// runs on the engine's buffer; the inverse writes straight into the
// caller's output (FFTW's new-array execute) when its alignment matches the
// planned one, and through the engine's sample buffer otherwise.
//
// Everything per sample goes through FFTWScalar's concrete conformances or
// raw memory copies: the engine is generic and reached through an
// existential, so generic per-element loops in it would run unspecialized.
//
// FFTW's planner is not thread-safe, so plan creation and destruction take
// a process-wide lock; executing a plan does not.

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

  /// The FFTW routines the engine needs, in one precision. `complex`
  /// buffers hold N/2 + 1 interleaved complex values (re, im, re, im, ...).
  protocol FFTWScalar: SplitSpectrumMath {
    static func fftwAllocate(_ count: Int) -> UnsafeMutablePointer<Self>?
    static func fftwFree(_ pointer: UnsafeMutablePointer<Self>)
    static func alignment(of pointer: UnsafeMutablePointer<Self>) -> Int32
    static func planForward(
      _ n: Int32, _ samples: UnsafeMutablePointer<Self>, _ complex: UnsafeMutablePointer<Self>
    ) -> OpaquePointer?
    static func planInverse(
      _ n: Int32, _ complex: UnsafeMutablePointer<Self>, _ samples: UnsafeMutablePointer<Self>
    ) -> OpaquePointer?
    static func executeForward(
      _ plan: OpaquePointer, _ samples: UnsafeMutablePointer<Self>,
      _ complex: UnsafeMutablePointer<Self>)
    static func executeInverse(
      _ plan: OpaquePointer, _ complex: UnsafeMutablePointer<Self>,
      _ samples: UnsafeMutablePointer<Self>)
    static func destroy(_ plan: OpaquePointer)
    /// `count` interleaved complex values at `complex` to split parts.
    static func split(
      _ complex: UnsafePointer<Self>, into real: UnsafeMutablePointer<Self>,
      _ imag: UnsafeMutablePointer<Self>, count: Int)
    /// `count` split complex values to interleaved ones at `complex`.
    static func interleave(
      _ real: UnsafePointer<Self>, _ imag: UnsafePointer<Self>,
      into complex: UnsafeMutablePointer<Self>, count: Int)
  }

  // Estimated, not measured, plans: FFTW_MEASURE times real transforms for
  // every new length, under the planner lock, which takes seconds for large
  // or awkward lengths. Pipelines are rebuilt whenever the device format
  // changes, and that has to be quick.
  private let flags = UInt32(FFTW_ESTIMATE)

  extension Double: FFTWScalar {
    static func fftwAllocate(_ count: Int) -> UnsafeMutablePointer<Double>? {
      unsafe fftw_alloc_real(count)
    }
    static func fftwFree(_ pointer: UnsafeMutablePointer<Double>) { unsafe fftw_free(pointer) }
    static func alignment(of pointer: UnsafeMutablePointer<Double>) -> Int32 {
      unsafe fftw_alignment_of(pointer)
    }
    static func planForward(
      _ n: Int32, _ samples: UnsafeMutablePointer<Double>, _ complex: UnsafeMutablePointer<Double>
    ) -> OpaquePointer? {
      unsafe fftw_plan_dft_r2c_1d(n, samples, Self.complex(complex), flags)
    }
    static func planInverse(
      _ n: Int32, _ complex: UnsafeMutablePointer<Double>, _ samples: UnsafeMutablePointer<Double>
    ) -> OpaquePointer? {
      unsafe fftw_plan_dft_c2r_1d(n, Self.complex(complex), samples, flags)
    }
    static func executeForward(
      _ plan: OpaquePointer, _ samples: UnsafeMutablePointer<Double>,
      _ complex: UnsafeMutablePointer<Double>
    ) { unsafe fftw_execute_dft_r2c(plan, samples, Self.complex(complex)) }
    static func executeInverse(
      _ plan: OpaquePointer, _ complex: UnsafeMutablePointer<Double>,
      _ samples: UnsafeMutablePointer<Double>
    ) { unsafe fftw_execute_dft_c2r(plan, Self.complex(complex), samples) }
    static func destroy(_ plan: OpaquePointer) { unsafe fftw_destroy_plan(plan) }
    static func split(
      _ complex: UnsafePointer<Double>, into real: UnsafeMutablePointer<Double>,
      _ imag: UnsafeMutablePointer<Double>, count: Int
    ) { unsafe deinterleave(complex, real, imag, count) }
    static func interleave(
      _ real: UnsafePointer<Double>, _ imag: UnsafePointer<Double>,
      into complex: UnsafeMutablePointer<Double>, count: Int
    ) { unsafe DSPFFT.interleave(real, imag, complex, count) }

    private static func complex(_ p: UnsafeMutablePointer<Double>)
      -> UnsafeMutablePointer<fftw_complex>
    {
      unsafe UnsafeMutableRawPointer(p).assumingMemoryBound(to: fftw_complex.self)
    }
  }

  extension Float: FFTWScalar {
    static func fftwAllocate(_ count: Int) -> UnsafeMutablePointer<Float>? {
      unsafe fftwf_alloc_real(count)
    }
    static func fftwFree(_ pointer: UnsafeMutablePointer<Float>) { unsafe fftwf_free(pointer) }
    static func alignment(of pointer: UnsafeMutablePointer<Float>) -> Int32 {
      unsafe fftwf_alignment_of(pointer)
    }
    static func planForward(
      _ n: Int32, _ samples: UnsafeMutablePointer<Float>, _ complex: UnsafeMutablePointer<Float>
    ) -> OpaquePointer? {
      unsafe fftwf_plan_dft_r2c_1d(n, samples, Self.complex(complex), flags)
    }
    static func planInverse(
      _ n: Int32, _ complex: UnsafeMutablePointer<Float>, _ samples: UnsafeMutablePointer<Float>
    ) -> OpaquePointer? {
      unsafe fftwf_plan_dft_c2r_1d(n, Self.complex(complex), samples, flags)
    }
    static func executeForward(
      _ plan: OpaquePointer, _ samples: UnsafeMutablePointer<Float>,
      _ complex: UnsafeMutablePointer<Float>
    ) { unsafe fftwf_execute_dft_r2c(plan, samples, Self.complex(complex)) }
    static func executeInverse(
      _ plan: OpaquePointer, _ complex: UnsafeMutablePointer<Float>,
      _ samples: UnsafeMutablePointer<Float>
    ) { unsafe fftwf_execute_dft_c2r(plan, Self.complex(complex), samples) }
    static func destroy(_ plan: OpaquePointer) { unsafe fftwf_destroy_plan(plan) }
    static func split(
      _ complex: UnsafePointer<Float>, into real: UnsafeMutablePointer<Float>,
      _ imag: UnsafeMutablePointer<Float>, count: Int
    ) { unsafe deinterleave(complex, real, imag, count) }
    static func interleave(
      _ real: UnsafePointer<Float>, _ imag: UnsafePointer<Float>,
      into complex: UnsafeMutablePointer<Float>, count: Int
    ) { unsafe DSPFFT.interleave(real, imag, complex, count) }

    private static func complex(_ p: UnsafeMutablePointer<Float>)
      -> UnsafeMutablePointer<fftwf_complex>
    {
      unsafe UnsafeMutableRawPointer(p).assumingMemoryBound(to: fftwf_complex.self)
    }
  }

  @inline(__always)
  private func deinterleave<T: FFTScalar>(
    _ c: UnsafePointer<T>, _ re: UnsafeMutablePointer<T>, _ im: UnsafeMutablePointer<T>,
    _ count: Int
  ) {
    for k in 0..<count {
      unsafe re[k] = c[2 &* k]
      unsafe im[k] = c[2 &* k &+ 1]
    }
  }

  @inline(__always)
  private func interleave<T: FFTScalar>(
    _ re: UnsafePointer<T>, _ im: UnsafePointer<T>, _ c: UnsafeMutablePointer<T>,
    _ count: Int
  ) {
    for k in 0..<count {
      unsafe c[2 &* k] = re[k]
      unsafe c[2 &* k &+ 1] = im[k]
    }
  }

  @safe final class FFTWEngine<T: FFTWScalar>: FFTEngine {
    private let length: Int
    private let layout: SplitLayout
    /// N samples.
    private let samples: UnsafeMutablePointer<T>
    /// N/2 + 1 interleaved complex values, what the plans transform.
    private let complex: UnsafeMutablePointer<T>
    private let forwardPlan: OpaquePointer
    private let inversePlan: OpaquePointer
    /// What `fftw_alignment_of` returned for the planning sample buffer;
    /// other sample arrays must match it to be transformed in its place.
    private let planAlignment: Int32

    init?(length n: Int) {
      let bins = n / 2 + 1
      // Pad each part to 64 bytes, so the imaginary parts (and every
      // spectrum of an array) start with the alignment of the first.
      let perLine = 64 / MemoryLayout<T>.stride
      let padded = (bins + perLine - 1) / perLine * perLine
      let layout = SplitLayout(imag: padded, bins: bins, stride: 2 * padded)
      guard let samples = unsafe T.fftwAllocate(n) else { return nil }
      guard let complex = unsafe T.fftwAllocate(2 * bins) else {
        unsafe T.fftwFree(samples)
        return nil
      }
      var forward: OpaquePointer?
      var inverse: OpaquePointer?
      planner.withLock { _ in
        unsafe forward = T.planForward(Int32(n), samples, complex)
        unsafe inverse = T.planInverse(Int32(n), complex, samples)
      }
      guard let forward = unsafe forward, let inverse = unsafe inverse else {
        planner.withLock { _ in
          if let p = unsafe forward { unsafe T.destroy(p) }
          if let p = unsafe inverse { unsafe T.destroy(p) }
        }
        unsafe T.fftwFree(samples)
        unsafe T.fftwFree(complex)
        return nil
      }
      length = n
      self.layout = layout
      unsafe self.samples = samples
      unsafe self.complex = complex
      unsafe forwardPlan = forward
      unsafe inversePlan = inverse
      planAlignment = unsafe T.alignment(of: samples)
    }

    deinit {
      planner.withLock { _ in
        unsafe T.destroy(forwardPlan)
        unsafe T.destroy(inversePlan)
      }
      unsafe T.fftwFree(samples)
      unsafe T.fftwFree(complex)
    }

    // MARK: Split bins 0...N/2

    func forward(_ input: Span<T>, real: inout MutableSpan<T>, imag: inout MutableSpan<T>) {
      unsafe transformForward(input)
      let bins = layout.bins
      real.withUnsafeMutableBufferPointer { re in
        imag.withUnsafeMutableBufferPointer { im in
          unsafe T.split(complex, into: re.baseAddress!, im.baseAddress!, count: bins)
          unsafe im[0] = 0
          unsafe im[bins - 1] = 0
        }
      }
    }

    func inverse(real: Span<T>, imag: Span<T>, into output: inout MutableSpan<T>) {
      let bins = layout.bins
      real.withUnsafeBufferPointer { re in
        imag.withUnsafeBufferPointer { im in
          unsafe T.interleave(re.baseAddress!, im.baseAddress!, into: complex, count: bins)
        }
      }
      unsafe transformInverse(into: &output)
    }

    // MARK: Native (split) spectra

    var spectrumStride: Int { layout.stride }

    var productScale: T { 1 / T(length) }

    func forward(_ input: Span<T>, spectrum out: inout MutableSpan<T>) {
      unsafe transformForward(input)
      let (imag, bins) = (layout.imag, layout.bins)
      out.withUnsafeMutableBufferPointer { s in
        unsafe T.split(complex, into: s.baseAddress!, s.baseAddress! + imag, count: bins)
      }
    }

    func inverse(spectrum input: inout MutableSpan<T>, into output: inout MutableSpan<T>) {
      let (imag, bins) = (layout.imag, layout.bins)
      input.withUnsafeMutableBufferPointer { s in
        unsafe T.interleave(s.baseAddress!, s.baseAddress! + imag, into: complex, count: bins)
      }
      unsafe transformInverse(into: &output)
    }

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

    // MARK: Transforms

    /// `input` (at most N samples), zero-padded to N, into the complex
    /// buffer.
    private func transformForward(_ input: Span<T>) {
      let (samples, count, size) = unsafe (samples, input.count, MemoryLayout<T>.stride)
      input.withUnsafeBufferPointer { x in
        if let x = x.baseAddress {
          unsafe UnsafeMutableRawPointer(samples).copyMemory(from: x, byteCount: count * size)
        }
      }
      unsafe UnsafeMutableRawPointer(samples + count).initializeMemory(
        as: UInt8.self, repeating: 0, count: (length - count) * size)
      unsafe T.executeForward(forwardPlan, samples, complex)
    }

    /// The complex buffer (overwritten) to `output`.
    private func transformInverse(into output: inout MutableSpan<T>) {
      // The imaginary parts of DC and Nyquist are 0 for a real signal.
      unsafe complex[1] = 0
      unsafe complex[2 * layout.bins - 1] = 0
      let (samples, size) = unsafe (samples, length * MemoryLayout<T>.stride)
      output.withUnsafeMutableBufferPointer { y in
        let y = y.baseAddress!
        if unsafe T.alignment(of: y) == planAlignment {
          unsafe T.executeInverse(inversePlan, complex, y)
        } else {
          unsafe T.executeInverse(inversePlan, complex, samples)
          unsafe UnsafeMutableRawPointer(y).copyMemory(from: samples, byteCount: size)
        }
      }
    }
  }

#endif
