import AudioToolbox
import CoreAudio
import CoreFoundation
import Foundation

struct CoreAudioTap {
  let tapID: AudioObjectID
  let aggregateDeviceID: AudioDeviceID
  let targetDeviceID: AudioDeviceID
  let channelOffset: UInt32
  let aggregateChannels: UInt32

  static func create(deviceName: String?, channels: Int) throws -> CoreAudioTap {
    guard #available(macOS 14.2, *) else {
      throw BackendError.initializationFailed(
        "CoreAudio Tap capture requires macOS 14.2 or later")
    }

    guard
      let targetDeviceID = CoreAudioDevice.deviceID(
        forName: deviceName.flatMap { $0.isEmpty ? nil : $0 }, scope: .output),
      let targetUID = deviceUID(targetDeviceID)
    else {
      throw BackendError.deviceNotFound("Could not resolve the CoreAudio Tap output device")
    }

    let tapDescription = CATapDescription(
      __excludingProcesses: processObjectIDs(for: getpid()),
      andDeviceUID: targetUID,
      withStream: 0)
    let tapUUID = UUID()
    tapDescription.uuid = tapUUID
    tapDescription.muteBehavior = .muted
    tapDescription.isPrivate = true

    var tapID = AudioObjectID(kAudioObjectUnknown)
    var aggregateDeviceID = AudioDeviceID(kAudioObjectUnknown)
    var keepResources = false
    defer {
      if !keepResources {
        if aggregateDeviceID != kAudioObjectUnknown {
          AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
        }
        if tapID != kAudioObjectUnknown {
          AudioHardwareDestroyProcessTap(tapID)
        }
      }
    }

    var status = AudioHardwareCreateProcessTap(tapDescription, &tapID)
    guard status == noErr, tapID != kAudioObjectUnknown else {
      throw BackendError.initializationFailed(
        "Failed to create CoreAudio Tap: \(status)")
    }

    guard let subDeviceChannels = inputChannelCount(targetDeviceID),
      let aggregateDescription = aggregateDescription(
        targetUID: targetUID, tapUID: tapUUID.uuidString)
    else {
      throw BackendError.initializationFailed(
        "Failed to inspect or describe the CoreAudio Tap aggregate device")
    }

    status = AudioHardwareCreateAggregateDevice(aggregateDescription, &aggregateDeviceID)
    guard status == noErr, aggregateDeviceID != kAudioObjectUnknown else {
      throw BackendError.initializationFailed(
        "Failed to create CoreAudio Tap aggregate device: \(status)")
    }

    var aggregateChannels: UInt32 = 0
    for _ in 0..<100 {
      aggregateChannels = inputChannelCount(aggregateDeviceID) ?? 0
      if aggregateChannels > subDeviceChannels { break }
      Thread.sleep(forTimeInterval: 0.005)
    }

    guard aggregateChannels > subDeviceChannels || subDeviceChannels == 0 else {
      throw BackendError.initializationFailed(
        "CoreAudio Tap channels did not appear on the aggregate device")
    }

    let channelOffset = subDeviceChannels
    let tapChannels =
      aggregateChannels > channelOffset
      ? aggregateChannels - channelOffset : 0
    guard channels > 0, UInt32(channels) <= tapChannels else {
      throw BackendError.initializationFailed(
        "CoreAudio Tap provides \(tapChannels) channel(s), but capture requests \(channels)")
    }

    if let targetRate = CoreAudioDevice.nominalSampleRate(targetDeviceID) {
      var aggregateRate: Double?
      for _ in 0..<100 {
        aggregateRate = CoreAudioDevice.nominalSampleRate(aggregateDeviceID)
        if let aggregateRate, abs(aggregateRate - targetRate) < 1 { break }
        Thread.sleep(forTimeInterval: 0.005)
      }
    }

