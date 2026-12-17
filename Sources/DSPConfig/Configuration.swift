// Top-level configuration data structures. The JSON loader lives in
// `ConfigLoader.swift`; per-domain validation lives next to each
// validated type (`BiquadParameters.validate`, `MixerConfig.validate`,
// etc.). This file is data-only.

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

/// Top-level configuration consumed by the DSP engine.
///
/// The configuration never states a sample rate or channel count: those are
/// the device's, and the engine validates the configuration against them
/// when it opens the device (`ConfigLoader.validate(_:for:)`).
public struct DSPConfiguration: Codable, Equatable, Sendable {
  public var device: DeviceSettings
  public var filters: [String: FilterConfig]?
  public var mixers: [String: MixerConfig]?
  public var pipeline: [PipelineStep]?

  public init(
    device: DeviceSettings = DeviceSettings(), filters: [String: FilterConfig]? = nil,
    mixers: [String: MixerConfig]? = nil, pipeline: [PipelineStep]? = nil
  ) {
    self.device = device
    self.filters = filters
    self.mixers = mixers
    self.pipeline = pipeline
  }

  enum CodingKeys: String, CodingKey {
    case device, filters, mixers, pipeline
    /// The old capture/playback section, rejected with a pointer to `device`.
    case devices
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    if container.contains(.devices) {
      throw DecodingError.dataCorruptedError(
        forKey: .devices, in: container,
        debugDescription:
          "'devices' is no longer supported: use a 'device' section with an optional 'name' and 'chunksize'. Sample rate and channel count come from the device."
      )
    }
    device = try container.decodeIfPresent(DeviceSettings.self, forKey: .device) ?? DeviceSettings()
    filters = try container.decodeIfPresent([String: FilterConfig].self, forKey: .filters)
    mixers = try container.decodeIfPresent([String: MixerConfig].self, forKey: .mixers)
    pipeline = try container.decodeIfPresent([PipelineStep].self, forKey: .pipeline)
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(device, forKey: .device)
    try container.encodeIfPresent(filters, forKey: .filters)
    try container.encodeIfPresent(mixers, forKey: .mixers)
    try container.encodeIfPresent(pipeline, forKey: .pipeline)
  }
}

/// One step in the user-defined processing pipeline. Either a named
/// filter chain applied to one or more channels, or a mixer that
/// changes the channel layout.
public struct PipelineStep: Codable, Equatable, Sendable {
  public var type: PipelineStepType
  public var channel: Int?
  public var channels: [Int]?
  public var name: String?
  public var names: [String]?
  public var bypassed: Bool?

  public init(
    type: PipelineStepType, channel: Int? = nil, channels: [Int]? = nil,
    name: String? = nil, names: [String]? = nil, bypassed: Bool? = nil
  ) {
    self.type = type
    self.channel = channel
    self.channels = channels
    self.name = name
    self.names = names
    self.bypassed = bypassed
  }
}

public enum PipelineStepType: String, Codable, Equatable, Sendable {
  case filter = "Filter"
  case mixer = "Mixer"
}
