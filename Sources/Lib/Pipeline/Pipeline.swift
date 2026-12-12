import DSPAudio
import DSPConfig
import DSPFilters
import DSPMixer
import Foundation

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
  /// Re-route channels into the next working buffer with
  /// `Pipeline.mixers[mixer]`.
  case mixer(Int)
}

/// The processing graph: master volume, then the configured filter and
/// mixer steps.
///
/// `Pipeline` is a `Sendable` value. Everything it needs while processing
/// (working buffers, filter state) is allocated in `init`, and `process`
/// mutates it in place, so a uniquely owned pipeline processes without
/// allocating.
public struct Pipeline: Sendable {
  private let steps: [PipelineStep]
  /// Filter chains, mutated in place (kept apart from `steps` so mutating
  /// a filter never copies the step list).
  private(set) var chains: [[AnyFilter]]
  private let mixers: [AudioMixer]
  private let masterVolume: VolumeFilter
  /// `buffers[0]` holds the processed input; `buffers[k]` is the output of
  /// the k-th mixer.
  private var buffers: [AudioChunk]

  public let framesPerChunk: Int
  public let inputChannels: Int
  public let outputChannels: Int

  public init(
    config: DSPConfiguration,
    processingParams: ProcessingParameters,
    explicitChunkSize: Int? = nil
  ) throws {
    let frames = explicitChunkSize ?? config.devices.chunksize
    let rate = config.devices.samplerate
    framesPerChunk = frames
    masterVolume = VolumeFilter(processingParameters: processingParams)
    inputChannels = config.devices.capture.channels

    var steps: [PipelineStep] = []
    var chains: [[AnyFilter]] = []
    var mixers: [AudioMixer] = []
    var buffers = [AudioChunk(frames: frames, channels: inputChannels)]
    var currentChannels = inputChannels
    // Chain index per channel since the last mixer. Filters on different
    // channels don't interact, so every filter step for a channel between
    // two mixers can run as one chain, which lets biquads from different
    // steps merge into one cascade.
    var chainOfChannel: [Int: Int] = [:]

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
          for filterConfig in configs {
            var filter = try FilterFactory.create(config: filterConfig, sampleRate: rate)
            filter.attach(processingParams)
            chain.append(filter)
          }
          if let index = chainOfChannel[channel] {
            chains[index] += chain
          } else {
            chainOfChannel[channel] = chains.count
            steps.append(.filter(channel: channel, chain: chains.count))
            chains.append(chain)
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

    self.steps = steps
    self.chains = chains.map(AnyFilter.merged)
    self.mixers = mixers
    self.buffers = buffers
    self.outputChannels = currentChannels
  }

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

    // 1. Copy the input and apply the master volume.
    let gain = masterVolume.currentGain()
    for ch in 0..<inputChannels {
      buffers[0].copyChannel(from: input, ch, to: ch)
      buffers[0].withMutableChannel(ch) { VolumeFilter.apply(gain: gain, to: &$0) }
    }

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

    // 3. Hand the result to the caller.
    for ch in 0..<outputChannels {
      output.copyChannel(from: buffers[current], ch, to: ch)
    }
    output.validFrames = frames
  }
}
