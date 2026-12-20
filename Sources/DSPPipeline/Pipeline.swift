import DSPAudio
import DSPConfig
import DSPFilters
import DSPMixer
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

public enum PipelineError: Error, Sendable, CustomStringConvertible {
  case inputSizeMismatch(needed: Int, got: Int)
  case outputBufferTooSmall(needed: Int, got: Int)
  case channelCountMismatch(needed: Int, got: Int)
  case mixer(MixerError)

  public var description: String {
    switch self {
    case .inputSizeMismatch(let needed, let got):
      return "Pipeline input size mismatch: needed \(needed), got \(got)"
    case .outputBufferTooSmall(let needed, let got):
      return "Pipeline output buffer too small: needed \(needed), got \(got)"
    case .channelCountMismatch(let needed, let got):
      return "Pipeline channel count mismatch: needed \(needed), got \(got)"
    case .mixer(let error):
      return error.description
    }
  }
}

/// One step of the processing graph. A plain value (indices only), so
/// walking the steps on the audio thread never retains anything.
enum PipelineStep: Sendable {
  /// Run filter chain `chain` (an index into `Pipeline.chains`) on `channel`.
  case filter(channel: Int, chain: Int)
  /// Run the chains of a `LaneGroup` together; see `LaneGroup`.
  case lanes(LaneGroup)
  /// Re-route channels into the next working buffer with
  /// `Pipeline.mixers[mixer]`.
  case mixer(Int)
}

/// Channels whose chains have the same shape (the same kinds of filter in
/// the same order, and cascades of the same length), run together.
///
/// Their biquad cascades run in one multi-channel kernel, one channel per
/// SIMD lane (`BiquadCascade.process(lanes:...)`); other filters run one
/// channel at a time as usual. Output is bit-identical to running the
/// chains one by one.
struct LaneGroup: Sendable {
  /// 2 or 4.
  var count: Int
  var channels: InlineArray<4, Int>
  var chains: InlineArray<4, Int>

  /// Groups the `.filter` steps of one stretch between mixers. Chains of
  /// equal shape that contain a biquad cascade are packed four at a time,
  /// then two; everything else stays a `.filter` step. Channels don't
  /// interact between mixers, so the steps may be reordered.
  static func grouped(
    _ steps: [(channel: Int, chain: Int)], chains: [[AnyFilter]], channelCount: Int
  ) -> [PipelineStep] {
    var classes: [[Int]: [(channel: Int, chain: Int)]] = [:]
    var order: [[Int]] = []
    var result: [PipelineStep] = []
    for step in steps {
      let shape = chains[step.chain].map(Self.shape)
      // Out-of-range channels are skipped at run time; leave them alone.
      guard step.channel < channelCount, shape.contains(where: { $0 > 0 }) else {
        result.append(.filter(channel: step.channel, chain: step.chain))
        continue
      }
      if classes[shape] == nil { order.append(shape) }
      classes[shape, default: []].append(step)
    }
    for shape in order {
      var members = classes[shape]![...]
      while members.count >= 2 {
        let count = members.count >= 4 ? 4 : 2
        var group = LaneGroup(
          count: count, channels: InlineArray(repeating: 0), chains: InlineArray(repeating: 0))
        for k in 0..<count {
          let member = members.removeFirst()
          group.channels[k] = member.channel
          group.chains[k] = member.chain
        }
        result.append(.lanes(group))
      }
      for member in members {
        result.append(.filter(channel: member.channel, chain: member.chain))
      }
    }
    return result
  }

  /// A cascade's section count, or a negative code for other filters.
  private static func shape(_ filter: AnyFilter) -> Int {
    switch filter {
    case .biquads(let cascade): cascade.count
    case .gain: -1
    case .loudness: -2
    case .volume: -3
    case .delay: -4
    case .convolution: -5
    }
  }
}

/// Identity of one stateful filter instance, stable across pipeline
/// rebuilds: the n-th use of filter `name` (of `kind`) on `channel`.
///
/// The occurrence count lets cascaded copies of one filter
/// (`names: [hp, hp]`) each keep their own state.
struct FilterSlotKey: Hashable, Sendable {
  var name: String
  var channel: Int
  var occurrence: Int
  var kind: AnyFilter.StateKind
  /// Section of a combo (0 for other filters).
  var position: Int = 0
}

/// Hands out integer IDs for `FilterSlotKey`s. One registry lives as long
/// as an engine session, so the same filter instance gets the same ID in
/// every pipeline built for that session, and pipelines can be paired up
/// on the IO thread by comparing integers.
public struct FilterSlotRegistry: Sendable {
  private var ids: [FilterSlotKey: Int] = [:]

