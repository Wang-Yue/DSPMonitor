// Standalone filter configuration types.

import Foundation

public enum FilterType: String, Codable, Equatable, Sendable {
  case gain = "Gain"
  case volume = "Volume"
  case loudness = "Loudness"
  case biquad = "Biquad"
  case delay = "Delay"
  case biquadCombo = "BiquadCombo"
}

public enum GainScale: String, Codable, Equatable, Sendable {
  case dB
  case linear
}

public struct GainParameters: Codable, Equatable, Sendable {
  public var gain: Double?
  public var scale: GainScale?
  public var inverted: Bool?
  public var mute: Bool?

  enum CodingKeys: String, CodingKey {
    case gain, scale, inverted, mute
  }

  public init(
    name: String? = nil, gain: Double? = nil, scale: GainScale? = nil, inverted: Bool? = nil,
    mute: Bool? = nil
  ) {
    _ = name
    self.gain = gain
    self.scale = scale
    self.inverted = inverted
    self.mute = mute
  }

  public func validate() throws {
    if let gain = gain {
      guard gain > -150 && gain < 150 else {
        throw ConfigError.invalidFilter("gain must be in (-150, 150) dB, got \(gain)")
      }
    }
  }
}

/// A volume control the app can set while audio runs. `main` is the
/// pipeline's built-in master volume; the aux faders drive `Volume` filters
/// placed in the pipeline. Encoded as "Main", "Aux1" ... "Aux4"; an index
/// (0 to 4) is also accepted when decoding.
public enum Fader: Int, CaseIterable, Sendable {
  case main = 0
  case aux1, aux2, aux3, aux4

  public var name: String {
    switch self {
    case .main: "Main"
    case .aux1: "Aux1"
    case .aux2: "Aux2"
    case .aux3: "Aux3"
    case .aux4: "Aux4"
    }
  }

  public init?(name: String) {
    guard let fader = Fader.allCases.first(where: { $0.name.lowercased() == name.lowercased() })
    else { return nil }
    self = fader
  }
}

extension Fader: Codable {
  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if let index = try? container.decode(Int.self) {
      guard let fader = Fader(rawValue: index) else {
        throw DecodingError.dataCorruptedError(
          in: container, debugDescription: "No fader with index \(index)")
      }
      self = fader
      return
    }
    let name = try container.decode(String.self)
    guard let fader = Fader(name: name) else {
      throw DecodingError.dataCorruptedError(
        in: container, debugDescription: "Unknown fader '\(name)'")
    }
    self = fader
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(name)
  }
}

/// A `Volume` filter: applies an aux fader's volume and mute, ramping
/// between levels so a change never clicks.
public struct VolumeParameters: Codable, Equatable, Sendable {
  public static let defaultRampTime = 400.0
  public static let defaultLimit = 50.0

  /// Time (ms) a volume or mute change takes to complete.
  public var rampTime: Double?
  /// Highest volume (dB) the filter applies, whatever the fader says.
  public var limit: Double?
  /// The fader it follows; one of the aux faders (Aux1 when omitted).
  public var fader: Fader?

  enum CodingKeys: String, CodingKey {
    case rampTime = "ramp_time"
    case limit
    case fader
  }

  public init(rampTime: Double? = nil, limit: Double? = nil, fader: Fader? = nil) {
    self.rampTime = rampTime
    self.limit = limit
    self.fader = fader
  }

  public var resolvedFader: Fader { fader ?? .aux1 }

  public func validate() throws {
    if fader == .main {
      throw ConfigError.invalidFilter(
        "the Main fader is the built-in master volume; a Volume filter needs Aux1 to Aux4")
    }
    if let rampTime {
      guard rampTime >= 0 && rampTime <= 10_000 else {
        throw ConfigError.invalidFilter("ramp_time must be in [0, 10000] ms, got \(rampTime)")
      }
    }
    if let limit {
      guard limit > -150 && limit <= 50 else {
        throw ConfigError.invalidFilter("limit must be in (-150, 50] dB, got \(limit)")
      }
    }
  }
}

