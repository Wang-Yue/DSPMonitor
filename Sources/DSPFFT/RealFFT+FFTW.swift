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

  /// The conversions on spans, with sizes checked once per call.
  extension FFTWScalar {
    @inline(__always)
    static func split(
      _ complex: Span<Self>, into real: inout MutableSpan<Self>,
      _ imag: inout MutableSpan<Self>, count: Int
    ) {
      precondition(
        complex.count >= 2 * count && real.count >= count && imag.count >= count,
        "FFTW split: buffer too short")
      complex.withUnsafeBufferPointer { c in
        real.withUnsafeMutableBufferPointer { re in
          imag.withUnsafeMutableBufferPointer { im in
            unsafe split(c.baseAddress!, into: re.baseAddress!, im.baseAddress!, count: count)
          }
        }
      }
    }

    /// The same, to the two parts of one spectrum.
    @inline(__always)
    static func split(
      _ complex: Span<Self>, into spectrum: inout MutableSpan<Self>, _ layout: SplitLayout
    ) {
      precondition(
        complex.count >= 2 * layout.bins && spectrum.count >= layout.imag + layout.bins,
        "FFTW split: buffer too short")
      complex.withUnsafeBufferPointer { c in
        spectrum.withUnsafeMutableBufferPointer { s in
          let s = s.baseAddress!
          unsafe split(c.baseAddress!, into: s, s + layout.imag, count: layout.bins)
        }
      }
    }

    @inline(__always)
    static func interleave(
      _ real: Span<Self>, _ imag: Span<Self>, into complex: inout MutableSpan<Self>,
      at start: Int, count: Int
    ) {
      precondition(
        real.count >= count && imag.count >= count && start >= 0
          && complex.count >= start + 2 * count,
        "FFTW interleave: buffer too short")
      real.withUnsafeBufferPointer { re in
        imag.withUnsafeBufferPointer { im in
          complex.withUnsafeMutableBufferPointer { c in
            unsafe interleave(
              re.baseAddress!, im.baseAddress!, into: c.baseAddress! + start, count: count)
          }
        }
      }
    }

    /// `source` to `destination`, from index `start` on.
    @inline(__always)
    static func copy(
      _ source: Span<Self>, into destination: inout MutableSpan<Self>, at start: Int = 0
    ) {
      precondition(
        start >= 0 && start + source.count <= destination.count,
        "FFTW copy: destination too short")
      guard !source.isEmpty else { return }
      source.withUnsafeBufferPointer { from in
        destination.withUnsafeMutableBufferPointer { to in
          unsafe (to.baseAddress! + start).update(from: from.baseAddress!, count: from.count)
        }
      }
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

    /// Where in `scratch` its first 64-byte boundary is: the sample buffer
    /// (N) starts there, and the complex buffer (N/2 + 1 interleaved values,
    /// what the plans transform) `paddedLength` later.
    private func alignedStart(_ scratch: borrowing MutableSpan<T>) -> Int {
      scratch.withUnsafeBufferPointer { buffer in
        let base = unsafe UnsafeRawPointer(buffer.baseAddress!)
        return unsafe (base.alignedUp(toMultipleOf: 64) - base) / MemoryLayout<T>.stride
      }
    }

    private func samples(at start: Int) -> Range<Int> { start..<start + length }

    private func complex(at start: Int) -> Range<Int> {
      start + paddedLength..<start + paddedLength + 2 * layout.bins
    }

    // MARK: Split bins 0...N/2

    @specialized(where T == Double)
    @specialized(where T == Float)
    func forward(
      _ input: Span<T>, real: inout MutableSpan<T>, imag: inout MutableSpan<T>,
      scratch: inout MutableSpan<T>
    ) {
      let bins = layout.bins
      let start = transformForward(input, &scratch)
      T.split(scratch.span.extracting(complex(at: start)), into: &real, &imag, count: bins)
      imag[0] = 0
      imag[bins - 1] = 0
    }

    @specialized(where T == Double)
    @specialized(where T == Float)
    func inverse(
      real: Span<T>, imag: Span<T>, into output: inout MutableSpan<T>,
      scratch: inout MutableSpan<T>
    ) {
      transformInverse(real, imag, into: &output, &scratch)
    }

    // MARK: Native (split) spectra

    var spectrumStride: Int { layout.stride }

    var productScale: T { 1 / T(length) }

    @specialized(where T == Double)
    @specialized(where T == Float)
    func forward(
      _ input: Span<T>, spectrum out: inout MutableSpan<T>, scratch: inout MutableSpan<T>
    ) {
      let start = transformForward(input, &scratch)
      T.split(scratch.span.extracting(complex(at: start)), into: &out, layout)
    }

    @specialized(where T == Double)
    @specialized(where T == Float)
    func inverse(
      spectrum input: inout MutableSpan<T>, into output: inout MutableSpan<T>,
      scratch: inout MutableSpan<T>
    ) {
      let spectrum = input.span
      transformInverse(
        spectrum.extracting(0..<layout.bins),
        spectrum.extracting(layout.imag..<layout.imag + layout.bins), into: &output, &scratch)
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

    // MARK: Transforms

    /// `input` (at most N samples), zero-padded to N, into the complex
    /// buffer. Returns the aligned start of `scratch`.
    @specialized(where T == Double)
    @specialized(where T == Float)
    private func transformForward(_ input: Span<T>, _ scratch: inout MutableSpan<T>) -> Int {
      let start = alignedStart(scratch)
      T.copy(input, into: &scratch, at: start)
      zero(&scratch, start + input.count..<start + length)
      precondition(complex(at: start).upperBound <= scratch.count, "FFTW: scratch too short")
      scratch.withUnsafeMutableBufferPointer { buffer in
        let samples = unsafe buffer.baseAddress! + start
        unsafe T.executeForward(forwardPlan, samples, samples + paddedLength)
      }
      return start
    }

    /// Split bins `real` and `imag` (N/2 + 1 each) to `output`, through the
    /// complex buffer, which the transform overwrites.
    @specialized(where T == Double)
    @specialized(where T == Float)
    private func transformInverse(
      _ real: Span<T>, _ imag: Span<T>, into output: inout MutableSpan<T>,
      _ scratch: inout MutableSpan<T>
    ) {
      let bins = layout.bins
      let start = alignedStart(scratch)
      let complex = complex(at: start)
      T.interleave(real, imag, into: &scratch, at: complex.lowerBound, count: bins)
      // The imaginary parts of DC and Nyquist are 0 for a real signal.
      scratch[complex.lowerBound + 1] = 0
      scratch[complex.upperBound - 1] = 0
      precondition(output.count == length, "FFTW: output must have \(length) samples")
      let direct = scratch.withUnsafeMutableBufferPointer { buffer in
        output.withUnsafeMutableBufferPointer { y in
          let samples = unsafe buffer.baseAddress! + start
          let y = y.baseAddress!
          let direct = unsafe T.alignment(of: y) == planAlignment
          unsafe T.executeInverse(inversePlan, samples + paddedLength, direct ? y : samples)
          return direct
        }
      }
      if !direct { T.copy(scratch.span.extracting(samples(at: start)), into: &output) }
    }
  }

#endif
