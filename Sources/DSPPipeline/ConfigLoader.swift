// JSON loader and cross-component validator for `DSPConfiguration`.
//
// Validation runs in two stages, because the configuration does not know
// the format it will run at:
//
//   1. `parse(json:)` decodes and checks everything that holds for any
//      device: chunk size, silence settings, every filter and mixer on its
//      own, and that the pipeline only names defined filters and mixers.
//   2. `validate(_:for:)` checks the configuration against the format the
//      device is running at: the pipeline's channel walk must start and end
//      at the device's channel count, after `$samplerate$` / `$channels$`
//      tokens in names and filenames are replaced with the format's values
//      (see ConfigTokens.swift). Rate-dependent filter limits (a
//      biquad below Nyquist, a delay within range) are checked when the
//      pipeline is built for that rate.
//
// Per-domain checks live next to the validated types (see
// `BiquadParameters.validate(sampleRate:)`, `MixerConfig.validate()`).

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

public enum ConfigLoader {
  /// Decode a configuration and run the format-independent checks.
  public static func parse(json: String) throws -> DSPConfiguration {
    guard let data = json.data(using: .utf8) else {
      throw ConfigError.parseError("JSON config is not valid UTF-8")
    }
    let config: DSPConfiguration
    do {
      config = try JSONDecoder().decode(DSPConfiguration.self, from: data)
    } catch let error as DecodingError {
      throw ConfigError.parseError(describe(error))
    }
    try validate(config)
    return config
  }

  /// Checks that hold whatever format the device runs at.
  public static func validate(_ config: DSPConfiguration) throws {
    try validateDeviceSettings(config.device)

    for (name, filterConfig) in config.filters ?? [:] {
      do {
        try filterConfig.validate()
      } catch {
        throw ConfigError.invalidFilter("Filter '\(name)': \(error)")
      }
    }
    for (name, mixerConfig) in config.mixers ?? [:] {
      do {
        try mixerConfig.validate()
      } catch {
        throw ConfigError.invalidMixer("Mixer '\(name)': \(error)")
      }
    }
    try validateSteps(config)
  }

  /// Check that `config` can run at `format`. Call `validate(_:)` (or
  /// `parse(json:)`) first.
  public static func validate(_ config: DSPConfiguration, for format: StreamFormat) throws {
    guard format.isValid else {
      throw ConfigError.validationError("Device format \(format) is not usable")
    }
    let resolved = try config.resolvingTokens(for: format)
    if config.usesFormatTokens {
      // Resolved names may refer to filters or mixers that only exist for
      // other formats.
      try validateSteps(resolved)
    }
    try validateChannelWalk(resolved, channels: format.channels)
  }

  private static func validateDeviceSettings(_ device: DeviceSettings) throws {
    if let chunksize = device.chunksize, chunksize <= 0 {
      throw ConfigError.validationError("Chunk size must be positive")
    }
    if let timeout = device.silenceTimeout {
      guard timeout.isFinite, timeout >= 0 else {
        throw ConfigError.validationError("Silence timeout must be zero or positive")
      }
    }
    if let threshold = device.silenceThreshold {
      guard threshold.isFinite else {
        throw ConfigError.validationError("Silence threshold must be a finite number")
      }
    }
  }

  /// Every step is well-formed and names defined filters and mixers.
  private static func validateSteps(_ config: DSPConfiguration) throws {
    for (i, step) in (config.pipeline ?? []).enumerated() {
      switch step.type {
      case .filter:
        guard let names = step.names, !names.isEmpty else {
          throw ConfigError.invalidPipeline("Filter step \(i) must have 'names'")
        }
        for name in names where config.filters?[name] == nil {
          throw ConfigError.invalidPipeline(
            "Filter '\(name)' referenced in pipeline but not defined")
        }
        if let channels = step.channels ?? step.channel.map({ [$0] }) {
          for channel in channels where channel < 0 {
            throw ConfigError.invalidPipeline("Filter step \(i) has negative channel \(channel)")
          }
        }

      case .mixer:
        guard let name = step.name else {
          throw ConfigError.invalidPipeline("Mixer step \(i) must have 'name'")
        }
        guard config.mixers?[name] != nil else {
          throw ConfigError.invalidPipeline(
            "Mixer '\(name)' referenced in pipeline but not defined")
        }
      }
    }
  }

  /// Walk the pipeline tracking the channel count through each step:
  ///   - Filter step: every channel index must be below the current count;
  ///     a step without channels applies to all of them.
  ///   - Mixer step: `channelsIn` must match the current count, which then
  ///     becomes `channelsOut`.
  /// The device is both source and sink, so the walk must end where it
  /// started. Bypassed steps are skipped, as they are when processing.
  private static func validateChannelWalk(_ config: DSPConfiguration, channels: Int) throws {
    var numChannels = channels
    for (i, step) in (config.pipeline ?? []).enumerated() where step.bypassed != true {
      switch step.type {
      case .filter:
        for ch in step.channels ?? step.channel.map({ [$0] }) ?? [] where ch >= numChannels {
          throw ConfigError.invalidPipeline(
            "Filter step \(i) references channel \(ch) but pipeline only has \(numChannels) channel(s) at this point"
          )
        }
      case .mixer:
        guard let name = step.name, let mixer = config.mixers?[name] else { continue }
        guard mixer.channelsIn == numChannels else {
          throw ConfigError.invalidPipeline(
            "Mixer '\(name)' expects \(mixer.channelsIn) input channel(s) but pipeline has \(numChannels) at this point"
          )
        }
        numChannels = mixer.channelsOut
      }
    }
    guard numChannels == channels else {
      throw ConfigError.invalidPipeline(
        "Pipeline outputs \(numChannels) channel(s) but the device has \(channels)")
    }
  }

  /// A one-line description of a decoding error, naming the offending key.
  private static func describe(_ error: DecodingError) -> String {
    func path(_ context: DecodingError.Context) -> String {
      let keys = context.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }
      return keys.isEmpty ? "" : " at '\(keys.joined(separator: "."))'"
    }
    switch error {
    case .dataCorrupted(let context):
      return context.debugDescription + path(context)
    case .keyNotFound(let key, let context):
      return "Missing '\(key.stringValue)'\(path(context))"
    case .typeMismatch(_, let context), .valueNotFound(_, let context):
      return context.debugDescription + path(context)
    @unknown default:
      return "\(error)"
    }
  }
}
