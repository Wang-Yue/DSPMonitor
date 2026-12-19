// One APO object as the audio engine drives it: initialized once, then
// locked for a format, processed, and unlocked again (possibly many times).
//
// Instances live in a fixed pool and the C side names them by slot. The
// real-time `APOProcess` call therefore finds its instance by indexing an
// immutable array, with no lock and no object pointer to convert.

import CDSPMonitorAPO
import DSPConfig
import DSPShared
import DSPWindowsAPO
import Synchronization

final class APOInstance: Sendable {
  static let pool: [APOInstance] = (0..<Int(DSPAPO_MAX_INSTANCES)).map(APOInstance.init)

  /// The most frames the engine may pass per call that the APO accepts.
  static let maxFramesPerCall = 1 << 16

  let slot: Int
  private let claimed = Atomic<Bool>(false)

  private struct Control: Sendable {
    var initialized = false
    /// The device it runs on, if `Initialize` said.
    var endpoint: Endpoint?
    /// Set while locked.
    var processor: APOProcessor?
    /// The device's volume, from the engine's notifications (nil until
    /// the first one, or the initial reading, arrived).
    var systemVolume: SystemVolume?
  }

  private let control = Mutex(Control())
  /// The locked processor, for the audio thread. Set and cleared only by
  /// `lock` and `unlock`, which the engine never calls while processing.
  private let active = Mutex<APOProcessor?>(nil)

  private init(slot: Int) { self.slot = slot }

  // MARK: Pool

  /// Take a free slot for a new object, or nil if all are in use.
  static func claim() -> APOInstance? {
    for instance in pool
    where instance.claimed.compareExchange(
      expected: false, desired: true, ordering: .acquiringAndReleasing
    ).exchanged {
      instance.control.withLock { $0 = Control() }
      instance.active.withLock { $0 = nil }
      return instance
    }
    APOLog.write("All \(pool.count) APO instance slots are in use")
    return nil
  }

  static func at(_ slot: Int32) -> APOInstance? {
    pool.indices.contains(Int(slot)) ? pool[Int(slot)] : nil
  }

  /// The object was released for the last time.
  func relinquish() {
    let processor = control.withLock { control in
      defer { control = Control() }
      return control.processor
    }
    if let processor {
      log(processor.unlinkMain())
      report(processor)
    }
    active.withLock { $0 = nil }
    claimed.store(false, ordering: .releasing)
  }

  /// Instances currently locked, for the configuration watcher.
  static var locked: [APOInstance] {
    pool.filter { $0.claimed.load(ordering: .acquiring) && $0.isLocked }
  }

  private var isLocked: Bool { control.withLock { $0.processor != nil } }

  /// The locked processor, for status reports.
  var processor: APOProcessor? { control.withLock { $0.processor } }

  /// The device it runs on (nil if unknown).
  var endpoint: Endpoint? { control.withLock { $0.endpoint } }

  /// The device's volume changed (or was read when the object was made:
  /// `initial`, which a notification that came first wins over).
  func noteSystemVolume(_ volume: SystemVolume, initial: Bool) {
    control.withLock { control in
      if initial, control.systemVolume != nil { return }
      if control.systemVolume == nil {
        APOLog.write("[\(slot)] The device's volume is \(volume)")
      }
      control.systemVolume = volume
    }
  }

  /// Let the locked processor's main fader follow the device's volume, if
  /// its configuration asks (configuration watcher's thread).
  func syncSystemVolume() {
    control.withLock { control in
      log(control.processor?.syncSystemVolume(control.systemVolume))
    }
  }

  private func log(_ change: MainFaderLink.Change?) {
    guard let change else { return }
    if change.isRoutine { APOLog.debug("[\(slot)] \(change)") } else { APOLog.write("[\(slot)] \(change)") }
  }

  // MARK: Control calls

  func initialize(endpoint: Endpoint?) -> HRESULT {
    let result: HRESULT = control.withLock { control in
      if control.initialized { return DSPAPO_ERR_ALREADY_INITIALIZED }
      control.initialized = true
      control.endpoint = endpoint
      return DSPAPO_S_OK
    }
    if result == DSPAPO_S_OK {
      if let endpoint {
        APOLog.write("[\(slot)] Initialized on \(endpoint.name.isEmpty ? "an unnamed device" : endpoint.name) \(endpoint.id)")
      } else {
        APOLog.write("[\(slot)] Initialized on an unknown device; using \(ConfigFile.path)")
      }
    }
    return result
  }

  /// `IsInputFormatSupported` / `IsOutputFormatSupported`: the requested
  /// format must be one the APO processes, and match the other side's.
  func supports(_ requested: APOFormat?, opposite: APOFormat?, hasOpposite: Bool) -> Bool {
    guard let requested, requested.streamFormat != nil else {
      APOLog.write("[\(slot)] Declined \(requested.map(String.init(describing:)) ?? "unreadable format")")
      return false
    }
    if hasOpposite, opposite != requested {
      APOLog.write("[\(slot)] Declined \(requested): the other side is \(opposite.map(String.init(describing:)) ?? "unreadable")")
      return false
    }
    return true
  }

