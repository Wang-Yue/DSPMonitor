// One run of the engine: the device, opened at its current format for a
// given configuration, and the render core in front of it.

import DSPAudio
import DSPBackend
import DSPConfig
import DSPPipeline
import DSPShared

/// Owned by the `SwiftDSPEngine` actor; never shared across threads (the IO
/// threads only see the `Sendable` render core and output queue).
final class EngineSession {
  private(set) var config: DSPConfiguration
  /// The format the pipeline is built for: the device's.
  private(set) var format: StreamFormat
  let render: RenderEngine
  let output: PlaybackQueue
  let stream: any AudioStream
  /// Builds every pipeline of this session, so a rebuilt pipeline can take
  /// over the running one's filter state.
  private var builder: PipelineBuilder
  /// How the device's cycles are chunked; the pipeline is built for
  /// `chunking.frames`.
  let chunking: Chunking

  /// Why opening a session failed: the configuration cannot run at the
  /// device's format, or the device itself failed.
  enum OpenError: Error, CustomStringConvertible {
    case configuration(any Error)
    case device(BackendError)

    var description: String {
      switch self {
      case .configuration(let error): "\(error)"
      case .device(let error): error.description
      }
    }
  }

  /// Build the pipeline for `format` and start audio on the device.
  /// `config` must already be validated for `format`.
  init(
    backend: any AudioBackend,
    config: DSPConfiguration,
    format: StreamFormat,
    processingParams: ProcessingParameters,
    shared: SharedState? = nil,
    onEvent: @escaping @Sendable () -> Void
  ) throws(OpenError) {
    let device = config.device
    let chunking = backend.chunking(deviceName: device.name, configured: device.chunksize)
    var builder = PipelineBuilder(processingParams: processingParams)
    let pipeline: Pipeline
    do {
      pipeline = try builder.build(
        Self.chunked(config, chunking), format: format, inheritingState: false)
    } catch {
      throw .configuration(error)
    }

    let output = PlaybackQueue(channels: format.channels, chunkSize: chunking.maxFrames)
    let followsCycles = if case .cycles = chunking { true } else { false }
    let render = RenderEngine(
      pipeline: pipeline, output: output,
      silence: Self.silenceDetector(device, sampleRate: format.sampleRate),
      followsCycles: followsCycles, shared: shared, processingParams: processingParams)
    let stream: any AudioStream
    do throws(BackendError) {
      stream = try backend.openStream(
        deviceName: device.name, format: format, chunkSize: chunking.frames, output: output,
        onEvent: onEvent, onInput: { input in render.render(input) })
      try stream.start()
    } catch {
      throw .device(error)
    }

    self.config = config
    self.format = format
    self.builder = builder
    self.chunking = chunking
    self.render = render
    self.output = output
    self.stream = stream
  }

  deinit { stop() }

  /// Rebuild the pipeline for `newConfig` without touching the device.
  /// `change` must be below `.device` (see `ConfigChange`), and `newConfig`
  /// already validated for `format`.
  ///
  /// The new pipeline continues from the running one's filter state for
  /// every kind of change, not only `.filterParameters`. Filters are
  /// matched by a stable identity (name, channel, occurrence, kind), so a
  /// filter that survives a mixer or step change is the same filter.
  /// Carrying its state over avoids the click a reset makes, which matters
  /// because the app rebuilds the pipeline on every edit (dragging a
  /// balance slider is a mixer change; adding a stage is a pipeline
  /// change).
  func reload(_ newConfig: DSPConfiguration, change: ConfigChange) throws {
    precondition(change < .device, "a device change needs a new session")
    let pipeline = try builder.build(
      Self.chunked(newConfig, chunking), format: format, inheritingState: true)
    render.collectRetired()
    render.install(pipeline)
    config = newConfig
  }

  /// Move to `newFormat` without reopening the device, if only the rate
  /// changed and the stream can follow (see `AudioStream.follow`). The
  /// filters restart from silence: their state belongs to the old rate.
  /// `config` must already be validated for `newFormat`.
  func follow(_ newFormat: StreamFormat) throws -> Bool {
    guard newFormat.channels == format.channels else { return false }
    let pipeline = try builder.build(
      Self.chunked(config, chunking), format: newFormat, inheritingState: false)
    guard stream.follow(newFormat) else { return false }
    render.collectRetired()
    render.install(
      pipeline, silence: Self.silenceDetector(config.device, sampleRate: newFormat.sampleRate))
    format = newFormat
    return true
  }

  /// Frames per chunk as the device runs: the last cycle's when following
  /// the cycles.
  var chunkSize: Int {
    guard case .cycles = chunking else { return chunking.frames }
    let frames = render.cycleFrames
    return frames > 0 ? frames : chunking.frames
  }

  /// Stop audio. Idempotent.
  func stop() {
    stream.stop()
  }

  private static func silenceDetector(_ device: DeviceSettings, sampleRate: Int)
    -> SilenceDetector
  {
    SilenceDetector(
      thresholdDb: device.silenceThreshold ?? 0, timeoutSeconds: device.silenceTimeout ?? 0,
      samplerate: sampleRate)
  }

  /// `config` with the chunk size the pipeline is built for.
  private static func chunked(_ config: DSPConfiguration, _ chunking: Chunking)
    -> DSPConfiguration
  {
    var config = config
    config.device.chunksize = chunking.frames
    return config
  }
}