    keepResources = true
    return CoreAudioTap(
      tapID: tapID,
      aggregateDeviceID: aggregateDeviceID,
      targetDeviceID: targetDeviceID,
      channelOffset: channelOffset,
      aggregateChannels: aggregateChannels)
  }

  func applyChannelMap(to audioUnit: AudioUnit, channels: Int) throws {
    guard channelOffset > 0 else { return }
    let channelMap = (0..<channels).map { Int32(channelOffset) + Int32($0) }
    let status = channelMap.withUnsafeBufferPointer {
      AudioUnitSetProperty(
        audioUnit,
        kAudioOutputUnitProperty_ChannelMap,
        kAudioUnitScope_Output,
        1,
        $0.baseAddress,
        UInt32($0.count * MemoryLayout<Int32>.size))
    }
    guard status == noErr else {
      throw BackendError.initializationFailed(
        "Failed to set CoreAudio Tap channel map: \(status)")
    }
  }

  func destroy() {
    AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
    AudioHardwareDestroyProcessTap(tapID)
  }

  private static func aggregateDescription(targetUID: String, tapUID: String)
    -> CFDictionary?
  {
    let description: [String: Any] = [
      kAudioAggregateDeviceNameKey: "DSP Monitor CoreAudio Tap",
      kAudioAggregateDeviceUIDKey: "dsp-monitor.tap.aggregate.\(tapUID)",
      kAudioAggregateDeviceMainSubDeviceKey: targetUID,
      kAudioAggregateDeviceIsPrivateKey: 1,
      kAudioAggregateDeviceIsStackedKey: 0,
      kAudioAggregateDeviceTapAutoStartKey: true,
      kAudioAggregateDeviceSubDeviceListKey: [
        [kAudioSubDeviceUIDKey: targetUID]
      ],
      kAudioAggregateDeviceTapListKey: [
        [
          kAudioSubTapUIDKey: tapUID,
          kAudioSubTapDriftCompensationKey: true,
        ]
      ],
    ]
    return description as CFDictionary
  }

  private static func deviceUID(_ deviceID: AudioDeviceID) -> String? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyDeviceUID,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard
      AudioObjectGetPropertyData(
        deviceID, &address, 0, nil, &size, &value) == noErr
    else { return nil }
    return value?.takeRetainedValue() as String?
  }

  private static func inputChannelCount(_ deviceID: AudioDeviceID) -> UInt32? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyStreamConfiguration,
      mScope: kAudioDevicePropertyScopeInput,
      mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    let headerSize = MemoryLayout<AudioBufferList>.size - MemoryLayout<AudioBuffer>.size
    guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr else {
      return nil
    }
    guard size >= UInt32(headerSize) else { return 0 }

    let storage = UnsafeMutableRawPointer.allocate(
      byteCount: max(Int(size), MemoryLayout<AudioBufferList>.size),
      alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { storage.deallocate() }
    guard
      AudioObjectGetPropertyData(
        deviceID, &address, 0, nil, &size, storage) == noErr
    else { return nil }

    let list = UnsafeMutableAudioBufferListPointer(
      storage.bindMemory(to: AudioBufferList.self, capacity: 1))
    let maxBuffers = (Int(size) - headerSize) / MemoryLayout<AudioBuffer>.stride
    return (0..<min(list.count, maxBuffers)).reduce(UInt32(0)) {
      $0 + list[$1].mNumberChannels
    }
  }

  private static func processObjectIDs(for pid: pid_t) -> [NSNumber] {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var processID = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let status = withUnsafePointer(to: pid) {
      AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject),
        &address,
        UInt32(MemoryLayout<pid_t>.size),
        $0,
        &size,
        &processID)
    }
    if status == noErr, processID != kAudioObjectUnknown {
      return [NSNumber(value: processID)]
    }

    address.mSelector = kAudioHardwarePropertyProcessObjectList
    size = 0
    guard
      AudioObjectGetPropertyDataSize(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
      size >= UInt32(MemoryLayout<AudioObjectID>.size)
    else { return [] }

    let count = Int(size) / MemoryLayout<AudioObjectID>.size
    var processIDs = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
    guard
      AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &processIDs) == noErr
    else { return [] }

    for processObjectID in processIDs {
      var pidAddress = AudioObjectPropertyAddress(
        mSelector: kAudioProcessPropertyPID,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
      var processPID: pid_t = 0
      var pidSize = UInt32(MemoryLayout<pid_t>.size)
      if AudioObjectGetPropertyData(
        processObjectID, &pidAddress, 0, nil, &pidSize, &processPID) == noErr,
        processPID == pid
      {
        return [NSNumber(value: processObjectID)]
      }
    }
    return []
  }
}
