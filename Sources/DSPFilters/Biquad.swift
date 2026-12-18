import DSPAudio
import DSPConfig
#if canImport(FoundationEssentials)
  // Not Foundation: it would pull ICU into the Windows APO.
  import FoundationEssentials
  #if canImport(ucrt)
    import ucrt
  #elseif canImport(Glibc)
    import Glibc
  #endif
#else
  import Foundation
#endif

extension BiquadParameters {
  /// Validate parameter ranges for the configured sample rate. Lives
  /// here (rather than next to the parameter struct) because
  /// `BiquadCoefficients.swift` is shared with the Rust-FFI build and
  /// must not depend on `ConfigError`.
  public func validate(sampleRate: Int) throws {
    guard let type else {
      throw ConfigError.invalidFilter("Biquad filter missing 'type'")
    }

    let nyquist = Double(sampleRate) / 2.0

    switch type {
    case .free:
      for (value, label) in [(b0, "b0"), (b1, "b1"), (b2, "b2"), (a1, "a1"), (a2, "a2")] {
        guard let value else { throw ConfigError.invalidFilter("Free biquad needs '\(label)'") }
        guard value.isFinite else {
          throw ConfigError.invalidFilter("\(label) must be finite, got \(value)")
        }
      }
    case .generalNotch:
      guard let freqZero, let freqPole, let qPole else {
        throw ConfigError.invalidFilter("GeneralNotch needs 'freq_z', 'freq_p' and 'q_p'")
      }
      try Self.checkFreq(freqZero, nyquist: nyquist, label: "freq_z")
      try Self.checkFreq(freqPole, nyquist: nyquist, label: "freq_p")
      try Self.checkPositive(qPole, label: "q_p")
    case .linkwitzTransform:
      guard let freqActual, let qActual, let freqTarget, let qTarget else {
        throw ConfigError.invalidFilter(
          "LinkwitzTransform needs 'freq_act', 'q_act', 'freq_target' and 'q_target'")
      }
      try Self.checkFreq(freqActual, nyquist: nyquist, label: "freq_act")
      try Self.checkFreq(freqTarget, nyquist: nyquist, label: "freq_target")
      try Self.checkPositive(qActual, label: "q_act")
      try Self.checkPositive(qTarget, label: "q_target")
    default:
      break
    }

    if let freq = freq {
      try Self.checkFreq(freq, nyquist: nyquist, label: "freq")
    }
    if let q = q {
      try Self.checkPositive(q, label: "Q")
    }
    if let slope = slope {
      try Self.checkPositive(slope, label: "slope")
      guard slope <= 12.0 else {
        throw ConfigError.invalidFilter("slope must be <= 12.0 dB/oct, got \(slope)")
      }
    }
    if let bw = bandwidth {
      try Self.checkPositive(bw, label: "bandwidth")
    }

    // Stability check: pole positions of the realised coefficients must
    // lie strictly inside the unit circle.
    if let coeffs = BiquadCoefficients.compute(parameters: self, sampleRate: sampleRate) {
      if abs(coeffs.a2) >= 1.0 || abs(coeffs.a1) >= 1.0 + coeffs.a2 {
        throw ConfigError.invalidFilter("Unstable biquad filter specified")
      }
    }
  }

  private static func checkFreq(_ freq: Double, nyquist: Double, label: String) throws {
    guard freq > 0 else {
      throw ConfigError.invalidFilter("\(label) must be > 0, got \(freq)")
    }
    guard freq < nyquist else {
      throw ConfigError.invalidFilter("\(label) must be < Nyquist (\(nyquist) Hz), got \(freq)")
    }
  }

  private static func checkPositive(_ value: Double, label: String) throws {
    guard value > 0 else {
      throw ConfigError.invalidFilter("\(label) must be > 0, got \(value)")
    }
  }
}

/// Second-order IIR section, transposed direct form II. Coefficients can be replaced in place without
/// resetting the delay line, so parameter changes don't click.
public struct BiquadFilter: Filter {
  private var c: BiquadCoefficients
  private var s1: PrcFmt = 0
  private var s2: PrcFmt = 0

  init(coefficients: BiquadCoefficients) {
    self.c = coefficients
  }

  public mutating func process(_ samples: inout MutableSpan<PrcFmt>) {
    // Work on a local copy so the state lives in registers for the loop.
    var f = self
    for i in samples.indices { samples[i] = f.tick(samples[i]) }
    f.flushSubnormals()
    self = f
  }