  public init() {}

  mutating func id(for key: FilterSlotKey) -> Int {
    if let id = ids[key] { return id }
    let id = ids.count
    ids[key] = id
    return id
  }
}

/// Where one stateful filter instance lives in a pipeline.
struct FilterSlot: Sendable {
  var id: Int
  var chain: Int
  var filter: Int
  var section: Int
}

/// The processing graph: master volume, then the configured filter and
/// mixer steps.
///
/// `Pipeline` is a `Sendable` value. Everything it needs while processing
/// (working buffers, filter state) is allocated in `init`, and `run`
/// mutates it in place, so a uniquely owned pipeline processes without
/// allocating.
public struct Pipeline: Sendable {
  private let steps: [PipelineStep]
  /// Filter chains, mutated in place (kept apart from `steps` so mutating
  /// a filter never copies the step list).
  private(set) var chains: [[AnyFilter]]
  private let mixers: [AudioMixer]
  private var masterVolume: VolumeFilter
  /// `buffers[0]` holds the loaded input, processed in place;
  /// `buffers[k]` is the output of the k-th mixer. The last is the output.
  private var buffers: [AudioChunk]
  /// Every stateful filter instance, sorted by `id`.
  private let slots: [FilterSlot]

  /// Whether this pipeline continues from the state of the one it replaces
  /// (see `adoptState(from:)`). Set by the engine before installing it.
  public var inheritsState = false

  public let framesPerChunk: Int
  public let inputChannels: Int
  public let outputChannels: Int

  public init(
    config: DSPConfiguration,
    format: StreamFormat,
    processingParams: ProcessingParameters
  ) throws {
    var registry = FilterSlotRegistry()
    try self.init(
      config: config, format: format, processingParams: processingParams, registry: &registry)
  }

  /// Build a pipeline whose filter instances are identified through
  /// `registry`. Pipelines built from one registry can hand filter state to
  /// each other with `adoptState(from:)`.
  ///
  /// `format` is the device's: the pipeline takes and produces
  /// `format.channels` channels at `format.sampleRate`. Format tokens in
  /// `config` are resolved for it first.
  public init(
    config: DSPConfiguration,
    format: StreamFormat,
    processingParams: ProcessingParameters,
    registry: inout FilterSlotRegistry
  ) throws {
    let config = try config.resolvingTokens(for: format)
    let frames = config.device.chunkFrames
    let rate = format.sampleRate
    framesPerChunk = frames
    masterVolume = VolumeFilter(
      processingParameters: processingParams, rampTime: VolumeFilter.defaultRampTime,
      sampleRate: rate)
    inputChannels = format.channels

    var steps: [PipelineStep] = []
    var chains: [[AnyFilter]] = []
    // Slot ID (or nil for a stateless filter) of every unmerged filter.
    var chainIDs: [[Int?]] = []
    var occurrences: [FilterSlotKey: Int] = [:]
    var mixers: [AudioMixer] = []
    var buffers = [AudioChunk(frames: frames, channels: inputChannels)]
    var currentChannels = inputChannels
    // Chain index per channel since the last mixer. Filters on different
    // channels don't interact, so every filter step for a channel between
    // two mixers can run as one chain, which lets biquads from different
    // steps merge into one cascade.
    var chainOfChannel: [Int: Int] = [:]
    let kernels = ConvolutionKernelCache()

    for step in config.pipeline ?? [] {
      switch step.type {
      case .filter:
        guard let names = step.names, !names.isEmpty else {
          throw ConfigError.invalidPipeline("Filter step missing names")
        }
        var configs: [FilterConfig] = []
        for name in names {
          guard let filterConfig = config.filters?[name] else {
            throw ConfigError.invalidPipeline("Filter '\(name)' not defined")
          }
          configs.append(filterConfig)
        }
        if step.bypassed == true { continue }
        let channels = step.channels ?? step.channel.map { [$0] } ?? Array(0..<currentChannels)
        // Each target channel gets its own filter instances (own state).
        for channel in channels {
          var chain: [AnyFilter] = []
          var ids: [Int?] = []
          for (name, filterConfig) in zip(names, configs) {
            for part in try FilterFactory.parts(
              config: filterConfig, sampleRate: rate, chunkSize: frames, kernels: kernels) {
              var filter = part.filter
              filter.attach(processingParams)
              if let kind = filter.stateKind {
                var key = FilterSlotKey(
                  name: name, channel: channel, occurrence: 0, kind: kind, position: part.position)
                key.occurrence = occurrences[key, default: 0]
                occurrences[key] = key.occurrence + 1
                ids.append(registry.id(for: key))
              } else {
                ids.append(nil)
              }
              chain.append(filter)
            }
          }
          if let index = chainOfChannel[channel] {
            chains[index] += chain
            chainIDs[index] += ids
          } else {
            chainOfChannel[channel] = chains.count
            steps.append(.filter(channel: channel, chain: chains.count))
            chains.append(chain)
            chainIDs.append(ids)
          }
        }

      case .mixer:
        guard let name = step.name, let mixerConfig = config.mixers?[name] else {
          throw ConfigError.invalidPipeline("Mixer step missing name or config")
        }
        currentChannels = mixerConfig.channelsOut
        chainOfChannel.removeAll()
        steps.append(.mixer(mixers.count))
        mixers.append(AudioMixer(config: mixerConfig, chunkSize: frames))
        buffers.append(AudioChunk(frames: frames, channels: currentChannels))
      }
    }

    var merged: [[AnyFilter]] = []
    var slots: [FilterSlot] = []
    for (chain, (filters, ids)) in zip(chains, chainIDs).enumerated() {
      let (result, locations) = AnyFilter.mergedWithLocations(filters)
      for (id, location) in zip(ids, locations) {
        guard let id else { continue }
        slots.append(
          FilterSlot(id: id, chain: chain, filter: location.filter, section: location.section))
      }
      merged.append(result)
    }

    // Group channels with equally shaped chains so their biquads run
    // several channels at once, one stretch between mixers at a time.
    var grouped: [PipelineStep] = []
    var stretch: [(channel: Int, chain: Int)] = []
    var stretchChannels = inputChannels
    for step in steps {
      switch step {
      case .filter(let channel, let chain):
        stretch.append((channel, chain))
      case .mixer(let mixer):
        grouped += LaneGroup.grouped(stretch, chains: merged, channelCount: stretchChannels)
        stretch.removeAll()
        grouped.append(step)
        stretchChannels = mixers[mixer].channelsOut
      case .lanes:
        grouped.append(step)
      }
    }
    grouped += LaneGroup.grouped(stretch, chains: merged, channelCount: stretchChannels)

    self.steps = grouped
    self.chains = merged
    self.slots = slots.sorted { $0.id < $1.id }
    self.mixers = mixers
    self.buffers = buffers
    self.outputChannels = currentChannels
  }

