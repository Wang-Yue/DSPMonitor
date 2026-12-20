// AudioDeviceManager - The processed output device: which one, and the
// format it runs at.
//
// The device's format is not a setting. It is read from the device, and
// from the engine while it runs, so the pipeline is always built for what
// the device really does. The rate is the device's own (set in Audio MIDI
// Setup, or by the player); when it changes, the engine and the config
// follow.

import DSPLib
import Foundation
import Observation

private let log = Logger(label: "AudioDeviceManager")

@MainActor
@Observable
final class AudioDeviceManager {
  private static let deviceNameKey = "outputDeviceName"
  /// Per device name ("" for the default output): whether the main fader
  /// follows its system volume.
  private static let followSystemVolumeKey = "followSystemVolume"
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
      loadingDevice = true
      followSystemVolume = Self.loadFollowSystemVolume(defaults, deviceName)
      loadingDevice = false
      Task { await refreshDevice() }
    }
  }

  /// Whether the main fader follows the selected device's system volume
  /// (the menu bar volume), saved per device. Off by default.
  var followSystemVolume = false {
    didSet {
      guard followSystemVolume != oldValue, !loadingDevice else { return }
      var saved = defaults.dictionary(forKey: Self.followSystemVolumeKey) ?? [:]
      saved[deviceName ?? ""] = followSystemVolume
      defaults.set(saved, forKey: Self.followSystemVolumeKey)
      onConfigChanged?()
    }
  }
  @ObservationIgnored private var loadingDevice = false

  /// The format the device runs at, as last read.
  private(set) var format = StreamFormat(sampleRate: 48000, channels: 2)

  @ObservationIgnored private var deviceListWatcher: DeviceListWatcher?

  var channels: Int { format.channels }
  var sampleRate: Int { format.sampleRate }

  /// The chunk size the running engine reports. It differs from the
  /// setting when the device refuses that buffer size.
  var runningChunkSize: Int?

  var latencyMs: Double {
    Double(runningChunkSize ?? settings.chunkSize) / Double(sampleRate) * 1000.0
  }

  // MARK: - Init

  init(engine: DSPEngine, settings: AudioSettings) {
    self.engine = engine
    self.settings = settings
    deviceName = Self.loadDeviceName(defaults)
    followSystemVolume = Self.loadFollowSystemVolume(defaults, deviceName)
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

  /// Re-read the selected device's format.
  func refreshDevice() async {
    let name = deviceName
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

  private static func loadFollowSystemVolume(_ defaults: UserDefaults, _ name: String?) -> Bool {
    defaults.dictionary(forKey: followSystemVolumeKey)?[name ?? ""] as? Bool ?? false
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
