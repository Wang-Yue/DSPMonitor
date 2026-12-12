// HAL property listeners for the two device events that end a run: the
// nominal sample rate changing, and the device disappearing.

import CoreAudio
import Dispatch
import Synchronization

/// Watches one device's nominal sample rate and "is alive" state.
///
/// The listener blocks run on a private serial queue (never the IO thread)
/// and only store into atomics, which the engine polls.
@safe
public final class DeviceWatcher {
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
  private var listeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = unsafe []

  init(device: AudioDeviceID, expectedRate: Double) {
    self.device = device
    self.expectedRate = expectedRate
    let observed = self.observed

    let rateAddress = CoreAudioDevice.address(kAudioDevicePropertyNominalSampleRate)
    if CoreAudioDevice.hasProperty(device, rateAddress) {
      unsafe add(rateAddress) { _, _ in
        if let rate = CoreAudioDevice.nominalSampleRate(device), rate > 0 {
          observed.rateBits.store(rate.bitPattern, ordering: .releasing)
        }
      }
    }
    unsafe add(CoreAudioDevice.address(kAudioDevicePropertyDeviceIsAlive)) { _, _ in
      observed.alive.store(CoreAudioDevice.isAlive(device), ordering: .releasing)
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
  public func dispose() {
    for unsafe (addr, block) in unsafe listeners {
      var addr = addr
      _ = unsafe AudioObjectRemovePropertyListenerBlock(device, &addr, Self.queue, block)
    }
    unsafe listeners.removeAll()
  }

  private func add(
    _ addr: AudioObjectPropertyAddress,
    _ block: @escaping AudioObjectPropertyListenerBlock
  ) {
    var address = addr
    if unsafe AudioObjectAddPropertyListenerBlock(device, &address, Self.queue, block) == noErr {
      unsafe listeners.append((addr, block))
    }
  }
}