  /// Continue every filter instance that also exists in `old` from its
  /// state there, so a rebuilt pipeline picks up where the running one left
  /// off instead of starting from silence.
  ///
  /// Runs on the IO thread at the moment of the swap (the old pipeline's
  /// state is only final then). Both slot lists are sorted by ID, so this
  /// is one merge pass: no allocation, no locking, no string comparison.
  public mutating func adoptState(from old: borrowing Pipeline) {
    masterVolume.takeState(from: old.masterVolume)
    var i = 0
    var j = 0
    while i < slots.count, j < old.slots.count {
      let mine = slots[i]
      let theirs = old.slots[j]
      if mine.id < theirs.id {
        i += 1
      } else if mine.id > theirs.id {
        j += 1
      } else {
        // Move the filter out so mutating it can't copy the chain.
        var filter = AnyFilter.gain(GainFilter.unity)
        swap(&filter, &chains[mine.chain][mine.filter])
        filter.takeState(
          from: old.chains[theirs.chain][theirs.filter],
          section: mine.section, sourceSection: theirs.section)
        swap(&filter, &chains[mine.chain][mine.filter])
        i += 1
        j += 1
      }
    }
  }

  /// Number of stateful filter instances (for tests).
  var slotCount: Int { slots.count }

  // MARK: Processing

  /// Process `input` into `output`, copying both ways. The host's audio
  /// paths use `load`, `run` and `withOutput` instead, to convert straight
  /// into and out of the working buffers.
  public mutating func process(input: borrowing AudioChunk, into output: inout AudioChunk)
    throws(PipelineError)
  {
    let frames = input.validFrames
    guard frames <= framesPerChunk else {
      throw .inputSizeMismatch(needed: framesPerChunk, got: frames)
    }
    guard input.channels == inputChannels else {
      throw .channelCountMismatch(needed: inputChannels, got: input.channels)
    }
    guard output.channels == outputChannels else {
      throw .channelCountMismatch(needed: outputChannels, got: output.channels)
    }
    guard output.frames >= frames else {
      throw .outputBufferTooSmall(needed: frames, got: output.frames)
    }
    try load(frames: frames) { _ in }
    for ch in 0..<inputChannels { buffers[0].copyChannel(from: input, ch, to: ch) }
    try run()
    let last = buffers.count - 1
    for ch in 0..<outputChannels {
      output.copyChannel(from: buffers[last], ch, to: ch)
    }
    output.validFrames = frames
  }

