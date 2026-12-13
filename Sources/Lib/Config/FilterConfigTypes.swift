// Standalone filter configuration types.

import Foundation

public enum FilterType: String, Codable, Equatable, Sendable {
  case gain = "Gain"
  case volume = "Volume"
  case loudness = "Loudness"
  case biquad = "Biquad"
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

public enum FilterConfig: Codable, Equatable, Sendable {
  case gain(GainParameters)
  case volume(VolumeParameters)
  case loudness(LoudnessParameters)
  case biquad(BiquadParameters)

  public var type: FilterType {
    switch self {
    case .gain: return .gain
    case .volume: return .volume
    case .loudness: return .loudness
    case .biquad: return .biquad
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

    }
  }
}
