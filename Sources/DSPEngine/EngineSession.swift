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
  private let processingParams: ProcessingParameters
  /// Filter identities for every pipeline built in this session, so a
  /// rebuilt pipeline can take over the running one's filter state.
  private var registry = FilterSlotRegistry()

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
    var registry = FilterSlotRegistry()
    let pipeline: Pipeline
    do {
      pipeline = try Pipeline(
        config: config, format: format, processingParams: processingParams, registry: &registry)
    } catch {
      throw .configuration(error)
    }

    let output = PlaybackQueue(channels: format.channels, chunkSize: device.chunksize)
    let render = RenderEngine(
      pipeline: pipeline, output: output,
      silence: Self.silenceDetector(device, sampleRate: format.sampleRate),
      shared: shared, processingParams: processingParams)
    let stream: any AudioStream
    do throws(BackendError) {
      stream = try backend.openStream(
        deviceName: device.name, format: format, chunkSize: device.chunksize, output: output,
        onEvent: onEvent, onInput: { input in render.render(input) })
      try stream.start()
    } catch {
      throw .device(error)
    }

    self.config = config
    self.format = format
    self.processingParams = processingParams
    self.registry = registry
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
    var pipeline = try Pipeline(
      config: newConfig, format: format, processingParams: processingParams, registry: &registry)
    pipeline.inheritsState = true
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
    let pipeline = try Pipeline(
      config: config, format: newFormat, processingParams: processingParams, registry: &registry)
    guard stream.follow(newFormat) else { return false }
    render.collectRetired()
    render.install(
      pipeline, silence: Self.silenceDetector(config.device, sampleRate: newFormat.sampleRate))
    format = newFormat
    return true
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
      samplerate: sampleRate, chunksize: device.chunksize)
  }
}