  /// Zero a delay line that has decayed into the subnormal range. Once the
  /// input goes silent the state decays towards zero, and x86 CPUs take
  /// a slow microcode path for every operation on a subnormal (ARM does
  /// not). Flushing once per chunk keeps silence at full speed.
  @inline(__always)
  mutating func flushSubnormals() {
    if s1.isSubnormal { s1 = 0 }
    if s2.isSubnormal { s2 = 0 }
  }

  /// One sample through the section. The loop is bound by the
  /// y -> s1 -> y dependency, so it uses fused multiply-adds (Swift never
  /// contracts `a * b + c` itself): ~1.6x faster than separate ops.
  @inline(__always)
  fileprivate mutating func tick(_ x: PrcFmt) -> PrcFmt {
    let y = s1.addingProduct(c.b0, x)
    s1 = s2.addingProduct(c.b1, x).addingProduct(-c.a1, y)
    s2 = (c.b2 * x).addingProduct(-c.a2, y)
    return y
  }

  /// Swap in new coefficients, keeping the filter state. Allocation-free.
  mutating func update(coefficients: BiquadCoefficients) {
    c = coefficients
  }

  /// Continue from `source`'s delay line, keeping this section's own
  /// coefficients. Allocation-free.
  ///
  /// If the new coefficients would ring louder from the same state than the old ones did, the state
  /// is scaled down to the old ring amplitude, so a coefficient jump can
  /// never turn stored energy into a burst. A non-finite source state is
  /// discarded rather than fed back.
  mutating func takeState(from source: BiquadFilter) {
    var s1 = source.s1
    var s2 = source.s2
    guard s1.isFinite, s2.isFinite else {
      self.s1 = 0
      self.s2 = 0
      return
    }
    let sourceRing = Self.ringEstimate(source.c, s1, s2)
    let ownRing = Self.ringEstimate(c, s1, s2)
    let scale = ownRing > 0 ? sourceRing / ownRing : 1
    if scale.isFinite, scale < 1 {
      s1 *= scale
      s2 *= scale
    }
    self.s1 = s1
    self.s2 = s2
  }

  /// Copy `source` as-is: coefficients and state.
  mutating func copyAll(from source: BiquadFilter) {
    self = source
  }

  /// Peak amplitude of the free ringing that state `(s1, s2)` produces
  /// through coefficients `c`.
  /// Infinite for a section that is not stable.
  static func ringEstimate(_ c: BiquadCoefficients, _ s1: PrcFmt, _ s2: PrcFmt) -> PrcFmt {
    let denominator = (1 + c.a2 - c.a1) * (1 + c.a2 + c.a1)
    guard denominator > 0 else { return .infinity }
    let numerator = max(0, 2 * (1 + c.a2) * (s1 * s1 + s2 * s2) - 4 * c.a1 * s1 * s2)
    return (numerator / denominator).squareRoot()
  }

  /// The delay line. Settable for the multi-channel kernel, which runs
  /// the section on its own copy of the state.
  var delayLine: (PrcFmt, PrcFmt) {
    get { (s1, s2) }
    set { (s1, s2) = newValue }
  }

  /// The section's coefficients.
  var coefficients: BiquadCoefficients { c }

  static func computeCoefficients(_ params: BiquadParameters, sampleRate: Int) throws
    -> BiquadCoefficients
  {
    guard params.type != nil else {
      throw ConfigError.invalidFilter("Biquad filter missing 'type'")
    }

    guard let coeffs = BiquadCoefficients.compute(parameters: params, sampleRate: sampleRate)
    else {
      throw ConfigError.invalidFilter("Failed to compute biquad coefficients")
    }
    return coeffs
  }
}

/// Up to `capacity` biquads in series, run in a single pass over the
/// buffer.
///
/// One pass per biquad waits on each section's own sample-to-sample
/// dependency. Running the sections together lets section k work on
/// sample n while section k-1 already works on sample n+1. The output is
/// bit-identical to running the sections one after another.
///
/// Sections are stored inline (no heap), so copying a cascade never
/// shares storage and mutating one never triggers copy-on-write.
public struct BiquadCascade: Filter {
  public static let capacity = 8

  private var storage: InlineArray<8, BiquadFilter>
  public private(set) var count: Int

  public init(_ first: BiquadFilter) {
    storage = InlineArray(repeating: BiquadFilter(coefficients: .passthrough))
    storage[0] = first
    count = 1
  }

  /// Append `section` after the existing ones. Returns false when full.
  public mutating func append(_ section: BiquadFilter) -> Bool {
    guard count < Self.capacity else { return false }
    storage[count] = section
    count += 1
    return true
  }