  /// The locked channel count, 2 before locking, or nil if not initialized.
  func channelCount() -> UInt32? {
    control.withLock { control in
      guard control.initialized else { return nil }
      return UInt32(control.processor?.format.channels ?? 2)
    }
  }

  /// `LockForProcess`: build the processor for the engine's format, with
  /// the configuration file applied if it can run at that format.
  func lock(input: APOFormat?, output: APOFormat?, maxFrames: Int) -> HRESULT {
    let result: HRESULT = control.withLock { control in
      guard control.initialized else { return DSPAPO_ERR_NOT_INITIALIZED }
      guard control.processor == nil else { return DSPAPO_ERR_APO_LOCKED }
      guard let input, input == output, let format = input.streamFormat else {
        APOLog.write("[\(slot)] Cannot lock for \(input.map(String.init(describing:)) ?? "?") to \(output.map(String.init(describing:)) ?? "?")")
        return DSPAPO_ERR_INVALID_CONNECTION_FORMAT
      }
      guard (1...Self.maxFramesPerCall).contains(maxFrames) else {
        APOLog.write("[\(slot)] Cannot lock for \(maxFrames) frames per call")
        return DSPAPO_ERR_INVALID_OUTPUT_MAXFRAMECOUNT
      }
      let processor: APOProcessor
      do {
        processor = try APOProcessor(
          format: format, maxFrames: maxFrames, shared: SharedBlock.state(for: control.endpoint))
      } catch {
        APOLog.write("[\(slot)] Cannot process \(format): \(error)")
        return DSPAPO_ERR_INVALID_CONNECTION_FORMAT
      }
      APOLog.write("[\(slot)] Locked for \(format), up to \(maxFrames) frames per call")
      apply(ConfigFile.read(for: control.endpoint), to: processor, endpoint: control.endpoint)
      log(processor.syncSystemVolume(control.systemVolume))
      control.processor = processor
      active.withLock { $0 = processor }
      return DSPAPO_S_OK
    }
    if result == DSPAPO_S_OK { ConfigWatcher.shared.start() }
    return result
  }

  /// `UnlockForProcess`.
  func unlock() -> HRESULT {
    let processor: APOProcessor? = control.withLock { control in
      defer { control.processor = nil }
      return control.processor
    }
    guard let processor else { return DSPAPO_ERR_ALREADY_UNLOCKED }
    active.withLock { $0 = nil }
    log(processor.unlinkMain())
    report(processor)
    APOLog.write("[\(slot)] Unlocked")
    return DSPAPO_S_OK
  }

  /// The device's configuration file changed, or it reads another one.
  func reload(_ loaded: ConfigFile.Loaded) {
    control.withLock { control in
      guard let processor = control.processor else { return }
      report(processor)
      apply(loaded, to: processor, endpoint: control.endpoint)
      log(processor.syncSystemVolume(control.systemVolume))
    }
  }

  private func apply(_ loaded: ConfigFile.Loaded, to processor: APOProcessor, endpoint: Endpoint?) {
    let shared = SharedBlock.state(for: endpoint)
    switch loaded.text {
    case .failure(let error):
      APOLog.write("[\(slot)] \(error); keeping the running configuration")
      shared?.reportConfig(applied: false, message: "\(error)")
    case .success(let json):
      do {
        if try processor.apply(configJson: json) == .applied {
          APOLog.write("[\(slot)] Applied \(loaded.path)")
        }
        shared?.reportConfig(applied: true, message: "Applied \(loaded.path)")
      } catch {
        APOLog.write("[\(slot)] \(loaded.path) not applied: \(error)")
        shared?.reportConfig(applied: false, message: "\(error)")
      }
    }
  }

  /// Log what went wrong on the audio thread since the last report.
  private func report(_ processor: APOProcessor) {
    if let fault = processor.takeFault() {
      APOLog.write("[\(slot)] Processing failed (audio passed through): \(fault)")
    }
    let skipped = processor.takeSkippedCycles()
    if skipped > 0 { APOLog.write("[\(slot)] \(skipped) calls passed through unprocessed") }
  }

  // MARK: Audio thread

  /// Process `frames` interleaved frames at `buffer` in place, after
  /// copying them from `source` if the engine gave separate buffers.
  /// Returns whether the buffer holds processed audio.
  func process(
    _ buffer: UnsafeMutablePointer<Float>, from source: UnsafePointer<Float>?, frames: Int,
    silent: Bool
  ) -> Bool {
    let processed: Bool? = active.withLockIfAvailable { processor in
      guard let processor else { return false }
      let count = frames * processor.format.channels
      if let source = unsafe source, !silent {
        unsafe buffer.update(from: source, count: count)
      }
      guard frames <= processor.maxFrames else { return false }
      var samples = unsafe UnsafeMutableBufferPointer(start: buffer, count: count).mutableSpan
      return processor.process(&samples, frames: frames, silent: silent)
    }
    return processed ?? false
  }
}
