// RealFFT backend on FFTW (non-Apple systems, or the `FFTW` trait):
// libfftw3 for double precision, libfftw3f for single.
//
// Plans are split-format r2c and c2r transforms (guru interface): N/2 + 1
// real parts and N/2 + 1 imaginary parts in separate arrays. FFTW runs them
// as fast as its interleaved ones, and split spectra multiply faster (see
// SplitSpectrumMath), so that is also the native layout of FFTSpectra:
// real parts, then imaginary parts, each padded to a 64-byte multiple.
// productScale is 1/N.
//
// The plans are made on buffers the backend owns. Native transforms run
// directly on the caller's arrays (FFTW's new-array execute) when those
// match what the plans were made for: the same alignment and, for split
// bins, the same distance between real and imaginary parts. Anything else
// (the separate arrays of the bin-by-bin API, say) goes through the
// backend's buffers.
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

  /// The FFTW routines the engine needs, in one precision.
  protocol FFTWScalar: SplitSpectrumMath {
    static func fftwAllocate(_ count: Int) -> UnsafeMutablePointer<Self>?
    static func fftwFree(_ pointer: UnsafeMutablePointer<Self>)
    static func alignment(of pointer: UnsafeMutablePointer<Self>) -> Int32
    static func planForward(
      _ dim: inout fftw_iodim, _ samples: UnsafeMutablePointer<Self>,
      _ real: UnsafeMutablePointer<Self>, _ imag: UnsafeMutablePointer<Self>
    ) -> OpaquePointer?
    static func planInverse(
      _ dim: inout fftw_iodim, _ real: UnsafeMutablePointer<Self>,
      _ imag: UnsafeMutablePointer<Self>, _ samples: UnsafeMutablePointer<Self>
    ) -> OpaquePointer?
    static func executeForward(
      _ plan: OpaquePointer, _ samples: UnsafeMutablePointer<Self>,
      _ real: UnsafeMutablePointer<Self>, _ imag: UnsafeMutablePointer<Self>)
    static func executeInverse(
      _ plan: OpaquePointer, _ real: UnsafeMutablePointer<Self>,
      _ imag: UnsafeMutablePointer<Self>, _ samples: UnsafeMutablePointer<Self>)
    static func destroy(_ plan: OpaquePointer)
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
      _ dim: inout fftw_iodim, _ samples: UnsafeMutablePointer<Double>,
      _ real: UnsafeMutablePointer<Double>, _ imag: UnsafeMutablePointer<Double>
    ) -> OpaquePointer? {
      unsafe fftw_plan_guru_split_dft_r2c(1, &dim, 0, nil, samples, real, imag, flags)
    }
    static func planInverse(
      _ dim: inout fftw_iodim, _ real: UnsafeMutablePointer<Double>,
      _ imag: UnsafeMutablePointer<Double>, _ samples: UnsafeMutablePointer<Double>
    ) -> OpaquePointer? {
      unsafe fftw_plan_guru_split_dft_c2r(1, &dim, 0, nil, real, imag, samples, flags)
    }
    static func executeForward(
      _ plan: OpaquePointer, _ samples: UnsafeMutablePointer<Double>,
      _ real: UnsafeMutablePointer<Double>, _ imag: UnsafeMutablePointer<Double>
    ) { unsafe fftw_execute_split_dft_r2c(plan, samples, real, imag) }
    static func executeInverse(
      _ plan: OpaquePointer, _ real: UnsafeMutablePointer<Double>,
      _ imag: UnsafeMutablePointer<Double>, _ samples: UnsafeMutablePointer<Double>
    ) { unsafe fftw_execute_split_dft_c2r(plan, real, imag, samples) }
    static func destroy(_ plan: OpaquePointer) { unsafe fftw_destroy_plan(plan) }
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
      _ dim: inout fftw_iodim, _ samples: UnsafeMutablePointer<Float>,
      _ real: UnsafeMutablePointer<Float>, _ imag: UnsafeMutablePointer<Float>
    ) -> OpaquePointer? {
      unsafe fftwf_plan_guru_split_dft_r2c(1, &dim, 0, nil, samples, real, imag, flags)
    }
    static func planInverse(
      _ dim: inout fftw_iodim, _ real: UnsafeMutablePointer<Float>,
      _ imag: UnsafeMutablePointer<Float>, _ samples: UnsafeMutablePointer<Float>
    ) -> OpaquePointer? {
      unsafe fftwf_plan_guru_split_dft_c2r(1, &dim, 0, nil, real, imag, samples, flags)
    }
    static func executeForward(
      _ plan: OpaquePointer, _ samples: UnsafeMutablePointer<Float>,
      _ real: UnsafeMutablePointer<Float>, _ imag: UnsafeMutablePointer<Float>
    ) { unsafe fftwf_execute_split_dft_r2c(plan, samples, real, imag) }
    static func executeInverse(
      _ plan: OpaquePointer, _ real: UnsafeMutablePointer<Float>,
      _ imag: UnsafeMutablePointer<Float>, _ samples: UnsafeMutablePointer<Float>
    ) { unsafe fftwf_execute_split_dft_c2r(plan, real, imag, samples) }
    static func destroy(_ plan: OpaquePointer) { unsafe fftwf_destroy_plan(plan) }
  }

  @safe final class FFTWEngine<T: FFTWScalar>: FFTEngine {
    private let length: Int
    private let layout: SplitLayout
    /// N samples.
    private let samples: UnsafeMutablePointer<T>
    /// One spectrum in the native layout: real parts at 0, imaginary parts
    /// at `layout.imag`.
    private let spectrum: UnsafeMutablePointer<T>
    private let forwardPlan: OpaquePointer
    private let inversePlan: OpaquePointer
    /// What `fftw_alignment_of` returned for the planning buffers; other
    /// arrays must match it to be transformed in place of them.
    private let planAlignment: Int32

    init?(length n: Int) {
      let bins = n / 2 + 1
      // Pad each part to 64 bytes, so the imaginary parts (and every
      // spectrum of an array) start with the alignment of the first.
      let perLine = 64 / MemoryLayout<T>.stride
      let padded = (bins + perLine - 1) / perLine * perLine
      let layout = SplitLayout(imag: padded, bins: bins, stride: 2 * padded)
      guard let samples = unsafe T.fftwAllocate(n) else { return nil }
      guard let spectrum = unsafe T.fftwAllocate(layout.stride) else {
        unsafe T.fftwFree(samples)
        return nil
      }
      var dim = fftw_iodim(n: Int32(n), is: 1, os: 1)
      var forward: OpaquePointer?
      var inverse: OpaquePointer?
      planner.withLock { _ in
        unsafe forward = T.planForward(&dim, samples, spectrum, spectrum + layout.imag)
        unsafe inverse = T.planInverse(&dim, spectrum, spectrum + layout.imag, samples)
      }
      guard let forward = unsafe forward, let inverse = unsafe inverse else {
        planner.withLock { _ in
          if let p = unsafe forward { unsafe T.destroy(p) }
          if let p = unsafe inverse { unsafe T.destroy(p) }
        }
        unsafe T.fftwFree(samples)
        unsafe T.fftwFree(spectrum)
        return nil
      }
      length = n
      self.layout = layout
      unsafe self.samples = samples
      unsafe self.spectrum = spectrum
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
      unsafe T.fftwFree(spectrum)
    }

    private func isPlanAligned(_ p: UnsafeMutablePointer<T>) -> Bool {
      unsafe T.alignment(of: p) == planAlignment
    }

    /// Whether split bins at `re` and `im` can stand in for the planned
    /// ones: same alignment, and (FFTW's rule for split arrays) the same
    /// distance from real to imaginary parts.
    private func isPlanLayout(_ re: UnsafeMutablePointer<T>, _ im: UnsafeMutablePointer<T>)
      -> Bool
    {
      unsafe re.distance(to: im) == layout.imag && isPlanAligned(re)
    }

    // MARK: Split bins 0...N/2

    func forward(_ input: Span<T>, real: inout MutableSpan<T>, imag: inout MutableSpan<T>) {
      loadSamples(input)
      let bins = layout.bins
      real.withUnsafeMutableBufferPointer { re in
        imag.withUnsafeMutableBufferPointer { im in
          unsafe transformForward(into: re.baseAddress!, im.baseAddress!)
          unsafe im[0] = 0
          unsafe im[bins - 1] = 0
        }
      }
    }

    func inverse(real: Span<T>, imag: Span<T>, into output: inout MutableSpan<T>) {
      // c2r overwrites its input, so the caller's bins are copied first.
      let (bins, re, im) = unsafe (layout.bins, spectrum, spectrum + layout.imag)
      real.withUnsafeBufferPointer { unsafe re.update(from: $0.baseAddress!, count: bins) }
      imag.withUnsafeBufferPointer { unsafe im.update(from: $0.baseAddress!, count: bins) }
      unsafe transformInverse(from: re, im, into: &output)
    }

    // MARK: Native (split) spectra

    var spectrumStride: Int { layout.stride }

    var productScale: T { 1 / T(length) }

    func forward(_ input: Span<T>, spectrum out: inout MutableSpan<T>) {
      loadSamples(input)
      let imag = layout.imag
      out.withUnsafeMutableBufferPointer { s in
        unsafe transformForward(into: s.baseAddress!, s.baseAddress! + imag)
      }
    }

    func inverse(spectrum input: inout MutableSpan<T>, into output: inout MutableSpan<T>) {
      let imag = layout.imag
      input.withUnsafeMutableBufferPointer { s in
        unsafe transformInverse(from: s.baseAddress!, s.baseAddress! + imag, into: &output)
      }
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

    /// The planned sample buffer to split bins `re` and `im`.
    private func transformForward(
      into re: UnsafeMutablePointer<T>, _ im: UnsafeMutablePointer<T>
    ) {
      if unsafe isPlanLayout(re, im) {
        unsafe T.executeForward(forwardPlan, samples, re, im)
      } else {
        let (own, bins) = unsafe (spectrum, layout.bins)
        unsafe T.executeForward(forwardPlan, samples, own, own + layout.imag)
        unsafe re.update(from: own, count: bins)
        unsafe im.update(from: own + layout.imag, count: bins)
      }
    }

    /// Split bins `re` and `im` (overwritten) to `output`.
    private func transformInverse(
      from re: UnsafeMutablePointer<T>, _ im: UnsafeMutablePointer<T>,
      into output: inout MutableSpan<T>
    ) {
      let (own, bins) = unsafe (spectrum, layout.bins)
      var (re, im) = unsafe (re, im)
      if unsafe !isPlanLayout(re, im) {
        unsafe own.update(from: re, count: bins)
        unsafe (own + layout.imag).update(from: im, count: bins)
        unsafe (re, im) = (own, own + layout.imag)
      }
      // The imaginary parts of DC and Nyquist are 0 for a real signal.
      unsafe im[0] = 0
      unsafe im[bins - 1] = 0
      let length = length
      output.withUnsafeMutableBufferPointer { y in
        let y = y.baseAddress!
        if unsafe isPlanAligned(y) {
          unsafe T.executeInverse(inversePlan, re, im, y)
        } else {
          unsafe T.executeInverse(inversePlan, re, im, samples)
          unsafe y.update(from: samples, count: length)
        }
      }
    }

    /// `input`, zero-padded to N, into the planned sample buffer.
    private func loadSamples(_ input: Span<T>) {
      let samples = unsafe samples
      let count = input.count
      input.withUnsafeBufferPointer { x in
        if let x = x.baseAddress { unsafe samples.update(from: x, count: count) }
      }
      unsafe (samples + count).update(repeating: 0, count: length - count)
    }
  }

#endif