  /// The sections in processing order.
  public var sections: [BiquadFilter] {
    (0..<count).map { storage[$0] }
  }

  /// Replace one section's coefficients, keeping its state.
  mutating func update(section: Int, coefficients: BiquadCoefficients) {
    storage[section].update(coefficients: coefficients)
  }

  /// One section, by value.
  func section(_ index: Int) -> BiquadFilter { storage[index] }

  /// Section `index`, in place.
  subscript(section index: Int) -> BiquadFilter {
    get { storage[index] }
    set { storage[index] = newValue }
  }

  /// Continue section `index` from `source`'s delay line.
  mutating func takeState(section index: Int, from source: BiquadFilter) {
    storage[index].takeState(from: source)
  }

  /// Replace section `index` (coefficients and state) with `source`.
  mutating func copySection(_ index: Int, from source: BiquadFilter) {
    storage[index].copyAll(from: source)
  }

  public mutating func process(_ samples: inout MutableSpan<PrcFmt>) {
    // One loop per section count, so each section's coefficients and
    // state are plain locals the optimiser keeps in registers.
    switch count {
    case 1:
      storage[0].process(&samples)
    case 2:
      var (a, b) = (storage[0], storage[1])
      for i in samples.indices { samples[i] = b.tick(a.tick(samples[i])) }
      (storage[0], storage[1]) = (a, b)
    case 3:
      var (a, b, c) = (storage[0], storage[1], storage[2])
      for i in samples.indices { samples[i] = c.tick(b.tick(a.tick(samples[i]))) }
      (storage[0], storage[1], storage[2]) = (a, b, c)
    case 4:
      var (a, b, c, d) = (storage[0], storage[1], storage[2], storage[3])
      for i in samples.indices { samples[i] = d.tick(c.tick(b.tick(a.tick(samples[i])))) }
      (storage[0], storage[1], storage[2], storage[3]) = (a, b, c, d)
    case 5:
      var (a, b, c, d, e) = (storage[0], storage[1], storage[2], storage[3], storage[4])
      for i in samples.indices {
        samples[i] = e.tick(d.tick(c.tick(b.tick(a.tick(samples[i])))))
      }
      (storage[0], storage[1], storage[2], storage[3], storage[4]) = (a, b, c, d, e)
    case 6:
      var (a, b, c, d, e, f) =
        (storage[0], storage[1], storage[2], storage[3], storage[4], storage[5])
      for i in samples.indices {
        samples[i] = f.tick(e.tick(d.tick(c.tick(b.tick(a.tick(samples[i]))))))
      }
      (storage[0], storage[1], storage[2], storage[3], storage[4], storage[5]) =
        (a, b, c, d, e, f)
    case 7:
      var (a, b, c, d, e, f, g) =
        (storage[0], storage[1], storage[2], storage[3], storage[4], storage[5], storage[6])
      for i in samples.indices {
        samples[i] = g.tick(f.tick(e.tick(d.tick(c.tick(b.tick(a.tick(samples[i])))))))
      }
      (storage[0], storage[1], storage[2], storage[3], storage[4], storage[5], storage[6]) =
        (a, b, c, d, e, f, g)
    default:
      var (a, b, c, d, e, f, g, h) =
        (
          storage[0], storage[1], storage[2], storage[3], storage[4], storage[5], storage[6],
          storage[7]
        )
      for i in samples.indices {
        samples[i] = h.tick(g.tick(f.tick(e.tick(d.tick(c.tick(b.tick(a.tick(samples[i]))))))))
      }
      (
        storage[0], storage[1], storage[2], storage[3], storage[4], storage[5], storage[6],
        storage[7]
      ) = (a, b, c, d, e, f, g, h)
    }
    for k in 0..<count { storage[k].flushSubnormals() }
  }
}

public struct BiquadCoefficients: Sendable, Equatable {
  public var b0: Double
  public var b1: Double
  public var b2: Double
  public var a1: Double
  public var a2: Double

  public static let passthrough = BiquadCoefficients(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)

