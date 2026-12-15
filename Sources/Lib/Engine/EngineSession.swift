// One run of the engine: the devices, opened for a given configuration,
// and the render core between them.

import DSPAudio
import DSPBackend
import DSPConfig
import DSPPipeline

/// Owned by the `SwiftDSPEngine` actor; never shared across threads (the IO
/// threads only see the `Sendable` render core and playback state).
final class EngineSession {
  private(set) var config: DSPConfiguration
  let render: RenderEngine
  let capture: any AudioCaptureStream
  let playback: any AudioPlaybackStream
  private let processingParams: ProcessingParameters
  /// Filter identities for every pipeline built in this session, so a
  /// rebuilt pipeline can take over the running one's filter state.
  private var registry = FilterSlotRegistry()

  /// Open both devices and start audio. Playback starts first so the
  /// capture side never feeds a stopped consumer.
  init(
    backend: any AudioBackend,
    config: DSPConfiguration,
    processingParams: ProcessingParameters,
    autoSampleRate: Bool = false,
    onDeviceEvent: (@Sendable () -> Void)? = nil
  ) throws {
    let devices = config.devices
    var registry = FilterSlotRegistry()
    let pipeline = try Pipeline(
      config: config, processingParams: processingParams,
      explicitChunkSize: devices.chunksize, registry: &registry)

    let playback = try backend.makePlaybackStream(
      deviceName: devices.playback.device, channels: devices.playback.channels,
      sampleRate: devices.samplerate, chunkSize: devices.chunksize,
      onDeviceEvent: onDeviceEvent)
    let render = RenderEngine(
      pipeline: pipeline, ring: playback.ring, playback: playback.playbackState,
      silence: SilenceDetector(
        thresholdDb: devices.silenceThreshold ?? 0,
        timeoutSeconds: devices.silenceTimeout ?? 0,
        samplerate: devices.samplerate, chunksize: devices.chunksize))
    let capture = try backend.makeCaptureStream(
      deviceName: devices.capture.device, channels: devices.capture.channels,
      sampleRate: devices.samplerate, autoSampleRate: autoSampleRate, chunkSize: devices.chunksize,
      onDeviceEvent: onDeviceEvent,
      onInput: { input in render.render(input) })

    self.config = config
    self.processingParams = processingParams
    self.registry = registry
    self.render = render
    self.capture = capture
    self.playback = playback

    try playback.start()
    try capture.start()
  }

  deinit { stop() }

  /// Rebuild the pipeline for `newConfig` without touching the audio
  /// devices. `change` must be below `.devices` (see `ConfigChange`).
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
    precondition(change < .devices, "a device change needs a new session")
    var pipeline = try Pipeline(
      config: newConfig, processingParams: processingParams,
      explicitChunkSize: config.devices.chunksize, registry: &registry)
    pipeline.inheritsState = true
    render.collectRetired()
    render.install(pipeline)
    config = newConfig
  }

  /// Stop both devices (capture first, so nothing feeds a stopped
  /// playback). Idempotent.
  func stop() {
    capture.stop()
    playback.stop()
  }
}
