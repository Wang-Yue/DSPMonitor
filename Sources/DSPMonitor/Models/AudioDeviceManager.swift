// AudioDeviceManager - The processed output device: which one, and the
// format it runs at.
//
// The device's format is not a setting. It is read from the device, and
// from the engine while it runs, so the pipeline is always built for what
// the device really does. Changing the sample rate here changes the
// device's own rate; the engine follows.

import DSPBackend
import DSPConfig
import DSPCoreAudio
import DSPLib
import DSPLogging
import Foundation
import Observation

private let log = Logger(label: "AudioDeviceManager")

@MainActor
@Observable
final class AudioDeviceManager {
  private static let deviceNameKey = "outputDeviceName"
  /// Where earlier versions kept the device (with a rate and channel count).
  private static let legacyConfigKey = "playbackConfig"

  let defaults = UserDefaults.standard
  let engine: DSPEngine
  let settings: AudioSettings

  /// Fired when the device or its format changed, so the DSP config must
  /// be rebuilt.
  var onConfigChanged: (() -> Void)?

  var playbackDevices: [AudioDevice] = []

  /// The selected output device; `nil` for the system default.
  var deviceName: String? {
    didSet {
      guard deviceName != oldValue else { return }
      defaults.set(deviceName, forKey: Self.deviceNameKey)
      Task { await refreshDevice() }
    }
  }

  /// The format the device runs at, as last read.
  private(set) var format = StreamFormat(sampleRate: 48000, channels: 2)
  /// Rates and channel counts the device supports.
  private(set) var capabilities: AudioDeviceDescriptor?

  @ObservationIgnored private var deviceListWatcher: DeviceListWatcher?

  var channels: Int { format.channels }
  var sampleRate: Int { format.sampleRate }

  /// Rates the device supports at its current channel count.
  var rateOptions: [Int] {
    guard let set = capabilities?.capability_sets.first else { return [] }
    let matching = set.capabilities.filter { $0.channels == channels }
    let source = matching.isEmpty ? set.capabilities : matching
    return Set(source.flatMap { $0.samplerates.map(\.samplerate) }).sorted()
  }

  var latencyMs: Double {
    Double(settings.chunkSize) / Double(sampleRate) * 1000.0
  }

  // MARK: - Init

  init(engine: DSPEngine, settings: AudioSettings) {
    self.engine = engine
    self.settings = settings
    deviceName = Self.loadDeviceName(defaults)
    startDeviceChangeListener()
  }

  // MARK: - Device

  func fetchDevices() async {
    playbackDevices = await engine.outputDevices()
    await refreshDevice()
  }

  func refreshDevices() {
    Task { await fetchDevices() }
  }

  /// Re-read the selected device's capabilities and format.
  func refreshDevice() async {
    let name = deviceName
    capabilities = if let name { await engine.deviceCapabilities(name: name) } else { nil }
    do {
      adopt(try await engine.deviceFormat(name: name))
    } catch {
      log.error("Cannot read the format of \(name ?? "the default output"): \(error.localizedDescription)")
    }
  }

  /// Record the format the device (or the running engine) reports, and
  /// rebuild the config if it changed.
  func adopt(_ newFormat: StreamFormat) {
    guard newFormat.isValid, newFormat != format else { return }
    log.info("\(deviceName ?? "Default output") runs at \(newFormat)")
    format = newFormat
    onConfigChanged?()
  }

  /// Ask the device to run at `rate`.
  func setSampleRate(_ rate: Int) {
    guard rate != sampleRate else { return }
    let name = deviceName
    Task {
      do {
        try await engine.setDeviceSampleRate(rate, name: name)
      } catch {
        log.error("Cannot switch to \(rate) Hz: \(error.localizedDescription)")
      }
      await refreshDevice()
    }
  }

  // MARK: - Helpers

  func devicesAvailable() -> Bool {
    guard let deviceName else { return true }
    return playbackDevices.contains(where: { $0.name == deviceName })
  }

  // MARK: - System Device Change Listener

  func startDeviceChangeListener() {
    guard deviceListWatcher == nil else { return }
    deviceListWatcher = DeviceListWatcher { [weak self] in
      Task { @MainActor in
        log.info("Audio devices changed, refreshing list")
        self?.refreshDevices()
      }
    }
  }

  private static func loadDeviceName(_ defaults: UserDefaults) -> String? {
    if let name = defaults.string(forKey: deviceNameKey) { return name.isEmpty ? nil : name }
    // Carry the device over from the old per-device config, once.
    struct Legacy: Decodable {
      struct Descriptor: Decodable { let name: String }
      let capabilities: Descriptor
    }
    guard let data = defaults.data(forKey: legacyConfigKey),
      let legacy = try? JSONDecoder().decode(Legacy.self, from: data)
    else { return nil }
    defaults.removeObject(forKey: legacyConfigKey)
    let name = legacy.capabilities.name
    return name.isEmpty ? nil : name
  }
}
