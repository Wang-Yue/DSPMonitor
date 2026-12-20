// System-audio loopback: a process tap on an output device, wrapped in a
// private aggregate device whose input streams are
// [target device inputs..., tap channels...].

import CoreAudio
import DSPBackend
import Foundation

final class CoreAudioTap {
  let tapID: AudioObjectID
  let aggregateDeviceID: AudioDeviceID
  let targetDeviceID: AudioDeviceID
  /// Aggregate input channel at which the tap's channels start.
  let channelOffset: Int

  /// UID prefix of the tap's aggregate device. Private aggregates are still
  /// listed to the process that made them, so enumeration skips these.
  static let aggregateUIDPrefix = "dsp-monitor.tap.aggregate."

  /// Tap the output device `deviceName` (or the default output), excluding
  /// this process's own audio.
  init(deviceName: String?, channels: Int) throws(BackendError) {
    guard let target = CoreAudioDevice.deviceID(forName: deviceName, scope: .output),
      let targetUID = CoreAudioDevice.uid(of: target)
    else {
      throw .deviceNotFound("Could not resolve the CoreAudio Tap output device")
    }

    let description = CATapDescription(
      __excludingProcesses: Self.ownProcessObjects(), andDeviceUID: targetUID, withStream: 0)
    let tapUUID = UUID()
    description.uuid = tapUUID
    description.muteBehavior = .muted
    description.isPrivate = true

    var tapID = AudioObjectID(kAudioObjectUnknown)
    var status = unsafe AudioHardwareCreateProcessTap(description, &tapID)
    guard status == noErr, tapID != kAudioObjectUnknown else {
      throw .initializationFailed("Failed to create CoreAudio Tap: \(status)")
    }

    let subDeviceChannels = CoreAudioDevice.channelCount(of: target, scope: .input)
    let aggregate: [String: Any] = [
      kAudioAggregateDeviceNameKey: "DSP Monitor CoreAudio Tap",
      kAudioAggregateDeviceUIDKey: Self.aggregateUIDPrefix + tapUUID.uuidString,
      kAudioAggregateDeviceMainSubDeviceKey: targetUID,
      kAudioAggregateDeviceIsPrivateKey: 1,
      kAudioAggregateDeviceIsStackedKey: 0,
      kAudioAggregateDeviceTapAutoStartKey: true,
      kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: targetUID]],
      kAudioAggregateDeviceTapListKey: [
        [kAudioSubTapUIDKey: tapUUID.uuidString, kAudioSubTapDriftCompensationKey: true]
      ],
    ]
    var aggregateID = AudioDeviceID(kAudioObjectUnknown)
    status = unsafe AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID)
    guard status == noErr, aggregateID != kAudioObjectUnknown else {
      AudioHardwareDestroyProcessTap(tapID)
      throw .initializationFailed("Failed to create CoreAudio Tap aggregate device: \(status)")
    }

    // The tap's streams show up on the aggregate asynchronously.
    _ = CoreAudioDevice.waitFor(seconds: 0.5) {
      CoreAudioDevice.channelCount(of: aggregateID, scope: .input) > subDeviceChannels
    }
    let tapChannels =
      CoreAudioDevice.channelCount(of: aggregateID, scope: .input) - subDeviceChannels
    guard channels > 0, channels <= tapChannels else {
      AudioHardwareDestroyAggregateDevice(aggregateID)
      AudioHardwareDestroyProcessTap(tapID)
      throw .initializationFailed(
        "CoreAudio Tap provides \(max(tapChannels, 0)) channel(s), but capture requests \(channels)"
      )
    }

    self.tapID = tapID
    self.aggregateDeviceID = aggregateID
    self.targetDeviceID = target
    self.channelOffset = subDeviceChannels
  }

  deinit {
    AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
    AudioHardwareDestroyProcessTap(tapID)
  }

  /// HAL process object(s) for this process, so the tap excludes our own
  /// playback.
  private static func ownProcessObjects() -> [NSNumber] {
    let pid = getpid()
    if let object = CoreAudioDevice.get(
      CoreAudioDevice.system,
      CoreAudioDevice.address(kAudioHardwarePropertyTranslatePIDToProcessObject),
      qualifier: pid, initial: AudioObjectID(kAudioObjectUnknown)),
      object != kAudioObjectUnknown
    {
      return [NSNumber(value: object)]
    }
    let objects = CoreAudioDevice.getArray(
      CoreAudioDevice.system, CoreAudioDevice.address(kAudioHardwarePropertyProcessObjectList),
      filler: AudioObjectID(kAudioObjectUnknown))
    let own = objects.first {
      CoreAudioDevice.get($0, CoreAudioDevice.address(kAudioProcessPropertyPID), initial: pid_t(0))
        == pid
    }
    return own.map { [NSNumber(value: $0)] } ?? []
  }
}
