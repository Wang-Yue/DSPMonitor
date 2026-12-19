// HAL property listeners: the processed device's format, liveness and
// volume, and the system device list.

import CoreAudio
import Dispatch
import DSPBackend
import DSPConfig

/// Watches one output device's format (nominal sample rate and output
/// channel layout), "is alive" state and volume control.
///
/// The listeners only signal `onEvent` (on a private serial queue, never the
/// IO thread); the current values are read on demand, so a change that
/// happened between reading the format and installing the listeners is
/// still seen.
@safe
public final class DeviceWatcher {
  private static let queue = DispatchQueue(label: "dsp.device-watcher")

  private let device: AudioDeviceID
  private var listeners: [PropertyListener] = []

  init(device: AudioDeviceID, onEvent: @escaping @Sendable () -> Void) {
    self.device = device
    volume = CoreAudioVolume(device: device)
    for selector in [
      kAudioDevicePropertyNominalSampleRate,
      kAudioDevicePropertyDeviceIsAlive,
    ] {
      add(CoreAudioDevice.address(selector), onEvent)
    }
    add(CoreAudioDevice.address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput), onEvent)
    for address in volume?.addresses ?? [] { add(address, onEvent) }
  }

  /// The device's volume control, if it has one.
  let volume: CoreAudioVolume?

  deinit { dispose() }

  /// The device's format now, or `nil` while it reports an unusable one
  /// (mid-reconfiguration) or is gone.
  var currentFormat: StreamFormat? {
    guard isAlive else { return nil }
    return deviceFormat(of: device)
  }

  var isAlive: Bool { CoreAudioDevice.isAlive(device) }

  /// Remove the listeners. Idempotent.
  func dispose() { listeners.removeAll() }

  private func add(_ address: AudioObjectPropertyAddress, _ handler: @escaping @Sendable () -> Void) {
    guard CoreAudioDevice.hasProperty(device, address) else { return }
    if let listener = PropertyListener(object: device, address: address, queue: Self.queue, handler) {
      listeners.append(listener)
    }
  }
}

/// Calls a handler whenever the system's device list changes (a device is
/// plugged in, removed, or an aggregate is created). The handler runs on a
/// private serial queue; hop to your own isolation from there.
@safe
public final class DeviceListWatcher: AudioDeviceListWatcher {
  private static let queue = DispatchQueue(label: "dsp.device-list-watcher")
  private let listener: PropertyListener?

  public init(_ handler: @escaping @Sendable () -> Void) {
    listener = PropertyListener(
      object: CoreAudioDevice.system,
      address: CoreAudioDevice.address(kAudioHardwarePropertyDevices),
      queue: Self.queue, handler)
  }
}

/// One registered HAL property listener, removed when this object dies.
/// Confines the pointer-taking add/remove calls to this type.
@safe
final class PropertyListener: Sendable {
  private let object: AudioObjectID
  private let address: AudioObjectPropertyAddress
  private let queue: DispatchQueue
  /// Kept as an Objective-C block so removal passes the very same block
  /// that was registered (HAL matches listeners by block identity).
  private typealias Block = @convention(block) @Sendable (
    UInt32, UnsafePointer<AudioObjectPropertyAddress>
  ) -> Void
  private let block: Block

  init?(
    object: AudioObjectID, address: AudioObjectPropertyAddress, queue: DispatchQueue,
    _ handler: @escaping @Sendable () -> Void
  ) {
    let block: Block = { _, _ in handler() }
    var addr = address
    guard unsafe AudioObjectAddPropertyListenerBlock(object, &addr, queue, block) == noErr else {
      return nil
    }
    self.object = object
    self.address = address
    self.queue = queue
    unsafe self.block = block
  }

  deinit {
    var addr = address
    _ = unsafe AudioObjectRemovePropertyListenerBlock(object, &addr, queue, block)
  }
}