  /// Start a chunk of `frames` frames: `fill` gets the input buffer (with
  /// `inputChannels` channels and `frames` valid frames) and writes every
  /// channel of it.
  public mutating func load(frames: Int, _ fill: (inout AudioChunk) -> Void)
    throws(PipelineError)
  {
    guard frames <= framesPerChunk else {
      throw .inputSizeMismatch(needed: framesPerChunk, got: frames)
    }
    buffers[0].validFrames = frames
    fill(&buffers[0])
  }

  /// Read the loaded chunk as captured, before `run`.
  public func withInput<R>(_ body: (borrowing AudioChunk) -> R) -> R {
    body(buffers[0])
  }

  /// Read the result of the last `run` (`outputChannels` channels). It
  /// lives in the working buffers, so it is valid until the next `load`.
  public func withOutput<R>(_ body: (borrowing AudioChunk) -> R) -> R {
    body(buffers[buffers.count - 1])
  }

  /// Process the loaded chunk in place.
  public mutating func run() throws(PipelineError) {
    let frames = buffers[0].validFrames

    // 1. Apply the master volume.
    // Every channel gets the same ramp, which then moves on by one chunk.
    masterVolume.update()
    let volume = masterVolume
    for ch in 0..<inputChannels {
      buffers[0].withMutableChannel(ch) { volume.apply(to: &$0) }
    }
    masterVolume.advance(by: frames)

    // 2. Run the steps. A value being mutated is swapped out of its array
    // first, so no second reference (and so no copy-on-write) ever exists.
    var current = 0
    for index in steps.indices {
      switch steps[index] {
      case .filter(let channel, let chain):
        guard channel < buffers[current].channels else { continue }
        var filters: [AnyFilter] = []
        swap(&filters, &chains[chain])
        buffers[current].withMutableChannel(channel) { samples in
          for i in filters.indices { filters[i].process(&samples) }
        }
        swap(&filters, &chains[chain])

      case .lanes(let group):
        var all: [[AnyFilter]] = []
        swap(&all, &chains)
        runLanes(group, chains: &all, current: current)
        swap(&all, &chains)

      case .mixer(let mixer):
        let next = current + 1
        // Move both chunks out: reading `buffers[current]` in place would
        // copy it (a retain), and it can't be borrowed while `buffers[next]`
        // is mutated.
        var source = AudioChunk()
        var mixed = AudioChunk()
        swap(&source, &buffers[current])
        swap(&mixed, &buffers[next])
        var failure: MixerError?
        do {
          try mixers[mixer].process(input: source, into: &mixed)
        } catch {
          failure = error
        }
        swap(&source, &buffers[current])
        swap(&mixed, &buffers[next])
        if let failure { throw .mixer(failure) }
        current = next
      }
    }
  }

  /// Runs a `LaneGroup`'s chains (taken out of `chains`) on `buffers[current]`.
  private mutating func runLanes(
    _ group: LaneGroup, chains: inout [[AnyFilter]], current: Int
  ) {
    let frames = buffers[current].validFrames
    let stride = buffers[current].frames
    var starts = InlineArray<4, Int>(repeating: 0)
    for lane in 0..<group.count { starts[lane] = group.channels[lane] * stride }
    let first = group.chains[0]
    for position in chains[first].indices {
      if case .biquads(let template) = chains[first][position] {
        // BiquadCascade is a plain value (inline storage), so this copies
        // no references.
        var cascades = InlineArray<4, BiquadCascade>(repeating: template)
        for lane in 0..<group.count {
          // Move each cascade out so the kernel owns the only copy.
          var filter = AnyFilter.gain(GainFilter.unity)
          swap(&filter, &chains[group.chains[lane]][position])
          guard case .biquads(let cascade) = consume filter else { preconditionFailure() }
          cascades[lane] = cascade
        }
        buffers[current].withMutableChannels { samples in
          BiquadCascade.process(
            lanes: &cascades, count: group.count, starts: starts, frames: frames,
            samples: &samples)
        }
        for lane in 0..<group.count {
          chains[group.chains[lane]][position] = .biquads(cascades[lane])
        }
      } else {
        for lane in 0..<group.count {
          var filter = AnyFilter.gain(GainFilter.unity)
          swap(&filter, &chains[group.chains[lane]][position])
          buffers[current].withMutableChannel(group.channels[lane]) { filter.process(&$0) }
          swap(&filter, &chains[group.chains[lane]][position])
        }
      }
    }
  }
}