public struct LoudnessParameters: Codable, Equatable, Sendable {
  public var referenceLevel: Double?
  public var highBoost: Double?
  public var lowBoost: Double?
  public var attenuateMid: Bool?
  /// The fader whose volume sets the amount of compensation (Main when
  /// omitted).
  public var fader: Fader?

  enum CodingKeys: String, CodingKey {
    case referenceLevel = "reference_level"
    case highBoost = "high_boost"
    case lowBoost = "low_boost"
    case attenuateMid = "attenuate_mid"
    case fader
  }

  public init(
    referenceLevel: Double? = nil, highBoost: Double? = nil,
    lowBoost: Double? = nil,
    attenuateMid: Bool? = nil,
    fader: Fader? = nil
  ) {
    self.referenceLevel = referenceLevel
    self.highBoost = highBoost
    self.lowBoost = lowBoost
    self.attenuateMid = attenuateMid
    self.fader = fader
  }

  public func validate() throws {
    if let ref = referenceLevel {
      guard ref > -100 && ref < 20 else {
        throw ConfigError.invalidFilter("reference_level must be in (-100, 20), got \(ref)")
      }
    }
    if let boost = highBoost {
      guard boost >= 0 && boost <= 20 else {
        throw ConfigError.invalidFilter("high_boost must be in [0, 20], got \(boost)")
      }
    }
    if let boost = lowBoost {
      guard boost >= 0 && boost <= 20 else {
        throw ConfigError.invalidFilter("low_boost must be in [0, 20], got \(boost)")
      }
    }
  }
}

public enum BiquadType: String, Codable, Equatable, Sendable {
  case highpass = "Highpass"
  case lowpass = "Lowpass"
  case highpassFO = "HighpassFO"
  case lowpassFO = "LowpassFO"
  case highshelf = "Highshelf"
  case lowshelf = "Lowshelf"
  case highshelfFO = "HighshelfFO"
  case lowshelfFO = "LowshelfFO"
  case peaking = "Peaking"
  case notch = "Notch"
  case bandpass = "Bandpass"
  case allpass = "Allpass"
  case allpassFO = "AllpassFO"
}

public struct BiquadParameters: Codable, Equatable, Sendable {
  public var type: BiquadType?
  public var freq: Double?
  public var gain: Double?
  public var q: Double?
  public var bandwidth: Double?
  public var slope: Double?

  enum CodingKeys: String, CodingKey {
    case type, freq, gain, q, bandwidth, slope
  }

  public init(
    name: String? = nil, type: BiquadType? = nil, freq: Double? = nil, gain: Double? = nil,
    q: Double? = nil,
    bandwidth: Double? = nil, slope: Double? = nil
  ) {
    _ = name
    self.type = type
    self.freq = freq
    self.gain = gain
    self.q = q
    self.bandwidth = bandwidth
    self.slope = slope
  }
}

// MARK: - Delay

public enum DelayUnit: String, Codable, Equatable, Sendable, CaseIterable {
  case ms
  case us
  case s
  case samples
  /// Distance in millimetres, converted at the speed of sound in air.
  case mm

  /// Speed of sound in air, m/s.
  public static let speedOfSound = 343.0

  public func toSamples(delay: Double, sampleRate: Double) -> Double {
    switch self {
    case .ms: delay / 1000.0 * sampleRate
    case .us: delay / 1_000_000.0 * sampleRate
    case .s: delay * sampleRate
    case .samples: delay
    case .mm: delay / 1000.0 * sampleRate / Self.speedOfSound
    }
  }
}

public struct DelayParameters: Codable, Equatable, Sendable {
  /// Longest supported delay line.
  public static let maxSamples = 100_000_000.0

  public var delay: Double
  public var delayUnit: DelayUnit?
  /// Delay by a fraction of a sample too (with an all-pass section),
  /// instead of rounding to whole samples.
  public var subsample: Bool?

  enum CodingKeys: String, CodingKey {
    case delay
    case delayUnit = "delay_unit"
    case subsample
  }

  public init(delay: Double, delayUnit: DelayUnit? = .ms, subsample: Bool? = nil) {
    self.delay = delay
    self.delayUnit = delayUnit
    self.subsample = subsample
  }

