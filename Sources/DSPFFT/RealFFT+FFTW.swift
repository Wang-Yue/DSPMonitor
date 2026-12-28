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
// inverse), far more than the one pass that converts the
// interleaved buffer to or from split bins. That conversion stays inside the
// engine, so callers see the same split layout as before.
//
// The plans are made on temporary buffers and run on others (FFTW's
// new-array execute), which must be aligned like the planned ones. The
// engine lays its buffers out in the caller's scratch space on 64-byte
// boundaries, which always are. The inverse writes straight into the
// caller's output when that is aligned too, and through the scratch sample
// buffer otherwise.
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
    // C pointers are never Sendable, but executing a plan only reads it, so
    // sharing one between threads is safe.
    nonisolated(unsafe) private let forwardPlan: OpaquePointer
    nonisolated(unsafe) private let inversePlan: OpaquePointer
    /// What `fftw_alignment_of` returned for the planning sample buffer;
    /// other sample arrays must match it to be transformed in its place.
    private let planAlignment: Int32

    init?(length n: Int) {
      let bins = n / 2 + 1
      // Pad each part to 64 bytes, so the imaginary parts (and every
      // spectrum of an array) start with the alignment of the first.
      let padded = (bins + Self.perLine - 1) / Self.perLine * Self.perLine
      let layout = SplitLayout(imag: padded, bins: bins, stride: 2 * padded)
      guard let samples = unsafe T.fftwAllocate(n) else { return nil }
      defer { unsafe T.fftwFree(samples) }
      guard let complex = unsafe T.fftwAllocate(2 * bins) else { return nil }
      defer { unsafe T.fftwFree(complex) }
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
        return nil
      }
      length = n
      self.layout = layout
      unsafe forwardPlan = forward
      unsafe inversePlan = inverse
      planAlignment = unsafe T.alignment(of: samples)
    }

    deinit {
      planner.withLock { _ in
        unsafe T.destroy(forwardPlan)
        unsafe T.destroy(inversePlan)
      }
    }

    // MARK: Scratch

    /// Scalars per 64 bytes.
    private static var perLine: Int { 64 / MemoryLayout<T>.stride }

    /// N rounded up to a multiple of 64 bytes.
    private var paddedLength: Int {
      (length + Self.perLine - 1) / Self.perLine * Self.perLine
    }

    /// N samples and N/2 + 1 interleaved complex values, plus room to move
    /// both up to a 64-byte boundary.
    var scratchLength: Int { paddedLength + 2 * layout.bins + Self.perLine }

    /// Calls `body` with the sample buffer (N) and the complex buffer
    /// (N/2 + 1 interleaved values, what the plans transform) in `scratch`.
    @specialized(where T == Double)
    @specialized(where T == Float)
    private func withBuffers(
      _ scratch: inout MutableSpan<T>,
      _ body: (_ samples: UnsafeMutablePointer<T>, _ complex: UnsafeMutablePointer<T>) -> Void
    ) {
      precondition(scratch.count >= scratchLength, "FFTWEngine: scratch too short")
      let paddedLength = paddedLength
      scratch.withUnsafeMutableBufferPointer { buffer in
        let samples = unsafe UnsafeMutableRawPointer(buffer.baseAddress!)
          .alignedUp(toMultipleOf: 64).assumingMemoryBound(to: T.self)
        unsafe body(samples, samples + paddedLength)
      }
    }

    // MARK: Split bins 0...N/2

    @specialized(where T == Double)
    @specialized(where T == Float)
    func forward(
      _ input: Span<T>, real: inout MutableSpan<T>, imag: inout MutableSpan<T>,
      scratch: inout MutableSpan<T>
    ) {
      let bins = layout.bins
      unsafe withBuffers(&scratch) { samples, complex in
        unsafe transformForward(input, samples, complex)
        real.withUnsafeMutableBufferPointer { re in
          imag.withUnsafeMutableBufferPointer { im in
            unsafe T.split(complex, into: re.baseAddress!, im.baseAddress!, count: bins)
            unsafe im[0] = 0
            unsafe im[bins - 1] = 0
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
      let bins = layout.bins
      unsafe withBuffers(&scratch) { samples, complex in
        real.withUnsafeBufferPointer { re in
          imag.withUnsafeBufferPointer { im in
            unsafe T.interleave(re.baseAddress!, im.baseAddress!, into: complex, count: bins)
          }
        }
        unsafe transformInverse(samples, complex, into: &output)
      }
    }

    // MARK: Native (split) spectra

    var spectrumStride: Int { layout.stride }

    var productScale: T { 1 / T(length) }

    @specialized(where T == Double)
    @specialized(where T == Float)
    func forward(
      _ input: Span<T>, spectrum out: inout MutableSpan<T>, scratch: inout MutableSpan<T>
    ) {
      let (imag, bins) = (layout.imag, layout.bins)
      unsafe withBuffers(&scratch) { samples, complex in
        unsafe transformForward(input, samples, complex)
        out.withUnsafeMutableBufferPointer { s in
          unsafe T.split(complex, into: s.baseAddress!, s.baseAddress! + imag, count: bins)
        }
      }
    }

    @specialized(where T == Double)
    @specialized(where T == Float)
    func inverse(
      spectrum input: inout MutableSpan<T>, into output: inout MutableSpan<T>,
      scratch: inout MutableSpan<T>
    ) {
      let (imag, bins) = (layout.imag, layout.bins)
      unsafe withBuffers(&scratch) { samples, complex in
        input.withUnsafeMutableBufferPointer { s in
          unsafe T.interleave(s.baseAddress!, s.baseAddress! + imag, into: complex, count: bins)
        }
        unsafe transformInverse(samples, complex, into: &output)
      }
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

    // MARK: Transforms

    /// `input` (at most N samples), zero-padded to N, into the complex
    /// buffer.
    @specialized(where T == Double)
    @specialized(where T == Float)
    private func transformForward(
      _ input: Span<T>, _ samples: UnsafeMutablePointer<T>, _ complex: UnsafeMutablePointer<T>
    ) {
      let (count, size) = (input.count, MemoryLayout<T>.stride)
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
    @specialized(where T == Double)
    @specialized(where T == Float)
    private func transformInverse(
      _ samples: UnsafeMutablePointer<T>, _ complex: UnsafeMutablePointer<T>,
      into output: inout MutableSpan<T>
    ) {
      // The imaginary parts of DC and Nyquist are 0 for a real signal.
      unsafe complex[1] = 0
      unsafe complex[2 * layout.bins - 1] = 0
      let size = length * MemoryLayout<T>.stride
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
