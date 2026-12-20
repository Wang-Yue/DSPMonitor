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

  /// The pipeline, which owns the working buffers the samples are
  /// converted into and back out of.
  private struct State: Sendable {
    var pipeline: Pipeline
  }

  /// What the control side keeps about the running configuration.
  private struct Control: Sendable {
    /// The text the running pipeline was built from (`nil` until one was).
    var json: String?
    /// Builds every pipeline of this lock, so state carries over.
    var builder: PipelineBuilder
    /// The running configuration asks the main fader to follow the system
    /// volume.
    var followsSystemVolume = false
    var mainLink: MainFaderLink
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
    var control = Control(
      builder: PipelineBuilder(processingParams: processingParams),
      mainLink: MainFaderLink(params: processingParams, shared: shared))
    let pipeline = try control.builder.build(
      Self.passThrough(maxFrames: maxFrames), format: format, inheritingState: false)
    self.control = Mutex(control)
    state = Mutex(State(pipeline: pipeline))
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
      let pipeline = try control.builder.build(config, format: format, inheritingState: true)
      handoff.install(pipeline)
      control.json = json
      control.followsSystemVolume = config.device.followsSystemVolume
      return .applied
    }
  }

  /// While the configuration asks for it and the endpoint's volume is
  /// known, the main fader follows it (see `MainFaderLink`). Control side.
  @discardableResult
  public func syncSystemVolume(_ system: SystemVolume?) -> MainFaderLink.Change? {
    control.withLock { control in
      control.mainLink.sync(follows: control.followsSystemVolume, system: system)
    }
  }

  /// Whether the main fader follows the system volume.
  public var isMainLinked: Bool { control.withLock { $0.mainLink.isLinked } }

  /// The processor is done (unlocked): leave the fader as the block's own.
  @discardableResult
  public func unlinkMain() -> MainFaderLink.Change? { control.withLock { $0.mainLink.unlink() } }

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
      do throws(PipelineError) {
        try state.pipeline.load(frames: frames) { chunk in
          for channel in 0..<channels {
            chunk.withMutableChannel(channel) { destination in
              if silent {
                for i in 0..<frames { destination[i] = 0 }
              } else {
                for i in 0..<frames { destination[i] = PrcFmt(samples[i * channels + channel]) }
              }
            }
          }
        }
      } catch {
        report(error)
        return false
      }
      let sharing: SharedState? =
        if let shared, shared.isTelemetryActive, shared.claimPublisher(publisherID) {
          shared
        } else {
          nil
        }
      shared?.applyFaders(to: processingParams)
      if let sharing { state.pipeline.withInput { sharing.publishCapture($0) } }
      do throws(PipelineError) {
        try state.pipeline.run()
      } catch {
        report(error)
        return false
      }
      state.pipeline.withOutput { result in
        sharing?.publishPlayback(result)
        for channel in 0..<channels {
          result.withChannel(channel) { source in
            for i in 0..<frames { samples[i * channels + channel] = Float(source[i]) }
          }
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

  /// Keep the first processing error for the control side.
  private func report(_ error: PipelineError) {
    _ = fault.withLockIfAvailable { fault in
      if fault == nil { fault = error }
    }
  }

  private static func passThrough(maxFrames: Int) -> DSPConfiguration {
    DSPConfiguration(device: DeviceSettings(chunksize: maxFrames))
  }
}