  public var resolvedUnit: DelayUnit { delayUnit ?? .ms }

  public func samples(sampleRate: Int) -> Double {
    resolvedUnit.toSamples(delay: delay, sampleRate: Double(sampleRate))
  }

  public func validate() throws {
    guard delay.isFinite else {
      throw ConfigError.invalidFilter("Delay must be a finite number")
    }
    guard delay >= 0 else {
      throw ConfigError.invalidFilter("Delay cannot be negative")
    }
    // Samples don't depend on the rate, so they can be capped here; the
    // other units are capped in `validate(sampleRate:)`.
    if resolvedUnit == .samples, delay > Self.maxSamples {
      throw ConfigError.invalidFilter("Delay exceeds the maximum of 100,000,000 samples")
    }
  }

  public func validate(sampleRate: Int) throws {
    try validate()
    guard sampleRate > 0 else {
      throw ConfigError.invalidFilter("Delay needs a positive sample rate")
    }
    if samples(sampleRate: sampleRate) > Self.maxSamples {
      throw ConfigError.invalidFilter("Delay exceeds the maximum of 100,000,000 samples")
    }
  }
}

// MARK: - Biquad combo

public enum BiquadComboType: String, Codable, Equatable, Sendable, CaseIterable {
  case butterworthHighpass = "ButterworthHighpass"
  case butterworthLowpass = "ButterworthLowpass"
  case linkwitzRileyHighpass = "LinkwitzRileyHighpass"
  case linkwitzRileyLowpass = "LinkwitzRileyLowpass"
  case tilt = "Tilt"
  case fivePointPeq = "FivePointPeq"
  case nPointPeq = "NPointPeq"
  case graphicEqualizer = "GraphicEqualizer"
}

/// One band of an N-point PEQ.
public struct PeqBand: Codable, Equatable, Sendable {
  public var freq: Double
  public var q: Double
  public var gain: Double

  public init(freq: Double, q: Double, gain: Double) {
    self.freq = freq
    self.q = q
    self.gain = gain
  }
}

/// A filter made of several biquads: crossover slopes, a tilt, a
/// five-point or N-point PEQ, or a graphic equalizer. Which fields apply depends on
/// `type`.
public struct BiquadComboParameters: Codable, Equatable, Sendable {
  public var type: BiquadComboType
  /// Crossover frequency.
  public var freq: Double?
  /// Crossover order (even for Linkwitz-Riley).
  public var order: Int?
  /// Tilt gain: the treble shelf gets +gain/2 and the bass shelf -gain/2.
  public var gain: Double?
  // Five-point PEQ: low shelf, three peaks, high shelf.
  public var fls: Double?
  public var qls: Double?
  public var gls: Double?
  public var fp1: Double?
  public var qp1: Double?
  public var gp1: Double?
  public var fp2: Double?
  public var qp2: Double?
  public var gp2: Double?
  public var fp3: Double?
  public var qp3: Double?
  public var gp3: Double?
  public var fhs: Double?
  public var qhs: Double?
  public var ghs: Double?
  // Graphic equalizer: `gains` bands spaced evenly in octaves.
  public var freqMin: Double?
  public var freqMax: Double?
  public var gains: [Double]?
  /// N-point PEQ: a low shelf, peaks, and a high shelf, in rising
  /// frequency.
  public var bands: [PeqBand]?

  enum CodingKeys: String, CodingKey {
    case type
    case freq, order, gain
    case fls, qls, gls
    case fp1, qp1, gp1
    case fp2, qp2, gp2
    case fp3, qp3, gp3
    case fhs, qhs, ghs
    case freqMin = "freq_min"
    case freqMax = "freq_max"
    case gains, bands
  }

  public static let defaultFreqMin = 20.0
  public static let defaultFreqMax = 20000.0

  /// Width in octaves of each of `count` graphic equalizer bands.
  public static func graphicEqBandwidth(count: Int, freqMin: Double, freqMax: Double) -> Double {
    (log2(freqMax) - log2(freqMin)) / Double(max(1, count))
  }

