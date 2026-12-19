// A device's volume control, as the menu bar's volume slider and the volume
// keys move it: a level in dB and a mute, on the device's main element or,
// for devices without one, on each output channel. Only read, never set.

import CoreAudio
import DSPBackend
import DSPConfig

struct CoreAudioVolume {
  private let device: AudioDeviceID
  /// The elements carrying the level: the main element, or the channels.
  let levelElements: [AudioObjectPropertyElement]
  /// The elements carrying the mute (empty: the device cannot mute).
  let muteElements: [AudioObjectPropertyElement]

  /// The device's volume control, or nil if it has none the user can move.
  init?(device: AudioDeviceID) {
    self.device = device
    let channels = UInt32(CoreAudioDevice.channelCount(of: device, scope: .output))
    let candidates = [kAudioObjectPropertyElementMain] + Array(1...max(channels, 1))
    func settable(_ selector: AudioObjectPropertySelector) -> [AudioObjectPropertyElement] {
      let usable = candidates.filter {
        CoreAudioDevice.isSettable(device, Self.address(selector, $0))
      }
      // The main element alone, if it has the control.
      return usable.first == kAudioObjectPropertyElementMain
        ? [kAudioObjectPropertyElementMain] : usable
    }
    levelElements = settable(kAudioDevicePropertyVolumeDecibels)
    muteElements = settable(kAudioDevicePropertyMute)
    guard !levelElements.isEmpty else { return nil }
  }

  /// The properties to watch for changes.
  var addresses: [AudioObjectPropertyAddress] {
    levelElements.map { Self.address(kAudioDevicePropertyVolumeDecibels, $0) }
      + muteElements.map { Self.address(kAudioDevicePropertyMute, $0) }
  }

  static func address(_ selector: AudioObjectPropertySelector, _ element: AudioObjectPropertyElement)
    -> AudioObjectPropertyAddress
  {
    AudioObjectPropertyAddress(
      mSelector: selector, mScope: kAudioObjectPropertyScopeOutput, mElement: element)
  }

  private func level(_ element: AudioObjectPropertyElement) -> Double? {
    CoreAudioDevice.get(
      device, Self.address(kAudioDevicePropertyVolumeDecibels, element), initial: Float32(0)
    ).map(Double.init)
  }

  /// The level now (the loudest channel's) and whether it is muted (every
  /// muting element is).
  var reading: SystemVolume? {
    let levels = levelElements.compactMap(level)
    guard let loudest = levels.max() else { return nil }
    let mutes = muteElements.compactMap {
      CoreAudioDevice.get(device, Self.address(kAudioDevicePropertyMute, $0), initial: UInt32(0))
    }
    let muted = !mutes.isEmpty && mutes.allSatisfy { $0 != 0 }
    return SystemVolume(volume: loudest, muted: muted)
  }
}
