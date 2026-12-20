// MonitoringController - Polls engine status, signal levels, spectra and samples
//
// Through the engine's shared block (`ControlLink`), as the Qt app does with
// the Linux daemon and the Windows APO; only why the engine stopped comes
// from the engine itself.

import AppKit
import DSPLib
import Foundation
import Observation

private let log = Logger(label: "MonitoringController")

@MainActor
@Observable
final class MonitoringController {
  let engine: DSPEngine
  let link: ControlLink
  let devices: AudioDeviceManager
  let levels: LevelState
  let spectrum: SpectrumEngine
  let spectroscope: SpectrogramEngine
  let vectorscope: VectorScopeEngine

  var pollingRate: Double = 10.0 {
    didSet {
      UserDefaults.standard.set(pollingRate, forKey: "pollingRate")
    }
  }

  /// Fired with the new ProcessingState whenever DSP engine reports a state change.
  var onStatusChange: ((ProcessingState) -> Void)?
  /// Fired when the engine stopped because the config no longer fits the
  /// device's format, and the config was rebuilt for the new one.
  var onRestartEngine: (() -> Void)?

  /// Current status to avoid late updates during inactive state.
  private var currentStatus: ProcessingState = .inactive

  /// Capture and playback share the device's channel count.
  private var channels: Int { devices.channels }

  private var isProducing: Bool { currentStatus != .inactive && currentStatus != .paused }

  // MARK: - Init

  init(
    engine: DSPEngine,
    link: ControlLink,
    devices: AudioDeviceManager,
    levels: LevelState,
    spectrum: SpectrumEngine,
    spectroscope: SpectrogramEngine,
    vectorscope: VectorScopeEngine
  ) {
    self.engine = engine
    self.link = link
    self.devices = devices
    self.levels = levels
    self.spectrum = spectrum
    self.spectroscope = spectroscope
    self.vectorscope = vectorscope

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
    let stopReason = await engine.getStatus().stopReason
    // The engine follows the device's format by itself; the config has to
    // follow too (rate-dependent stages, channel layout).
    if let format = link.format { devices.adopt(format) }
    let chunkSize = link.state == .inactive ? nil : link.chunkSize
    if devices.runningChunkSize != chunkSize { devices.runningChunkSize = chunkSize }
    adoptLinkedMain(link.linkedMain)
    handleStateUpdate(state: link.state, stopReason: stopReason)

    // The engine publishes the signal while someone watches.
    let watching =
      levels.visibilityCount + spectrum.visibilityCount + spectroscope.visibilityCount
      + vectorscope.visibilityCount > 0
    if watching { link.watch() }

    pollLevels()
    pollSpectrum()
    pollSpectroscope()
    pollVectorScope()
  }

  private func pollLevels() {
    guard isProducing, levels.visibilityCount > 0 else {
      levels.reset(captureChannels: channels, playbackChannels: channels)
      return
    }
    let vu = link.levels()
    levels.update(
      capturePeak: vu.capture_peak.map { max(-100.0, $0) },
      captureRms: vu.capture_rms.map { max(-100.0, $0) },
      playbackPeak: vu.playback_peak.map { max(-100.0, $0) },
      playbackRms: vu.playback_rms.map { max(-100.0, $0) }
    )
  }

  private func pollSpectrum() {
    guard isProducing, spectrum.visibilityCount > 0,
      let data = fetchSpectrum(
        isCapture: spectrum.isCapture, channel: spectrum.channel,
        minFreq: spectrum.minFreq, maxFreq: spectrum.maxFreq, nBins: spectrum.nBins)
    else {
      spectrum.reset()
      return
    }
    spectrum.updateSpectrum(frequencies: data.frequencies, magnitudes: data.magnitudes)
  }

  private func pollSpectroscope() {
    guard isProducing, spectroscope.visibilityCount > 0,
      let data = fetchSpectrum(
        isCapture: spectroscope.isCapture, channel: spectroscope.channel,
        minFreq: spectroscope.minFreq, maxFreq: spectroscope.maxFreq,
        nBins: spectroscope.nBins)
    else {
      spectroscope.reset()
      return
    }
    spectroscope.updateSpectrum(frequencies: data.frequencies, magnitudes: data.magnitudes)
  }

  private func pollVectorScope() {
    guard isProducing, vectorscope.visibilityCount > 0 else {
      vectorscope.reset()
      return
    }
    do {
      let sampleRate = Double(devices.sampleRate)
      let samples = try link.samples(
        isCapture: vectorscope.isCapture,
        frames: Int(vectorscope.framesToFetch(sampleRate: sampleRate)))
      vectorscope.updateSamples(left: samples.left, right: samples.right)
    } catch {
      if !Self.isWarmingUp(error) { log.error("Failed to get samples: \(error.localizedDescription)") }
      vectorscope.reset()
    }
  }

  private func fetchSpectrum(
    isCapture: Bool, channel: Int?, minFreq: Double, maxFreq: Double, nBins: UInt32
  ) -> Spectrum? {
    do {
      return try link.spectrum(
        isCapture: isCapture, channel: channel, minFreq: minFreq, maxFreq: maxFreq,
        bins: Int(nBins))
    } catch {
      if !Self.isWarmingUp(error) { log.error("Failed to get spectrum: \(error.localizedDescription)") }
      return nil
    }
  }

  /// Nothing published yet: the engine starts publishing once it sees the
  /// app watch.
  private static func isWarmingUp(_ error: any Error) -> Bool {
    if case AudioBackendError.bufferEmpty = error { true } else { false }
  }

  /// While the main fader follows the system volume, show the engine's
  /// level; once it stops, the engine has put it back to 0 dB.
  private func adoptLinkedMain(_ linked: SystemVolume?) {
    let settings = devices.settings
    let wasLinked = settings.mainFollowsSystem
    if wasLinked != (linked != nil) { settings.mainFollowsSystem = linked != nil }
    let level = linked ?? (wasLinked ? SystemVolume(volume: 0, muted: false) : nil)
    guard let level else { return }
    let volume = Float(level.volume)
    if abs(settings.volume - volume) > Float(SystemVolume.tolerance) { settings.volume = volume }
    if settings.isMuted != level.muted { settings.isMuted = level.muted }
  }

  // MARK: - State Change Handling

  private func handleStateUpdate(state: ProcessingState, stopReason: ProcessingStopReason) {
    if state != currentStatus {
      currentStatus = state
      onStatusChange?(state)
      if !isProducing {
        levels.reset(captureChannels: channels, playbackChannels: channels)
        spectrum.reset()
        spectroscope.reset()
        vectorscope.reset()
      }
    }

    switch stopReason {
    case .none:
      break
    case .done:
      break
    case .deviceError(let message):
      log.error("Device error: \(message)")
    case .formatChange(let format):
      // Restart with a config rebuilt for the new format. Only once per
      // format, so a config that cannot fit it does not loop.
      if format != devices.format {
        log.info("Device moved to \(format); rebuilding the config")
        devices.adopt(format)
        onRestartEngine?()
      }
    case .unknownError(let message):
      log.error("Unknown error: \(message)")
    }
  }
}
