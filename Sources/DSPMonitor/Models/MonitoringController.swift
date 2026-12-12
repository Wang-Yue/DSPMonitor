// MonitoringController - State and VU level subscriptions

import AppKit
import DSPConfig
import DSPLib
import DSPLogging
import Foundation
import Observation

private let log = Logger(label: "MonitoringController")

@MainActor
@Observable
final class MonitoringController {
  let engine: DSPEngine
  let devices: AudioDeviceManager

  var pollingRate: Double = 10.0 {
    didSet {
      UserDefaults.standard.set(pollingRate, forKey: "pollingRate")
    }
  }

  /// Fired with the new ProcessingState whenever DSP engine reports a state change.
  var onStatusChange: ((ProcessingState) -> Void)?
  /// Fired when a CaptureFormatChange stop reason requires restarting the engine.
  var onRestartEngine: (() -> Void)?

  /// Current status to avoid late VU updates during inactive state.
  private var currentStatus: ProcessingState = .inactive

  // MARK: - Init

  init(
    engine: DSPEngine,
    devices: AudioDeviceManager
  ) {
    self.engine = engine
    self.devices = devices

    let savedPollingRate = UserDefaults.standard.double(forKey: "pollingRate")
    self.pollingRate = savedPollingRate > 0 ? savedPollingRate : 10.0

    // `self` is only held for the duration of each poll, never across the
    // sleep, so the loop ends once the controller is released.
    Task { @MainActor [weak self] in
      while let interval = await self?.pollOnce() {
        try? await Task.sleep(for: .seconds(interval))
      }
    }
  }

  /// Polls once and returns the delay before the next poll.
  private func pollOnce() async -> Double {
    await poll()
    return 1.0 / pollingRate
  }

  private func poll() async {
    // Poll Status
    let update = await engine.getStatus()
    handleStateUpdate(
      state: update.state,
      stopReason: update.stopReason
    )
  }

  // MARK: - State Change Handling

  private func handleStateUpdate(state: ProcessingState, stopReason: ProcessingStopReason) {
    if state != currentStatus {
      currentStatus = state
      onStatusChange?(state)
    }

    switch stopReason {
    case .none:
      break
    case .done:
      break
    case .captureError(let message):
      log.error("Capture error: \(message)")
    case .playbackError(let message):
      log.error("Playback error: \(message)")
    case .captureFormatChange(let newRate):
      log.info("Capture format change detected, switching to \(newRate) Hz")
      devices.playbackConfig.sampleRate = newRate
      onRestartEngine?()
    case .playbackFormatChange(let newRate):
      log.info("Playback format change detected, switching to \(newRate) Hz")
      devices.playbackConfig.sampleRate = newRate
      onRestartEngine?()
    case .unknownError(let message):
      log.error("Unknown error: \(message)")
    }
  }
}
