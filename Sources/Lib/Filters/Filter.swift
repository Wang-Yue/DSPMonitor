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
  /// One or more biquads in series; see `merged(_:)`.
  case biquads(BiquadCascade)

  public mutating func process(_ samples: inout MutableSpan<PrcFmt>) {
    // Move the payload out instead of copying it: a copy would retain any
    // reference it holds (loudness's `ProcessingParameters`) on every call.
    switch consume self {
    case .gain(let filter):
      filter.apply(&samples)
      self = .gain(filter)
    case .loudness(var filter):
      filter.process(&samples)
      self = .loudness(filter)
    case .biquads(var cascade):
      cascade.process(&samples)
      self = .biquads(cascade)
    }
  }

  /// `chain` with each run of adjacent biquads packed into cascades of up
  /// to `BiquadCascade.capacity` sections, which process faster than the
  /// same biquads one at a time and produce identical output.
  public static func merged(_ chain: [AnyFilter]) -> [AnyFilter] {
    var result: [AnyFilter] = []
    for filter in chain {
      if case .biquads(let next) = filter, case .biquads(var last)? = result.last,
        last.count + next.count <= BiquadCascade.capacity
      {
        for section in next.sections { _ = last.append(section) }
        result[result.count - 1] = .biquads(last)
      } else {
        result.append(filter)
      }
    }
    return result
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
      let coefficients = try BiquadFilter.computeCoefficients(p, sampleRate: sampleRate)
      return .biquads(BiquadCascade(BiquadFilter(coefficients: coefficients)))
    }
  }
}
