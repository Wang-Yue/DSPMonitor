import DSPAudio
import DSPConfig
import Foundation

/// An in-place, single-channel audio filter.
///
/// Filters are value types: each one owns its state, so a pipeline holding
/// them is `Sendable` and can be handed to the audio thread as a whole.
/// `process` must not allocate, lock or make system calls.
public protocol Filter: Sendable {
  /// Process every sample of `samples` in place.
  mutating func process(_ samples: inout MutableSpan<PrcFmt>)
}

/// Any user-definable filter. An enum instead of `any Filter` keeps the
/// filters stored inline (no existential boxes, so no copy-on-write
/// surprises on the audio thread).
public enum AnyFilter: Filter {
  case gain(GainFilter)
  case loudness(LoudnessFilter)
  case biquad(BiquadFilter)

  public mutating func process(_ samples: inout MutableSpan<PrcFmt>) {
    switch self {
    case .gain(let filter):
      filter.apply(&samples)
    case .loudness(var filter):
      filter.process(&samples)
      self = .loudness(filter)
    case .biquad(var filter):
      filter.process(&samples)
      self = .biquad(filter)
    }
  }

  /// Give loudness filters access to the engine's live volume.
  public mutating func attach(_ parameters: ProcessingParameters) {
    if case .loudness(var filter) = self {
      filter.processingParameters = parameters
      self = .loudness(filter)
    }
  }
}

/// Builds runtime filters from configuration.
///
/// The `.volume` case is reserved for the implicit master-volume stage
/// inside `Pipeline` and cannot be user-defined.
public enum FilterFactory {
  public static func create(config: FilterConfig, sampleRate: Int) throws -> AnyFilter {
    try config.validate()
    switch config {
    case .gain(let p):
      return .gain(GainFilter(parameters: p))
    case .volume:
      throw ConfigError.invalidFilter("Volume filter cannot be created by the user")
    case .loudness(let p):
      return .loudness(LoudnessFilter(parameters: p, sampleRate: sampleRate))
    case .biquad(let p):
      try p.validate(sampleRate: sampleRate)
      return .biquad(
        BiquadFilter(coefficients: try BiquadFilter.computeCoefficients(p, sampleRate: sampleRate)))
    }
  }
}
