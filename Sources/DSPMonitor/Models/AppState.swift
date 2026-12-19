// AppState - Thin coordinator that owns and wires all domain objects

import DSPLib
import Foundation
import Observation
import SwiftUI

private let log = Logger(label: "AppState")

@MainActor
@Observable
final class AppState {
  let settings: AudioSettings
  let pipeline: PipelineStore
  let devices: AudioDeviceManager
  let monitoring: MonitoringController
  let levels: LevelState
  let spectrum: SpectrumEngine
  let spectroscope: SpectrogramEngine
  let vectorscope: VectorScopeEngine
  let dsp: DSPEngineController
  let logManager = LogManager()
  let vuSettings = VUSettings()

  /// True while the floating mini player replaces the main window, so the
  /// hidden window skips rendering.
  var isMiniPlayerActive = false

  // MARK: - Dashboard visibility

  var showLevelMetersInDashboard = AppState.loadFlag("show_levels_in_dashboard") {
    didSet { UserDefaults.standard.set(showLevelMetersInDashboard, forKey: "show_levels_in_dashboard") }
  }
  var showSpectrumInDashboard = AppState.loadFlag("show_spectrum_in_dashboard") {
    didSet { UserDefaults.standard.set(showSpectrumInDashboard, forKey: "show_spectrum_in_dashboard") }
  }
  var showSpectrogramInDashboard = AppState.loadFlag("show_spectrogram_in_dashboard") {
    didSet {
      UserDefaults.standard.set(showSpectrogramInDashboard, forKey: "show_spectrogram_in_dashboard")
    }
  }
  var showVectorScopeInDashboard = AppState.loadFlag("show_vectorscope_in_dashboard") {
    didSet {
      UserDefaults.standard.set(showVectorScopeInDashboard, forKey: "show_vectorscope_in_dashboard")
    }
  }
  var showAnalogVUInDashboard = AppState.loadFlag("show_analog_vu_in_dashboard") {
    didSet { UserDefaults.standard.set(showAnalogVUInDashboard, forKey: "show_analog_vu_in_dashboard") }
  }

  /// A dashboard flag that defaults to on when it was never stored.
  private static func loadFlag(_ key: String) -> Bool {
    UserDefaults.standard.object(forKey: key) as? Bool ?? true
  }

  init() {
    log.info("Initializing...")

    let engine = DSPEngine()
    // The app talks to its engine through an in-memory shared block, as the
    // Qt app does to the Linux daemon and the Windows APO. Faders persist in
    // the app's settings, so the host saves none.
    let shared = SharedState.inMemory()
    let link = ControlLink(shared)
    let hosting = Task { _ = await ControlHost.start(engine: engine, shared: shared) }
    let settings = AudioSettings()
    let pipeline = PipelineStore()
    let devices = AudioDeviceManager(engine: engine, settings: settings)

    let levels = LevelState()
    let spectrum = SpectrumEngine()
    let spectroscope = SpectrogramEngine()
    let vectorscope = VectorScopeEngine()

    let monitoring = MonitoringController(
      engine: engine, link: link, devices: devices, levels: levels, spectrum: spectrum,
      spectroscope: spectroscope, vectorscope: vectorscope)

    let dsp = DSPEngineController(
      engine: engine, link: link, hosting: hosting, devices: devices, settings: settings,
      pipeline: pipeline, monitoring: monitoring)

    self.settings = settings
    self.pipeline = pipeline
    self.devices = devices
    self.monitoring = monitoring
    self.levels = levels
    self.spectrum = spectrum
    self.spectroscope = spectroscope
    self.vectorscope = vectorscope
    self.dsp = dsp

    // Load persisted preferences.
    settings.loadPreferences()

    // Wire callbacks after all objects exist.
    settings.onChanged = { [weak dsp] in
      dsp?.applyConfig()
    }
    devices.onConfigChanged = { [weak dsp] in
      dsp?.applyConfig()
    }
    pipeline.onChanged = { [weak dsp] in
      dsp?.applyConfig()
    }
    pipeline.eqPresets = pipeline.loadEQPresets()
    pipeline.convPresets = pipeline.loadConvPresets()
    pipeline.loadPipelineStages()

    Task {
      await devices.fetchDevices()
    }
  }

  // MARK: - AppDelegate forwarding

  func savePipelineStages() { pipeline.savePipelineStages() }
  func saveEQPresets() { pipeline.saveEQPresets() }
}
