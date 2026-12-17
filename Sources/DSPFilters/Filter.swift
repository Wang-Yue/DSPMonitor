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
  case volume(VolumeFilter)
  /// One or more biquads in series; see `merged(_:)`.
  case biquads(BiquadCascade)
  case delay(DelayFilter)
  case convolution(ConvolutionFilter)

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
    case .volume(var filter):
      filter.process(&samples)
      self = .volume(filter)
    case .biquads(var cascade):
      cascade.process(&samples)
      self = .biquads(cascade)
    case .delay(var filter):
      filter.process(&samples)
      self = .delay(filter)
    case .convolution(var filter):
      filter.process(&samples)
      self = .convolution(filter)
    }
  }

  /// `chain` with each run of adjacent biquads packed into cascades of up
  /// to `BiquadCascade.capacity` sections, which process faster than the
  /// same biquads one at a time and produce identical output.
  public static func merged(_ chain: [AnyFilter]) -> [AnyFilter] {
    mergedWithLocations(chain).filters
  }

  /// Where an unmerged filter ended up in a merged chain.
  public struct Location: Sendable, Equatable {
    /// Index into the merged chain.
    public var filter: Int
    /// First biquad section the filter occupies (0 for other kinds).
    public var section: Int
  }

  /// `merged(_:)`, plus the location of every input filter in the result.
  public static func mergedWithLocations(_ chain: [AnyFilter])
    -> (filters: [AnyFilter], locations: [Location])
  {
    var result: [AnyFilter] = []
    var locations: [Location] = []
    for filter in chain {
      if case .biquads(let next) = filter, case .biquads(var last)? = result.last,
        last.count + next.count <= BiquadCascade.capacity
      {
        locations.append(Location(filter: result.count - 1, section: last.count))
        for section in next.sections { _ = last.append(section) }
        result[result.count - 1] = .biquads(last)
      } else {
        locations.append(Location(filter: result.count, section: 0))
        result.append(filter)
      }
    }
    return (result, locations)
  }

  /// What kind of state a filter carries across a pipeline rebuild, or
  /// `nil` for a stateless one.
  public var stateKind: StateKind? {
    switch self {
    case .gain: nil
    case .loudness: .loudness
    case .volume: .volume
    case .biquads: .biquad
    case .delay: .delay
    case .convolution: .convolution
    }
  }

  public enum StateKind: Int, Sendable, Hashable {
    case biquad
    case loudness
    case volume
    case delay
    case convolution
  }

  /// Continue from the state of `source` (a filter of the same kind) after
  /// a rebuild. For biquads, `count` sections starting at `section` take
  /// over the delay lines of the sections starting at `sourceSection`.
  /// Mismatched kinds are ignored. Allocation-free.
  public mutating func takeState(
    from source: AnyFilter, section: Int, sourceSection: Int, count: Int = 1
  ) {
    switch consume self {
    case .gain(let filter):
      self = .gain(filter)
    case .loudness(var filter):
      if case .loudness(let old) = source { filter.takeState(from: old) }
      self = .loudness(filter)
    case .volume(var filter):
      if case .volume(let old) = source { filter.takeState(from: old) }
      self = .volume(filter)
    case .biquads(var cascade):
      if case .biquads(let old) = source {
        for k in 0..<count
        where section + k < cascade.count && sourceSection + k < old.count {
          cascade.takeState(section: section + k, from: old.section(sourceSection + k))
        }
      }
      self = .biquads(cascade)
    case .delay(var filter):
      if case .delay(let old) = source { filter.takeState(from: old) }
      self = .delay(filter)
    case .convolution(var filter):
      if case .convolution(let old) = source { filter.takeState(from: old) }
      self = .convolution(filter)
    }
  }

  /// Number of biquad sections (0 for other kinds).
  public var sectionCount: Int {
    if case .biquads(let cascade) = self { return cascade.count }
    return 0
  }

  /// Give loudness and volume filters access to the engine's faders.
  public mutating func attach(_ parameters: ProcessingParameters) {
    switch self {
    case .loudness(var filter):
      filter.processingParameters = parameters
      self = .loudness(filter)
    case .volume(var filter):
      filter.attach(parameters)
      self = .volume(filter)
    case .gain, .biquads, .delay, .convolution:
      break
    }
  }
}

/// Builds runtime filters from configuration.
///
/// The Main fader is applied by the master volume built into `Pipeline`;
/// `.volume` filters follow the aux faders.
public enum FilterFactory {
  /// Block length of a convolution built without an explicit chunk size.
  public static let defaultChunkSize = 1024

  /// One runtime filter of a configured filter, with its position in the
  /// filter's layout (always 0, except for the sections of a combo).
  public struct Part: Sendable {
    public var position: Int
    public var filter: AnyFilter
  }

  /// The runtime filters of `config`, in processing order. Most configs
  /// give one; a biquad combo gives one per section (none at all for, say,
  /// a flat graphic EQ).
  ///
  /// A convolution processes blocks of `chunkSize` samples; it gets its
  /// kernel from `kernels`, so filters built with one cache share kernels.
  public static func parts(
    config: FilterConfig, sampleRate: Int, chunkSize: Int = defaultChunkSize,
    kernels: ConvolutionKernelCache? = nil
  ) throws -> [Part] {
    guard case .biquadCombo(let p) = config else {
      return [
        Part(
          position: 0,
          filter: try create(
            config: config, sampleRate: sampleRate, chunkSize: chunkSize, kernels: kernels))
      ]
    }
    try p.validate(sampleRate: sampleRate)
    return try p.sections(sampleRate: sampleRate).map { section in
      Part(
        position: section.position,
        filter: .biquads(
          BiquadCascade(
            BiquadFilter(
              coefficients: try BiquadFilter.computeCoefficients(
                section.parameters, sampleRate: sampleRate)))))
    }
  }

  /// The runtime filter of `config`. A biquad combo can have any number
  /// of sections, so it is built with `parts` instead.
  public static func create(
    config: FilterConfig, sampleRate: Int, chunkSize: Int = defaultChunkSize,
    kernels: ConvolutionKernelCache? = nil
  ) throws -> AnyFilter {
    try config.validate()
    switch config {
    case .gain(let p):
      return .gain(GainFilter(parameters: p))
    case .volume(let p):
      return .volume(VolumeFilter(parameters: p, sampleRate: sampleRate))
    case .loudness(let p):
      return .loudness(LoudnessFilter(parameters: p, sampleRate: sampleRate))
    case .biquad(let p):
      try p.validate(sampleRate: sampleRate)
      let coefficients = try BiquadFilter.computeCoefficients(p, sampleRate: sampleRate)
      return .biquads(BiquadCascade(BiquadFilter(coefficients: coefficients)))
    case .delay(let p):
      return .delay(try DelayFilter(parameters: p, sampleRate: sampleRate))
    case .conv(let p):
      let cache = kernels ?? ConvolutionKernelCache()
      return .convolution(
        try ConvolutionFilter(kernel: cache.kernel(p, segmentLength: chunkSize)))
    case .biquadCombo:
      throw ConfigError.invalidFilter("A biquad combo has several sections; build it with parts")
    }
  }
}
