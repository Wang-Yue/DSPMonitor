// CoreAudio HAL property helpers.
//
// Every HAL call goes through a handful of generic accessors, so the
// pointer-taking C API (and its `unsafe` acknowledgement) is confined to
// this file. Values are restricted to `BitwiseCopyable` types — plain C
// structs and integers — which are safe to fill through a raw pointer;
// strings get a dedicated accessor that takes ownership of the returned
// `CFString`.

import CoreAudio
import Foundation

/// Direction of a HAL device query.
enum CoreAudioScope {
  case input, output

  var propertyScope: AudioObjectPropertyScope {
    switch self {
    case .input: kAudioObjectPropertyScopeInput
    case .output: kAudioObjectPropertyScopeOutput
    }
  }

  var defaultDeviceSelector: AudioObjectPropertySelector {
    switch self {
    case .input: kAudioHardwarePropertyDefaultInputDevice
    case .output: kAudioHardwarePropertyDefaultOutputDevice
    }
  }
}

enum CoreAudioDevice {
  static let system = AudioObjectID(kAudioObjectSystemObject)

  // MARK: Generic property access

  static func address(
    _ selector: AudioObjectPropertySelector,
    _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
  ) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
      mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
  }

  static func hasProperty(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> Bool {
    var addr = addr
    return unsafe AudioObjectHasProperty(object, &addr)
  }

  static func isSettable(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> Bool {
    guard hasProperty(object, addr) else { return false }
    var addr = addr
    var settable = DarwinBoolean(false)
    return unsafe AudioObjectIsPropertySettable(object, &addr, &settable) == noErr
      && settable.boolValue
  }

  /// Read a fixed-size property value.
  static func get<T: BitwiseCopyable>(
    _ object: AudioObjectID, _ addr: AudioObjectPropertyAddress, initial: T
  ) -> T? {
    var addr = addr
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    let status = unsafe AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value)
    return status == noErr && size == UInt32(MemoryLayout<T>.size) ? value : nil
  }

  /// Read a fixed-size property value that is selected by a qualifier.
  static func get<T: BitwiseCopyable, Q: BitwiseCopyable>(
    _ object: AudioObjectID, _ addr: AudioObjectPropertyAddress, qualifier: Q, initial: T
  ) -> T? {
    var addr = addr
    var qualifier = qualifier
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    let status = unsafe AudioObjectGetPropertyData(
      object, &addr, UInt32(MemoryLayout<Q>.size), &qualifier, &size, &value)
    return status == noErr ? value : nil
  }

  /// Read a variable-length array property.
  static func getArray<T: BitwiseCopyable>(
    _ object: AudioObjectID, _ addr: AudioObjectPropertyAddress, filler: T
  ) -> [T] {
    var addr = addr
    var size: UInt32 = 0
    guard unsafe AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr,
      size > 0
    else { return [] }
    var values = [T](repeating: filler, count: Int(size) / MemoryLayout<T>.stride)
    guard unsafe AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &values) == noErr
    else { return [] }
    // The property may have shrunk between the two calls.
    values.removeLast(values.count - Int(size) / MemoryLayout<T>.stride)
    return values
  }

  @discardableResult
  static func set<T: BitwiseCopyable>(
    _ object: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ value: T
  ) -> Bool {
    var addr = addr
    var value = value
    return unsafe AudioObjectSetPropertyData(
      object, &addr, 0, nil, UInt32(MemoryLayout<T>.size), &value) == noErr
  }

  /// Read a `CFString` property. The HAL returns the string retained, and
  /// storing it into a Swift `CFString?` hands that reference to ARC.
  static func getString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector)
    -> String?
  {
    var addr = address(selector)
    var value: CFString? = nil
    var size = UInt32(MemoryLayout<CFString?>.size)
    let status = withUnsafeMutablePointer(to: &value) { pointer in
      unsafe AudioObjectGetPropertyData(object, &addr, 0, nil, &size, pointer)
    }
    guard status == noErr, let value else { return nil }
    return value as String
  }

  // MARK: Enumeration

  static func allIDs() -> [AudioDeviceID] {
    getArray(system, address(kAudioHardwarePropertyDevices), filler: AudioDeviceID(0))
  }

  static func name(of device: AudioDeviceID) -> String? {
    getString(device, kAudioObjectPropertyName)
  }

  static func uid(of device: AudioDeviceID) -> String? {
    getString(device, kAudioDevicePropertyDeviceUID)
  }

  static func streams(of device: AudioDeviceID, scope: CoreAudioScope) -> [AudioStreamID] {
    getArray(
      device, address(kAudioDevicePropertyStreams, scope.propertyScope),
      filler: AudioStreamID(0))
  }

  /// Devices with at least one stream in `scope`, with their names,
  /// leaving out our own tap aggregates.
  static func devices(scope: CoreAudioScope) -> [(id: AudioDeviceID, name: String)] {
    allIDs()
      .filter { !streams(of: $0, scope: scope).isEmpty }
      .filter { !(uid(of: $0)?.hasPrefix(CoreAudioTap.aggregateUIDPrefix) ?? false) }
      .map { ($0, name(of: $0) ?? "") }
  }

  /// The named device, or the system default when `name` is `nil` or empty.
  static func deviceID(forName name: String?, scope: CoreAudioScope) -> AudioDeviceID? {
    if let name, !name.isEmpty {
      return devices(scope: scope).first(where: { $0.name == name })?.id
    }
    return get(system, address(scope.defaultDeviceSelector), initial: AudioDeviceID(0))
      .flatMap { $0 == kAudioObjectUnknown ? nil : $0 }
  }

  /// Total channel count of a device's streams in `scope`, from each
  /// stream's virtual format.
  static func channelCount(of device: AudioDeviceID, scope: CoreAudioScope) -> Int {
    streams(of: device, scope: scope).reduce(0) { total, stream in
      let format = get(
        stream, address(kAudioStreamPropertyVirtualFormat),
        initial: AudioStreamBasicDescription())
      return total + Int(format?.mChannelsPerFrame ?? 0)
    }
  }

  static func isAlive(_ device: AudioDeviceID) -> Bool {
    (get(device, address(kAudioDevicePropertyDeviceIsAlive), initial: UInt32(1)) ?? 1) != 0
  }

  // MARK: Rate and buffer size

  static func nominalSampleRate(_ device: AudioDeviceID) -> Double? {
    get(device, address(kAudioDevicePropertyNominalSampleRate), initial: Float64(0))
  }

  @discardableResult
  static func setBufferFrameSize(_ device: AudioDeviceID, _ frames: Int, scope: CoreAudioScope)
    -> Bool
  {
    set(device, address(kAudioDevicePropertyBufferFrameSize, scope.propertyScope), UInt32(frames))
  }

  /// The IO buffer size this process runs `device` at.
  static func bufferFrameSize(_ device: AudioDeviceID, scope: CoreAudioScope) -> Int? {
    get(device, address(kAudioDevicePropertyBufferFrameSize, scope.propertyScope), initial: UInt32(0))
      .flatMap { $0 > 0 ? Int($0) : nil }
  }

  /// Poll `condition` every 5 ms until it holds or `seconds` elapse.
  /// Control-thread only.
  static func waitFor(seconds: Double, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while true {
      if condition() { return true }
      if Date() >= deadline { return false }
      Thread.sleep(forTimeInterval: 0.005)
    }
  }
}
