// The DSP half of the Windows APO, free of COM so it builds and is tested
// on every platform.
//
// The audio engine locks an APO instance for one format (rate, channel
// count, and the most frames it will ever pass in one call) and then calls
// it with interleaved Float32 buffers, processed in place. One
// `APOProcessor` serves one such lock.
//
// `process` runs on the engine's real-time thread: it never allocates,
// blocks, or logs. Its state is behind a `Mutex` only that thread locks
// (try-locked), and new pipelines reach it through a `PipelineHandoff`.
// `apply` runs on the control side.
//
// With a `SharedState`, the faders a control app sets are applied every
// call, and while the app watches, the signal before and after the
// pipeline is published (by one processor at a time).
//
// When the configuration asks for it, the main fader follows the device's
// endpoint volume (`syncSystemVolume`, fed from the engine's volume
// notifications): it shows the level, and the endpoint applies it.

import DSPAudio
import DSPConfig
import DSPPipeline
import DSPShared
import Synchronization

public final class APOProcessor: Sendable {
  /// The locked format.
  public let format: StreamFormat
  /// The most frames one `process` call may carry.
  public let maxFrames: Int

  private struct State: Sendable {
    var pipeline: Pipeline
    var input: AudioChunk
    var output: AudioChunk
  }

  /// What the control side keeps about the running configuration.
  private struct Control: Sendable {
    /// The text the running pipeline was built from (`nil` until one was).
    var json: String?
    /// Filter identities across rebuilds, so state carries over.
    var registry = FilterSlotRegistry()
    /// The running configuration asks the main fader to follow the system
    /// volume.
    var followsSystemVolume = false
    /// The main fader follows it now.
    var mainLinked = false
  }

  private let state: Mutex<State>
  private let control: Mutex<Control>
  private let handoff = PipelineHandoff()
  private let fault = Mutex<PipelineError?>(nil)
  private let skippedCycles = Atomic<Int>(0)
  private let processingParams = ProcessingParameters()
  private let shared: SharedState?
  /// Telemetry publisher identity within this process.
  private let publisherID = APOProcessor.nextID.add(1, ordering: .relaxed).newValue
  private static let nextID = Atomic<Int>(0)

  /// A processor that passes audio through unchanged until a configuration
  /// is applied.
  public init(format: StreamFormat, maxFrames: Int, shared: SharedState? = nil) throws {
    guard format.isValid, maxFrames > 0 else {
      throw ConfigError.validationError("Unusable APO format \(format), \(maxFrames) frames")
    }
    self.shared = shared
    self.format = format
    self.maxFrames = maxFrames
    var control = Control()
    let pipeline = try Pipeline(
      config: Self.passThrough(maxFrames: maxFrames), format: format,
      processingParams: processingParams, registry: &control.registry)
    self.control = Mutex(control)
    state = Mutex(
      State(
        pipeline: pipeline,
        input: AudioChunk(frames: maxFrames, channels: format.channels),
        output: AudioChunk(frames: maxFrames, channels: format.channels)))
  }

  deinit { shared?.releasePublisher(publisherID) }

  /// Whether this processor is the one publishing telemetry.
  public var isPublishing: Bool { shared?.claimPublisher(publisherID) ?? false }

  // MARK: Control side

  /// What `apply` did.
  public enum Outcome: Equatable, Sendable {
    /// A new pipeline was queued; the audio thread picks it up next call.
    case applied
    /// The text is what is already running.
    case unchanged
  }

  /// Build a pipeline from configuration text and queue it, keeping the
  /// filter state of the running one. Throws if the text does not parse or
  /// cannot run at `format`; the running pipeline is kept then.
  ///
  /// The `device` section's `chunksize` is ignored: the engine decides how
  /// many frames each call carries.
  @discardableResult
  public func apply(configJson json: String) throws -> Outcome {
    try control.withLock { control in
      handoff.collectRetired()
      guard json != control.json else { return .unchanged }
      var config = try ConfigLoader.parse(json: json)
      config.device.chunksize = maxFrames
      try ConfigLoader.validate(config, for: format)
      var pipeline = try Pipeline(
        config: config, format: format, processingParams: processingParams,
        registry: &control.registry)
      pipeline.inheritsState = true
      handoff.install(pipeline)
      control.json = json
      control.followsSystemVolume = config.device.followsSystemVolume
      return .applied
    }
  }

