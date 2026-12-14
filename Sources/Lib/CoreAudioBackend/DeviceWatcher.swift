// HAL property listeners: the two device events that end a run (the
// nominal sample rate changing, and the device disappearing), and the
// system device list changing.

import CoreAudio
import Dispatch
import DSPBackend
import Synchronization

/// Watches one device's nominal sample rate and "is alive" state.
///
/// The listener blocks run on a private serial queue (never the IO thread),
/// store into atomics, and invoke `onEvent` when a rate change or disconnect
/// occurs.
@safe
public final class DeviceWatcher: AudioDeviceWatcher {
  /// What the listeners have observed. Shared with the listener blocks.
  private final class Observed: Sendable {
    /// Latest observed rate as a bit pattern; `0` = no change seen.
    let rateBits = Atomic<UInt64>(0)
    let alive = Atomic<Bool>(true)
  }

  private static let queue = DispatchQueue(label: "dsp.device-watcher")

  private let device: AudioDeviceID
  private let expectedRate: Double
  private let observed = Observed()
  private var listeners: [PropertyListener] = []

  init(
    device: AudioDeviceID,
    expectedRate: Double,
    onEvent: (@Sendable () -> Void)? = nil
  ) {
    self.device = device
    self.expectedRate = expectedRate
    let observed = self.observed

    let rateAddress = CoreAudioDevice.address(kAudioDevicePropertyNominalSampleRate)
    if CoreAudioDevice.hasProperty(device, rateAddress) {
      add(rateAddress) {
        if let rate = CoreAudioDevice.nominalSampleRate(device), rate > 0 {
          observed.rateBits.store(rate.bitPattern, ordering: .releasing)
          if abs(rate - expectedRate) >= 0.5 {
            onEvent?()
          }
        }
      }
    }
    add(CoreAudioDevice.address(kAudioDevicePropertyDeviceIsAlive)) {
      let alive = CoreAudioDevice.isAlive(device)
      observed.alive.store(alive, ordering: .releasing)
      if !alive {
        onEvent?()
      }
    }
  }

  deinit { dispose() }

  /// The device's new rate, if it moved away from the rate we configured.
  public var rateChange: Double? {
    let bits = observed.rateBits.load(ordering: .acquiring)
    guard bits != 0 else { return nil }
    let rate = Double(bitPattern: bits)
    return abs(rate - expectedRate) < 0.5 ? nil : rate
  }

  public var isAlive: Bool { observed.alive.load(ordering: .acquiring) }

  /// Remove the listeners. Idempotent.
  public func dispose() { listeners.removeAll() }

  private func add(_ address: AudioObjectPropertyAddress, _ handler: @escaping @Sendable () -> Void) {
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
