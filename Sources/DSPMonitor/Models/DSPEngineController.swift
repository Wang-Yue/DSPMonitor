// DSPEngineController - DSP engine lifecycle and config building

import DSPConfig
import DSPLib
import DSPLogging
import Observation
import SwiftUI

private let log = Logger(label: "DSPEngineController")

@MainActor
@Observable
final class DSPEngineController {
  let engine: DSPEngine
  let devices: AudioDeviceManager
  let settings: AudioSettings
  let pipeline: PipelineStore

  var status: ProcessingState = .inactive

  var applyConfigTask: Task<Void, Never>?

  // MARK: - Init

  init(
    engine: DSPEngine, devices: AudioDeviceManager, settings: AudioSettings,
    pipeline: PipelineStore, monitoring: MonitoringController
  ) {
    self.engine = engine
    self.devices = devices
    self.settings = settings
    self.pipeline = pipeline

    // Wire monitoring → controller callbacks, breaking the circular reference.
    monitoring.onStatusChange = { [weak self] newStatus in
      guard let self, newStatus != self.status else { return }
      self.status = newStatus
    }
    monitoring.onRestartEngine = { [weak self] in
      self?.startEngine()
    }
  }

  // MARK: - Engine Lifecycle

  func startEngine() {
    runApplyConfigTask()
  }

  func stopEngine() {
    applyConfigTask?.cancel()
    let applyTask = applyConfigTask
    applyConfigTask = nil

    Task {
      await applyTask?.value
      await engine.stop()
    }
  }

  // MARK: - Configuration Management

  func applyConfig() {
    guard status != .inactive else { return }
    runApplyConfigTask()
  }

  // MARK: - Volume / Mute

  func setVolume(_ db: Float) {
    setFaderVolume(fader: .main, db: db)
  }

  func toggleMute() {
    toggleFaderMute(fader: .main)
  }

  func setFaderVolume(fader: Fader, db: Float) {
    settings.setVolume(db, for: fader)
    Task { await engine.setFaderVolume(fader, db) }
  }

  func toggleFaderMute(fader: Fader) {
    let muted = !settings.isMuted(for: fader)
    settings.setMuted(muted, for: fader)
    Task { await engine.setFaderMute(fader, muted) }
  }

  // MARK: - Config Building

  func buildConfig() -> DSPConfiguration {
    let captureConfig = CaptureDeviceConfig(
      type: .coreAudio,
      channels: devices.playbackConfig.channels,
      device: devices.playbackConfig.deviceName
    )

    let playbackConfig = PlaybackDeviceConfig(
      type: .coreAudio,
      channels: devices.playbackConfig.channels,
      device: devices.playbackConfig.deviceName
    )

    var devicesConfig = DevicesConfig(
      samplerate: devices.playbackConfig.sampleRate,
      chunksize: settings.chunkSize,
      capture: captureConfig,
      playback: playbackConfig
    )

    if settings.silenceTimeout > 0 {
      devicesConfig.silenceThreshold = Double(settings.silenceThreshold)
      devicesConfig.silenceTimeout = Double(settings.silenceTimeout)
    }

    let built = pipeline.build(
      channels: devices.playbackConfig.channels, sampleRate: devices.playbackConfig.sampleRate)
    let filters = built.filters
    let mixers = built.mixers
    let pipelineSteps = built.steps

    var config = DSPConfiguration(devices: devicesConfig)
    if !filters.isEmpty { config.filters = filters }
    if !mixers.isEmpty { config.mixers = mixers }
    if !pipelineSteps.isEmpty { config.pipeline = pipelineSteps }

    return config
  }

  // MARK: - Private

  private func runApplyConfigTask() {
    guard devices.devicesAvailable() else { return }
    applyConfigTask?.cancel()
    applyConfigTask = Task {
      try? await Task.sleep(nanoseconds: 10_000_000)
      guard !Task.isCancelled else { return }
      await applyConfigAsync()
    }
  }

  private func apply(config: DSPConfiguration) async throws {
    let encoder = JSONEncoder()
    let data = try encoder.encode(config)
    guard let json = String(data: data, encoding: .utf8) else {
      throw AudioBackendError.configParse(message: "Failed to convert JSON data to UTF-8 string")
    }
    try await engine.start(configJson: json)
  }

  private func applyConfigAsync() async {
    pipeline.savePipelineStages()

    do {
      // Prime faders BEFORE sending config so the pipeline initialises at the right
      // level and doesn't see a difference that triggers a 0 dBFS ramp.
      for fader in Fader.allCases {
        await engine.setFaderMute(fader, settings.isMuted(for: fader))
        await engine.setFaderVolume(fader, settings.volume(for: fader))
      }

      if devices.playbackConfig.channels < 1 {
        throw AudioBackendError.configParse(
          message: "The selected CoreAudio output has no channels.")
      }

      let config = buildConfig()
      try await apply(config: config)
    } catch {
      log.error("Config apply failed: \(error.localizedDescription)")
    }
  }
}