  /// Centre frequency of graphic equalizer band `index` of `count`.
  public static func graphicEqBandCenter(
    index: Int, count: Int, freqMin: Double, freqMax: Double
  ) -> Double {
    let octaves = graphicEqBandwidth(count: count, freqMin: freqMin, freqMax: freqMax)
    return pow(2.0, log2(freqMin) + (Double(index) + 0.5) * octaves)
  }

  public init(
    type: BiquadComboType,
    freq: Double? = nil,
    order: Int? = nil,
    gain: Double? = nil,
    fls: Double? = nil, qls: Double? = nil, gls: Double? = nil,
    fp1: Double? = nil, qp1: Double? = nil, gp1: Double? = nil,
    fp2: Double? = nil, qp2: Double? = nil, gp2: Double? = nil,
    fp3: Double? = nil, qp3: Double? = nil, gp3: Double? = nil,
    fhs: Double? = nil, qhs: Double? = nil, ghs: Double? = nil,
    freqMin: Double? = nil, freqMax: Double? = nil,
    gains: [Double]? = nil,
    bands: [PeqBand]? = nil
  ) {
    self.type = type
    self.freq = freq
    self.order = order
    self.gain = gain
    self.fls = fls
    self.qls = qls
    self.gls = gls
    self.fp1 = fp1
    self.qp1 = qp1
    self.gp1 = gp1
    self.fp2 = fp2
    self.qp2 = qp2
    self.gp2 = gp2
    self.fp3 = fp3
    self.qp3 = qp3
    self.gp3 = gp3
    self.fhs = fhs
    self.qhs = qhs
    self.ghs = ghs
    self.freqMin = freqMin
    self.freqMax = freqMax
    self.gains = gains
    self.bands = bands
  }
}

public enum FilterConfig: Codable, Equatable, Sendable {
  case gain(GainParameters)
  case volume(VolumeParameters)
  case loudness(LoudnessParameters)
  case biquad(BiquadParameters)
  case delay(DelayParameters)
  case biquadCombo(BiquadComboParameters)

  public var type: FilterType {
    switch self {
    case .gain: return .gain
    case .volume: return .volume
    case .loudness: return .loudness
    case .biquad: return .biquad
    case .delay: return .delay
    case .biquadCombo: return .biquadCombo
    }
  }

  public func validate() throws {
    switch self {
    case .biquad:
      // Validation logic for biquad parameters can run via extensions in DSPFilters where BiquadCoefficients live
      break
    case .gain(let params):
      try params.validate()
    case .loudness(let params):
      try params.validate()

    case .volume(let params):
      try params.validate()
    case .delay(let params):
      try params.validate()
    case .biquadCombo:
      // Needs the sample rate; validated where the sections are built.
      break
    }
  }

  enum CodingKeys: String, CodingKey {
    case type, parameters
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let type = try container.decode(FilterType.self, forKey: .type)

    switch type {
    case .gain:
      let p = try container.decode(GainParameters.self, forKey: .parameters)
      self = .gain(p)
    case .volume:
      // Parameters are optional: every field has a default.
      let p = try container.decodeIfPresent(VolumeParameters.self, forKey: .parameters)
      self = .volume(p ?? VolumeParameters())
    case .loudness:
      let p = try container.decode(LoudnessParameters.self, forKey: .parameters)
      self = .loudness(p)
    case .biquad:
      let p = try container.decode(BiquadParameters.self, forKey: .parameters)
      self = .biquad(p)
    case .delay:
      let p = try container.decode(DelayParameters.self, forKey: .parameters)
      self = .delay(p)
    case .biquadCombo:
      let p = try container.decode(BiquadComboParameters.self, forKey: .parameters)
      self = .biquadCombo(p)

    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(type, forKey: .type)

    switch self {
    case .gain(let p):
      try container.encode(p, forKey: .parameters)
    case .volume(let p):
      try container.encode(p, forKey: .parameters)
    case .loudness(let p):
      try container.encode(p, forKey: .parameters)
    case .biquad(let p):
      try container.encode(p, forKey: .parameters)
    case .delay(let p):
      try container.encode(p, forKey: .parameters)
    case .biquadCombo(let p):
      try container.encode(p, forKey: .parameters)

    }
  }
}
