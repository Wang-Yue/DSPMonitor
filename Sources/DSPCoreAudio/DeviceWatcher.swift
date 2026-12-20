// HAL property listeners: the processed device's format, liveness and
// volume, and the system device list.

import CoreAudio
import Dispatch
import Synchronization
import DSPBackend
import DSPConfig

/// Watches one output device's format (nominal sample rate and output
/// channel layout), "is alive" state and volume control.
///
/// The values are read from the HAL once and kept until a listener reports
/// a change (on a private serial queue, never the IO thread), which also
/// signals `onEvent`. Polling them is then free. The first read happens
/// after the listeners are installed, so no change is missed; if any
/// listener could not be installed, every read goes to the HAL.
@safe
public final class DeviceWatcher: Sendable {
  private static let queue = DispatchQueue(label: "dsp.device-watcher")

  private struct Snapshot {
    var isAlive: Bool
    var format: StreamFormat?
    var volume: SystemVolume?
  }

  private struct State {
    var listeners: [PropertyListener] = []
    /// Dropped by every listener event; nil until first read.
    var snapshot: Snapshot?
    /// Counts listener events, so a read they overlap is not kept.
    var changes = 0
    /// Some property could not be watched: never keep a snapshot.
    var unwatched = false
  }

  private let device: AudioDeviceID
  private let volumeControl: CoreAudioVolume?
  private let state = Locked()

  /// Shared with the listener blocks.
  private final class Locked: Sendable {
    private let mutex = Mutex(State())
    func withLock<R>(_ body: (inout State) -> R) -> R { mutex.withLock { body(&$0) } }
  }

  init(device: AudioDeviceID, onEvent: @escaping @Sendable () -> Void) {
    self.device = device
    volumeControl = CoreAudioVolume(device: device)
    var addresses = [
      CoreAudioDevice.address(kAudioDevicePropertyNominalSampleRate),
      CoreAudioDevice.address(kAudioDevicePropertyDeviceIsAlive),
      CoreAudioDevice.address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput),
    ]
    addresses += volumeControl?.addresses ?? []
    let state = state
    let changed: @Sendable () -> Void = {
      state.withLock {
        $0.snapshot = nil
        $0.changes &+= 1
      }
      onEvent()
    }
    var listeners: [PropertyListener] = []
    var unwatched = false
    for address in addresses where CoreAudioDevice.hasProperty(device, address) {
      if let listener = PropertyListener(object: device, address: address, queue: Self.queue, changed) {
        listeners.append(listener)
      } else {
        unwatched = true
      }
    }
    state.withLock {
      $0.listeners = listeners
      $0.unwatched = unwatched
    }
  }

  deinit { dispose() }

  /// The device's format now, or `nil` while it reports an unusable one
  /// (mid-reconfiguration) or is gone.
  var currentFormat: StreamFormat? {
    let now = current
    return now.isAlive ? now.format : nil
  }

  var isAlive: Bool { current.isAlive }

  /// The device's volume control now, if it has one.
  var volume: SystemVolume? { current.volume }

  /// Remove the listeners. Idempotent.
  func dispose() {
    state.withLock {
      $0.listeners.removeAll()
      $0.unwatched = true
    }
  }

  /// The kept snapshot, or a fresh one read from the HAL (kept unless an
  /// event landed during the read).
  private var current: Snapshot {
    if let kept = state.withLock({ $0.unwatched ? nil : $0.snapshot }) { return kept }
    let before = state.withLock { $0.changes }
    let fresh = read()
    state.withLock {
      if !$0.unwatched, $0.changes == before { $0.snapshot = fresh }
    }
    return fresh
  }

  private func read() -> Snapshot {
    let alive = CoreAudioDevice.isAlive(device)
    return Snapshot(
      isAlive: alive,
      format: alive ? deviceFormat(of: device) : nil,
      volume: volumeControl?.reading)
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
