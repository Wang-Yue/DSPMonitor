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
  let capture: CaptureStream
  let playback: PlaybackStream
  private let processingParams: ProcessingParameters

  /// Open both devices and start audio. Playback starts first so the
  /// capture side never feeds a stopped consumer.
  init(config: DSPConfiguration, processingParams: ProcessingParameters) throws {
    let devices = config.devices
    let pipeline = try Pipeline(
      config: config, processingParams: processingParams,
      explicitChunkSize: devices.chunksize)

    let playback = try PlaybackStream(
      deviceName: devices.playback.device, channels: devices.playback.channels,
      sampleRate: devices.samplerate, chunkSize: devices.chunksize)
    let render = RenderEngine(
      pipeline: pipeline, ring: playback.ring, playback: playback.state,
      silence: SilenceDetector(
        thresholdDb: devices.silenceThreshold ?? 0,
        timeoutSeconds: devices.silenceTimeout ?? 0,
        samplerate: devices.samplerate, chunksize: devices.chunksize))
    let capture = try CaptureStream(
      deviceName: devices.capture.device, channels: devices.capture.channels,
      sampleRate: devices.samplerate, chunkSize: devices.chunksize,
      onInput: { input in render.render(input) })

    self.config = config
    self.processingParams = processingParams
    self.render = render
    self.capture = capture
    self.playback = playback

    try playback.start()
    try capture.start()
  }

  deinit { stop() }

  /// Rebuild the pipeline for `newConfig` (same devices) without touching
  /// the audio devices.
  func reload(_ newConfig: DSPConfiguration) throws {
    let pipeline = try Pipeline(
      config: newConfig, processingParams: processingParams,
      explicitChunkSize: config.devices.chunksize)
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