  /// While the configuration asks for it and the endpoint's volume is
  /// known, set the main fader to it (overriding anything else that set
  /// it) and leave the gain to the endpoint. Otherwise give the fader its
  /// own gain back. The endpoint volume is only read. Control side.
  public func syncSystemVolume(_ system: SystemVolume?) {
    control.withLock { control in
      guard control.followsSystemVolume, let system else { return unlinkMain(&control) }
      if !control.mainLinked {
        control.mainLinked = true
        processingParams.fader(.main).isAppliedBySystem = true
        shared?.isMainLinked = true
      }
      let level = system.asFader
      if !level.matches(mainFader) { setMainFader(level) }
    }
  }

  /// Whether the main fader follows the system volume.
  public var isMainLinked: Bool { control.withLock { $0.mainLinked } }

  /// The processor is done (unlocked): leave the fader as the block's own.
  public func unlinkMain() { control.withLock { unlinkMain(&$0) } }

  /// The fader returns to 0 dB, unmuted: the endpoint volume stays where
  /// it is, and keeps applying.
  private func unlinkMain(_ control: inout Control) {
    guard control.mainLinked else { return }
    control.mainLinked = false
    processingParams.fader(.main).isAppliedBySystem = false
    shared?.isMainLinked = false
    setMainFader(SystemVolume(volume: ProcessingParameters.defaultVolume, muted: false))
  }

  private var mainFader: SystemVolume {
    if let shared {
      let level = shared.fader(.main)
      return SystemVolume(volume: Double(level.volume), muted: level.mute)
    }
    return SystemVolume(volume: processingParams.targetVolume, muted: processingParams.isMuted)
  }

  private func setMainFader(_ level: SystemVolume) {
    shared?.setFader(.main, SharedState.FaderLevel(volume: Float(level.volume), mute: level.muted))
    processingParams.targetVolume = level.volume
    processingParams.isMuted = level.muted
  }

  /// The first processing error since the last call.
  public func takeFault() -> PipelineError? { fault.withLock { $0.take() } }

  /// Calls left unprocessed because the state was busy, since the last
  /// call. Only nonzero if `process` were called from two threads at once.
  public func takeSkippedCycles() -> Int { skippedCycles.exchange(0, ordering: .relaxed) }

  // MARK: Audio thread

  /// Process `frames` interleaved frames of `samples` in place. With
  /// `silent`, the buffer's contents are ignored and the pipeline runs on
  /// silence (so reverb and delay tails still ring out).
  ///
  /// Returns whether `samples` now holds processed audio. When it does
  /// not (bad arguments, a busy state, or a processing error), the caller
  /// should pass the buffer on as it was.
  public func process(_ samples: inout MutableSpan<Float>, frames: Int, silent: Bool) -> Bool {
    let channels = format.channels
    guard frames >= 0, frames <= maxFrames, samples.count >= frames * channels else {
      return false
    }
    let done: Bool? = state.withLockIfAvailable { state in
      _ = handoff.adopt(into: &state.pipeline)
      state.input.validFrames = frames
      for channel in 0..<channels {
        state.input.withMutableChannel(channel) { destination in
          if silent {
            for i in 0..<frames { destination[i] = 0 }
          } else {
            for i in 0..<frames { destination[i] = PrcFmt(samples[i * channels + channel]) }
          }
        }
      }
      let sharing: SharedState? =
        if let shared, shared.isTelemetryActive, shared.claimPublisher(publisherID) {
          shared
        } else {
          nil
        }
      shared?.applyFaders(to: processingParams)
      sharing?.publishCapture(state.input)
      do throws(PipelineError) {
        try state.pipeline.process(input: state.input, into: &state.output)
      } catch {
        _ = fault.withLockIfAvailable { fault in
          if fault == nil { fault = error }
        }
        return false
      }
      sharing?.publishPlayback(state.output)
      for channel in 0..<channels {
        state.output.withChannel(channel) { source in
          for i in 0..<frames { samples[i * channels + channel] = Float(source[i]) }
        }
      }
      return true
    }
    guard let done else {
      skippedCycles.wrappingAdd(1, ordering: .relaxed)
      return false
    }
    return done
  }

  private static func passThrough(maxFrames: Int) -> DSPConfiguration {
    DSPConfiguration(device: DeviceSettings(chunksize: maxFrames))
  }
}
