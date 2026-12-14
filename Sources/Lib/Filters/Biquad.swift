import DSPAudio
import DSPConfig
import Foundation

extension BiquadParameters {
  /// Validate parameter ranges for the configured sample rate. Lives
  /// here (rather than next to the parameter struct) because
  /// `BiquadCoefficients.swift` is shared with the Rust-FFI build and
  /// must not depend on `ConfigError`.
  public func validate(sampleRate: Int) throws {
    guard type != nil else {
      throw ConfigError.invalidFilter("Biquad filter missing 'type'")
    }

    let nyquist = Double(sampleRate) / 2.0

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
    self = f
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

  /// The delay line, for tests.
  var delayLine: (PrcFmt, PrcFmt) { (s1, s2) }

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
/// sample n while section k-1 already works on sample n+1, and keeps every
/// section's state in registers. At 128 frames, four sections run ~2x
/// faster than four separate passes (~3x at 512). The output is
/// bit-identical to running the sections one after another.
///
/// Sections are stored inline (no heap), so copying a cascade never
/// shares storage and mutating one never triggers copy-on-write.
public struct BiquadCascade: Filter {
  public static let capacity = 4

  private var storage: InlineArray<4, BiquadFilter>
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
    default:
      var (a, b, c, d) = (storage[0], storage[1], storage[2], storage[3])
      for i in samples.indices { samples[i] = d.tick(c.tick(b.tick(a.tick(samples[i])))) }
      (storage[0], storage[1], storage[2], storage[3]) = (a, b, c, d)
    }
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

    let fs = Double(sampleRate)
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
