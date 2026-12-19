// DSPEngineController - DSP engine lifecycle and config building
//
// Faders go through the engine's shared block (`ControlLink`), as in the Qt
// app; configurations go to the engine directly.

import DSPLib
import Observation
import SwiftUI

private let log = Logger(label: "DSPEngineController")

@MainActor
@Observable
final class DSPEngineController {
  let engine: DSPEngine
  let link: ControlLink
  /// Done once the engine serves the block (see `ControlHost`).
  let hosting: Task<Void, Never>
  let devices: AudioDeviceManager
  let settings: AudioSettings
  let pipeline: PipelineStore

  var status: ProcessingState = .inactive

  var applyConfigTask: Task<Void, Never>?

  // MARK: - Init

  init(
    engine: DSPEngine, link: ControlLink, hosting: Task<Void, Never>,
    devices: AudioDeviceManager, settings: AudioSettings, pipeline: PipelineStore,
    monitoring: MonitoringController
  ) {
    self.engine = engine
    self.link = link
    self.hosting = hosting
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
    // The system volume sets a linked main fader.
    if fader == .main, settings.mainFollowsSystem { return }
    settings.setVolume(db, for: fader)
    link.setFader(fader, volume: db)
  }

  func toggleFaderMute(fader: Fader) {
    if fader == .main, settings.mainFollowsSystem { return }
    let muted = !settings.isMuted(for: fader)
    settings.setMuted(muted, for: fader)
    link.setFader(fader, mute: muted)
  }

  // MARK: - Config Building

  /// The config for the selected device at the format it runs at.
  func buildConfig() -> DSPConfiguration {
    var device = DeviceSettings(name: devices.deviceName, chunksize: settings.chunkSize)
    if devices.followSystemVolume { device.followSystemVolume = true }
    if settings.silenceTimeout > 0 {
      device.silenceThreshold = Double(settings.silenceThreshold)
      device.silenceTimeout = Double(settings.silenceTimeout)
    }

    let built = pipeline.build(channels: devices.channels, sampleRate: devices.sampleRate)
    return DSPConfiguration(
      device: device,
      filters: built.filters.isEmpty ? nil : built.filters,
      mixers: built.mixers.isEmpty ? nil : built.mixers,
      pipeline: built.steps.isEmpty ? nil : built.steps)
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
    await hosting.value

    do {
      // Faders before the config, so the pipeline starts at their level
      // instead of ramping to it. A linked main fader is the engine's.
      for fader in Fader.allCases where !(fader == .main && settings.mainFollowsSystem) {
        link.setFader(
          fader,
          SharedState.FaderLevel(
            volume: settings.volume(for: fader), mute: settings.isMuted(for: fader)))
      }

      if devices.channels < 1 {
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