  public static func compute(
    parameters: BiquadParameters,
    sampleRate: Int
  ) -> BiquadCoefficients? {
    guard let type = parameters.type else { return nil }
    // Raw coefficients don't depend on the rate; everything else does.
    guard sampleRate > 0 || type == .free else { return nil }

    let fs = Double(sampleRate)

    switch type {
    case .free:
      return BiquadCoefficients(
        b0: parameters.b0 ?? 1, b1: parameters.b1 ?? 0, b2: parameters.b2 ?? 0,
        a1: parameters.a1 ?? 0, a2: parameters.a2 ?? 0)

    case .generalNotch:
      // Bilinear transform of (s² + wz²) / (s² + s·wp/Qp + wp²), with the
      // frequencies prewarped. Optionally scaled to 0 dB at DC.
      guard let freqZ = parameters.freqZero, let freqP = parameters.freqPole,
        let qP = parameters.qPole, freqZ > 0, freqP > 0, qP > 0
      else { return nil }
      let tz = tan(.pi * freqZ / fs)
      let tp = tan(.pi * freqP / fs)
      let tz2 = tz * tz
      let tp2 = tp * tp
      let norm = parameters.normalizeAtDC == true ? tp2 / tz2 : 1
      let a0 = 1 + tp / qP + tp2
      return BiquadCoefficients(
        b0: norm * (1 + tz2) / a0, b1: -2 * norm * (1 - tz2) / a0, b2: norm * (1 + tz2) / a0,
        a1: (2 * tp2 - 2) / a0, a2: (1 - tp / qP + tp2) / a0)

    case .linkwitzTransform:
      // Bilinear transform of (s² + s·wa/Qa + wa²) / (s² + s·wt/Qt + wt²),
      // prewarped at the midpoint of the two frequencies.
      guard let fa = parameters.freqActual, let qa = parameters.qActual,
        let ft = parameters.freqTarget, let qt = parameters.qTarget,
        fa > 0, qa > 0, ft > 0, qt > 0
      else { return nil }
      let wa = 2 * .pi * fa
      let wt = 2 * .pi * ft
      let fc = (fa + ft) / 2
      let k = 2 * .pi * fc / tan(.pi * fc / fs)
      let k2 = k * k
      let den = wt * wt + k * wt / qt + k2
      return BiquadCoefficients(
        b0: (wa * wa + k * wa / qa + k2) / den, b1: 2 * (wa * wa - k2) / den,
        b2: (wa * wa - k * wa / qa + k2) / den,
        a1: 2 * (wt * wt - k2) / den, a2: (wt * wt - k * wt / qt + k2) / den)

    default:
      break
    }
    let freq = parameters.freq ?? 1000.0
    let gain = parameters.gain ?? 0.0
    var q = parameters.q ?? 0.707

    let w0 = 2.0 * .pi * freq / fs
    let cosW0 = cos(w0)
    let sinW0 = sin(w0)
    let A = pow(10.0, gain / 40.0)

    // Compute effective Q if bandwidth or slope is present
    if let bw = parameters.bandwidth {
      q = 1.0 / (2.0 * sinh(log(2.0) / 2.0 * bw * w0 / sinW0))
    } else if let s = parameters.slope {
      let slopeS = s / 12.0
      q = 1.0 / sqrt((A + 1.0 / A) * (1.0 / slopeS - 1.0) + 2.0)
    }

    let alpha = sinW0 / (2.0 * q)

    var b0: Double
    var b1: Double
    var b2: Double
    var a0: Double
    var a1: Double
    var a2: Double

    switch type {
    case .peaking:
      b0 = 1 + alpha * A
      b1 = -2 * cosW0
      b2 = 1 - alpha * A
      a0 = 1 + alpha / A
      a1 = -2 * cosW0
      a2 = 1 - alpha / A

    case .lowshelf:
      b0 = A * ((A + 1) - (A - 1) * cosW0 + 2 * sqrt(A) * alpha)
      b1 = 2 * A * ((A - 1) - (A + 1) * cosW0)
      b2 = A * ((A + 1) - (A - 1) * cosW0 - 2 * sqrt(A) * alpha)
      a0 = (A + 1) + (A - 1) * cosW0 + 2 * sqrt(A) * alpha
      a1 = -2 * ((A - 1) + (A + 1) * cosW0)
      a2 = (A + 1) + (A - 1) * cosW0 - 2 * sqrt(A) * alpha

    case .highshelf:
      b0 = A * ((A + 1) + (A - 1) * cosW0 + 2 * sqrt(A) * alpha)
      b1 = -2 * A * ((A - 1) + (A + 1) * cosW0)
      b2 = A * ((A + 1) + (A - 1) * cosW0 - 2 * sqrt(A) * alpha)
      a0 = (A + 1) - (A - 1) * cosW0 + 2 * sqrt(A) * alpha
      a1 = 2 * ((A - 1) - (A + 1) * cosW0)
      a2 = (A + 1) - (A - 1) * cosW0 - 2 * sqrt(A) * alpha

    case .lowpass:
      b0 = (1 - cosW0) / 2
      b1 = 1 - cosW0
      b2 = (1 - cosW0) / 2
      a0 = 1 + alpha
      a1 = -2 * cosW0
      a2 = 1 - alpha

    case .highpass:
      b0 = (1 + cosW0) / 2
      b1 = -(1 + cosW0)
      b2 = (1 + cosW0) / 2
      a0 = 1 + alpha
      a1 = -2 * cosW0
      a2 = 1 - alpha

    case .notch:
      b0 = 1
      b1 = -2 * cosW0
      b2 = 1
      a0 = 1 + alpha
      a1 = -2 * cosW0
      a2 = 1 - alpha

    case .bandpass:
      b0 = alpha
      b1 = 0
      b2 = -alpha
      a0 = 1 + alpha
      a1 = -2 * cosW0
      a2 = 1 - alpha

    case .allpass:
      b0 = 1 - alpha
      b1 = -2 * cosW0
      b2 = 1 + alpha
      a0 = 1 + alpha
      a1 = -2 * cosW0
      a2 = 1 - alpha

    case .lowpassFO:
      b0 = sinW0
      b1 = sinW0
      b2 = 0.0
      a0 = sinW0 + 1.0 + cosW0
      a1 = sinW0 - 1.0 - cosW0
      a2 = 0.0

    case .highpassFO:
      b0 = 1.0 + cosW0
      b1 = -1.0 - cosW0
      b2 = 0.0
      a0 = sinW0 + 1.0 + cosW0
      a1 = sinW0 - 1.0 - cosW0
      a2 = 0.0

    case .lowshelfFO:
      b0 = A * sinW0 + 1.0 + cosW0
      b1 = A * sinW0 - 1.0 - cosW0
      b2 = 0.0
      a0 = (1.0 / A) * sinW0 + 1.0 + cosW0
      a1 = (1.0 / A) * sinW0 - 1.0 - cosW0
      a2 = 0.0

    case .highshelfFO:
      b0 = sinW0 + A + A * cosW0
      b1 = sinW0 - A - A * cosW0
      b2 = 0.0
      a0 = sinW0 + (1.0 / A) + (1.0 / A) * cosW0
      a1 = sinW0 - (1.0 / A) - (1.0 / A) * cosW0
      a2 = 0.0

    case .allpassFO:
      b0 = sinW0 - 1.0 - cosW0
      b1 = sinW0 + 1.0 + cosW0
      b2 = 0.0
      a0 = sinW0 + 1.0 + cosW0
      a1 = sinW0 - 1.0 - cosW0
      a2 = 0.0

    case .free, .generalNotch, .linkwitzTransform:
      return nil  // handled above
    }

    return BiquadCoefficients(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
  }

  /// Magnitude response in dB at frequency `f` (Hz). Uses the analytic
  /// transfer function H(z=e^{jω}) — no time-domain simulation needed.
  /// Returns 0 dB for the degenerate case where the denominator
  /// vanishes.
  public func gainDB(atFreqHz f: Double, sampleRate: Int) -> Double {
    let w = 2.0 * .pi * f / Double(sampleRate)
    let cosW = cos(w)
    let sinW = sin(w)
    let cos2W = cos(2.0 * w)
    let sin2W = sin(2.0 * w)
    let numRe = b0 + b1 * cosW + b2 * cos2W
    let numIm = -b1 * sinW - b2 * sin2W
    let denRe = 1.0 + a1 * cosW + a2 * cos2W
    let denIm = -a1 * sinW - a2 * sin2W
    let numMagSq = numRe * numRe + numIm * numIm
    let denMagSq = denRe * denRe + denIm * denIm
    return (denMagSq > 0) ? 10.0 * log10(numMagSq / denMagSq) : 0
  }

  /// Phase response in radians at `f` Hz, `atan2(Im H, Re H)` in `(−π, π]`.
  public func phaseRad(atFreqHz f: Double, sampleRate: Int) -> Double {
    guard sampleRate > 0 else { return 0 }
    let w = 2.0 * .pi * f / Double(sampleRate)
    let numRe = b0 + b1 * cos(w) + b2 * cos(2.0 * w)
    let numIm = -b1 * sin(w) - b2 * sin(2.0 * w)
    let denRe = 1.0 + a1 * cos(w) + a2 * cos(2.0 * w)
    let denIm = -a1 * sin(w) - a2 * sin(2.0 * w)
    // arg(num / den) = arg(num · conj(den)).
    return atan2(numIm * denRe - numRe * denIm, numRe * denRe + numIm * denIm)
  }

}
