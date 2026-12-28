// The engine's end of the shared block (see DSPSharedState.h): faders the
// control app sets, status and telemetry the engine publishes.
//
// Calls are split by thread like the rest of the engine. The audio thread
// only applies faders and publishes chunks: atomic loads and stores into the
// mapped block, no allocation, no locks. Status, the viewer watchdog and
// saving faders run on the control side (see `housekeep`).

import CDSPShared
import DSPAudio
import DSPConfig
import Synchronization

#if canImport(FoundationEssentials)
  // Not Foundation: it would pull ICU into the Windows APO.
  import FoundationEssentials
#else
  import Foundation
#endif
#if os(Windows)
  import WinSDK
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

@safe public final class SharedState: Sendable {
  /// Shared memory whose every field is accessed atomically (see the C
  /// helpers), so any thread may use it; `control` is a Mutex.
  nonisolated(unsafe) let block: UnsafeMutablePointer<dspm_shared>
  private let owned: Bool
  /// Who may publish telemetry: the Windows audio engine runs several APO
  /// instances in one process, and only one should fill the history.
  private let publisher = Atomic<Int>(0)

  /// Control-side bookkeeping.
  private struct Control {
    var lastViewerBeat: UInt32 = 0
    /// Housekeeping ticks since the viewer heartbeat last changed.
    var ticksSinceViewerBeat = Int.max
    var savedFaderGeneration: UInt32 = 0
    var seenFaderGeneration: UInt32 = 0
  }
  private let control = Mutex(Control())

  /// Housekeeping ticks (about 250 ms each) after its last heartbeat that
  /// a viewer counts as gone. Ticks rather than a clock: the Windows APO
  /// must not pull in the concurrency runtime (and with it libdispatch).
  public static let viewerTimeoutTicks = 6

  public struct MapError: Error, CustomStringConvertible {
    public let description: String
  }

  /// Map the system's block as the engine: create it if missing, start it
  /// over if it has another layout. A fresh block takes `restoring`'s
  /// faders.
  /// `name` maps another block than the system's: on Windows a device's
  /// (see DSPM_SHARED_NAME_WINDOWS_DEVICE_PREFIX), elsewhere one for tests.
  public static func create(
    restoring faders: [FaderLevel]? = nil, name: String? = nil
  ) throws(MapError) -> SharedState {
    var fresh: Int32 = 0
    var error = [CChar](repeating: 0, count: 256)
    let mapped = error.withUnsafeMutableBufferPointer { buffer in
      if let name {
        return name.withCString { unsafe dspm_map($0, 1, &fresh, buffer.baseAddress, buffer.count) }
      }
      return unsafe dspm_map(nil, 1, &fresh, buffer.baseAddress, buffer.count)
    }
    guard let block = unsafe mapped else {
      throw MapError(description: String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
    }
    let state = unsafe SharedState(block: block, owned: false)
    if fresh != 0, let faders { state.setFaders(faders) }
    state.claimIdentity()
    return state
  }

  /// The name of `instance`'s block (nil: the default one; see
  /// dspm_block_name). Nil if `instance` is not a usable instance name.
  public static func blockName(instance: String?) -> String? {
    var name = [CChar](repeating: 0, count: 160)
    let ok = name.withUnsafeMutableBufferPointer { buffer in
      guard let instance else { return unsafe dspm_block_name(nil, buffer.baseAddress, buffer.count) }
      return instance.withCString { unsafe dspm_block_name($0, buffer.baseAddress, buffer.count) }
    }
    guard ok != 0 else { return nil }
    return String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
  }

  /// The longest instance name.
  public static let instanceMaxLength = Int(DSPM_INSTANCE_MAX)

  /// Whether `instance` is a usable instance name: 1 to DSPM_INSTANCE_MAX
  /// letters, digits and ".-_{}", not starting with '.'.
  public static func isValidInstance(_ instance: String) -> Bool {
    instance.withCString { unsafe dspm_valid_instance($0) } != 0
  }

  /// The process ID of the engine that last claimed block `name`, if the
  /// block exists (0 if none has). For refusing to run twice per block.
  public static func enginePID(name: String?) -> UInt32? {
    var error = [CChar](repeating: 0, count: 256)
    let mapped = error.withUnsafeMutableBufferPointer { buffer in
      if let name {
        return name.withCString { unsafe dspm_map($0, 0, nil, buffer.baseAddress, buffer.count) }
      }
      return unsafe dspm_map(nil, 0, nil, buffer.baseAddress, buffer.count)
    }
    guard let block = unsafe mapped else { return nil }
    defer { unsafe dspm_unmap(block) }
    return unsafe dspm_load32(&block.pointee.engine_pid)
  }

  /// A private block in this process's memory, for tests.
  public static func inMemory() -> SharedState {
    let block = UnsafeMutablePointer<dspm_shared>.allocate(capacity: 1)
    unsafe UnsafeMutableRawPointer(block).initializeMemory(
      as: UInt8.self, repeating: 0, count: MemoryLayout<dspm_shared>.size)
    let state = unsafe SharedState(block: block, owned: true)
    state.setFaders(Fader.allCases.map { _ in FaderLevel() })
    state.claimIdentity()
    return state
  }

  private init(block: UnsafeMutablePointer<dspm_shared>, owned: Bool) {
    unsafe self.block = block
    self.owned = owned
  }

  deinit {
    if owned {
      unsafe block.deallocate()
    } else {
      unsafe dspm_unmap(block)
    }
  }

  private func claimIdentity() {
    #if os(Windows)
      let pid = UInt32(GetCurrentProcessId())
    #else
      let pid = UInt32(getpid())
    #endif
    unsafe dspm_store32(&block.pointee.engine_pid, pid)
    unsafe dspm_store32(&block.pointee.version, DSPM_SHARED_VERSION)
    unsafe dspm_store32(&block.pointee.size, UInt32(MemoryLayout<dspm_shared>.size))
    unsafe dspm_store32(&block.pointee.magic, DSPM_SHARED_MAGIC)
  }

  // MARK: Faders

  /// One fader as saved and restored.
  public struct FaderLevel: Codable, Equatable, Sendable {
    public var volume: Float
    public var mute: Bool

    public init(volume: Float = 0, mute: Bool = false) {
      self.volume = volume
      self.mute = mute
    }
  }

  /// The faders as the app last set them.
  public func faders() -> [FaderLevel] {
    (0..<Int(DSPM_FADER_COUNT)).map { i in
      unsafe FaderLevel(
        volume: dspm_bits_to_float(dspm_load32(dspm_fader_volume(block, Int32(i)))),
        mute: dspm_load32(dspm_fader_muted(block, Int32(i))) != 0)
    }
  }

  /// Set faders (as the app does; the engine only does so to restore them).
  public func setFaders(_ levels: [FaderLevel]) {
    for (i, level) in levels.prefix(Int(DSPM_FADER_COUNT)).enumerated() {
      let volume = level.volume.isFinite ? level.volume : 0
      unsafe dspm_store32(dspm_fader_volume(block, Int32(i)), dspm_float_to_bits(volume))
      unsafe dspm_store32(dspm_fader_muted(block, Int32(i)), level.mute ? 1 : 0)
    }
  }

  /// Set one fader (the engine does so for the main fader while it follows
  /// the system volume), bumping the generation so it is saved.
  public func setFader(_ fader: Fader, _ level: FaderLevel) {
    let i = Int32(fader.rawValue)
    let volume = level.volume.isFinite ? level.volume : 0
    unsafe dspm_store32(dspm_fader_volume(block, i), dspm_float_to_bits(volume))
    unsafe dspm_store32(dspm_fader_muted(block, i), level.mute ? 1 : 0)
    markFadersChanged()
  }

  /// One fader as the block holds it.
  public func fader(_ fader: Fader) -> FaderLevel {
    let i = Int32(fader.rawValue)
    return unsafe FaderLevel(
      volume: dspm_bits_to_float(dspm_load32(dspm_fader_volume(block, i))),
      mute: dspm_load32(dspm_fader_muted(block, i)) != 0)
  }

  /// Whether the main fader follows the device's system volume (see
  /// `main_linked`).
  public var isMainLinked: Bool {
    get { unsafe dspm_load32(&block.pointee.main_linked) != 0 }
    set { unsafe dspm_store32(&block.pointee.main_linked, newValue ? 1 : 0) }
  }

  /// Copy the app's faders into the pipeline's parameters (audio thread).
  /// The volume filters ramp to them as they would for a local change.
  @inline(__always)
  public func applyFaders(to params: ProcessingParameters) {
    for fader in Fader.allCases {
      let i = Int32(fader.rawValue)
      let state = params.fader(fader)
      let volume = Sample(unsafe dspm_bits_to_float(dspm_load32_relaxed(dspm_fader_volume(block, i))))
      if state.targetVolume != volume { state.targetVolume = volume }
      let muted = unsafe dspm_load32_relaxed(dspm_fader_muted(block, i)) != 0
      if state.isMuted != muted { state.isMuted = muted }
    }
  }

  // MARK: Telemetry (audio thread)

  /// Whether a viewer is watching, so telemetry is worth publishing.
  @inline(__always)
  public var isTelemetryActive: Bool {
    unsafe dspm_load32_relaxed(&block.pointee.telemetry_active) != 0
  }

  /// Become the telemetry publisher if there is none. `id` must be nonzero
  /// and unique among this process's users of the block.
  public func claimPublisher(_ id: Int) -> Bool {
    let current = publisher.load(ordering: .relaxed)
    if current == id { return true }
    return current == 0
      && publisher.compareExchange(expected: 0, desired: id, ordering: .relaxed).exchanged
  }

  /// Stop publishing as `id` (it is being torn down).
  public func releasePublisher(_ id: Int) {
    _ = publisher.compareExchange(expected: id, desired: 0, ordering: .relaxed)
  }

  /// Publish `chunk` as the signal entering the pipeline.
  public func publishCapture(_ chunk: borrowing AudioChunk) {
    unsafe publish(chunk, to: dspm_capture(block))
  }

  /// Publish `chunk` as the signal leaving the pipeline.
  public func publishPlayback(_ chunk: borrowing AudioChunk) {
    unsafe publish(chunk, to: dspm_playback(block))
  }

  /// Publish `frames` of silence leaving the pipeline (output paused).
  public func publishPlaybackSilence(frames: Int, channels: Int) {
    let side = unsafe dspm_playback(block)!
    let count = min(channels, Int(DSPM_MAX_CHANNELS))
    unsafe dspm_store32_relaxed(&side.pointee.channels, UInt32(count))
    for ch in 0..<count {
      unsafe dspm_store32_relaxed(dspm_side_rms(side, Int32(ch)), 0)
      unsafe dspm_store32_relaxed(dspm_side_peak(side, Int32(ch)), 0)
    }
    var done = 0
    while done < frames {
      let n = min(frames - done, Int(DSPM_HISTORY_MAX_WRITE))
      let start = unsafe dspm_load64(&side.pointee.write_index)
      for ch in 0..<count {
        let history = unsafe dspm_side_history(side, Int32(ch))!
        for i in 0..<n {
          let at = Int((start &+ UInt64(i)) & UInt64(DSPM_HISTORY_FRAMES - 1))
          unsafe dspm_store32_relaxed(history + at, 0)
        }
      }
      unsafe dspm_store64(&side.pointee.write_index, start &+ UInt64(n))
      done += n
    }
  }

  private func publish(_ chunk: borrowing AudioChunk, to side: UnsafeMutablePointer<dspm_side>) {
    let count = min(chunk.channels, Int(DSPM_MAX_CHANNELS))
    let frames = chunk.validFrames
    unsafe dspm_store32_relaxed(&side.pointee.channels, UInt32(count))
    for ch in 0..<count {
      let history = unsafe dspm_side_history(side, Int32(ch))!
      let start = unsafe dspm_load64(&side.pointee.write_index)
      var sum: Sample = 0
      var peak: Sample = 0
      chunk.withChannel(ch) { samples in
        for i in 0..<frames {
          let x = samples[i]
          sum += x * x
          peak = max(peak, abs(x))
          let at = Int((start &+ UInt64(i)) & UInt64(DSPM_HISTORY_FRAMES - 1))
          unsafe dspm_store32_relaxed(history + at, dspm_float_to_bits(Float(x)))
        }
      }
      let rms = frames > 0 ? (sum / Sample(frames)).squareRoot() : 0
      unsafe dspm_store32_relaxed(dspm_side_rms(side, Int32(ch)), dspm_float_to_bits(Float(rms)))
      unsafe dspm_store32_relaxed(dspm_side_peak(side, Int32(ch)), dspm_float_to_bits(Float(peak)))
    }
    // Publish in steps of at most DSPM_HISTORY_MAX_WRITE frames: a reader
    // only trusts frames that far behind the newest.
    var start = unsafe dspm_load64(&side.pointee.write_index)
    var left = frames
    while left > 0 {
      let n = min(left, Int(DSPM_HISTORY_MAX_WRITE))
      start &+= UInt64(n)
      unsafe dspm_store64(&side.pointee.write_index, start)
      left -= n
    }
  }

  // MARK: Status (control side)

  /// What the engine is doing, for the app.
  public struct Status: Equatable, Sendable {
    public var state: ProcessingState
    public var format: StreamFormat?
    public var chunkSize: Int
    public var device: String

    public init(state: ProcessingState, format: StreamFormat?, chunkSize: Int, device: String) {
      self.state = state
      self.format = format
      self.chunkSize = chunkSize
      self.device = device
    }
  }

  public func publish(_ status: Status) {
    let state: UInt32 =
      switch status.state {
      case .inactive: UInt32(DSPM_STATE_INACTIVE)
      case .starting: UInt32(DSPM_STATE_STARTING)
      case .running: UInt32(DSPM_STATE_RUNNING)
      case .paused: UInt32(DSPM_STATE_PAUSED)
      case .stalled: UInt32(DSPM_STATE_STALLED)
      }
    unsafe dspm_store32(&block.pointee.state, state)
    unsafe dspm_store32(&block.pointee.sample_rate, UInt32(status.format?.sampleRate ?? 0))
    unsafe dspm_store32(&block.pointee.chunk_size, UInt32(max(status.chunkSize, 0)))
    if status.state == .inactive {
      unsafe dspm_store32(&block.pointee.capture.channels, 0)
      unsafe dspm_store32(&block.pointee.playback.channels, 0)
    }
    unsafe dspm_store32(&block.pointee.channels, UInt32(status.format?.channels ?? 0))
    write(.device, status.device)
  }

  /// Record whether the configuration file was applied (`message` says why
  /// not, or what was applied).
  public func reportConfig(applied: Bool, message: String) {
    write(.message, message, always: true)
    unsafe dspm_store32(
      &block.pointee.config_status,
      UInt32(applied ? DSPM_CONFIG_APPLIED : DSPM_CONFIG_REJECTED))
    _ = unsafe dspm_add32(&block.pointee.config_generation, 1)
  }

  /// Tell the app which configuration file the engine reads.
  public func publishConfigPath(_ path: String) {
    write(.configPath, path)
  }

  /// Tell the app which devices a configuration may name: `name` is what
  /// the configuration holds, `description` what a person reads.
  public func publishDevices(_ devices: [(name: String, description: String)]) {
    let clean = { (text: String) in
      String(text.map { $0 == "\t" || $0 == "\n" ? " " : $0 })
    }
    write(.devices, devices.map { "\(clean($0.description))\t\(clean($0.name))\n" }.joined())
  }

  /// The block's text fields.
  public enum TextField: Int32, Sendable {
    case device = 0  // DSPM_TEXT_DEVICE
    case message = 1  // DSPM_TEXT_MESSAGE
    case configPath = 2  // DSPM_TEXT_CONFIG_PATH
    case devices = 3  // DSPM_TEXT_DEVICES
  }

  /// A text field, as the app reads it.
  public func readText(_ field: TextField) -> String {
    var chars = [CChar](repeating: 0, count: Int(DSPM_TEXT_BYTES))
    _ = chars.withUnsafeMutableBufferPointer { unsafe dspm_read_text(block, field.rawValue, $0.baseAddress) }
    return String(decoding: chars.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
  }

  /// Write a field, unless it already holds `text`.
  private func write(_ field: TextField, _ text: String, always: Bool = false) {
    if !always && readText(field) == text { return }
    text.withCString { unsafe dspm_write_text(block, field.rawValue, $0) }
  }

  // MARK: Log

  /// A line of the engine's log, as the block keeps it.
  public struct LogLine: Equatable, Sendable {
    public var level: LogLevel
    /// Milliseconds since 1970 (UTC).
    public var time: UInt64
    public var text: String

    public init(level: LogLevel, time: UInt64, text: String) {
      self.level = level
      self.time = time
      self.text = text
    }
  }

  /// Keep `text` among the block's recent log lines, for control apps to
  /// show. Not from the audio thread.
  public func appendLog(level: LogLevel, time: UInt64, text: String) {
    guard level != .off else { return }
    // Cut on a character boundary, so the app never sees half of one.
    var end = text.utf8.index(text.startIndex, offsetBy: Int(DSPM_LOG_BYTES) - 1, limitedBy: text.endIndex) ?? text.endIndex
    while end.samePosition(in: text.unicodeScalars) == nil { end = text.utf8.index(before: end) }
    String(text[..<end]).withCString { unsafe dspm_log_append(block, Self.code(level), time, $0) }
  }

  /// The log lines from `index` on, and the index to read from next. Lines
  /// already overwritten are skipped.
  public func logLines(from index: UInt32) -> (lines: [LogLine], next: UInt32) {
    let count = unsafe dspm_load32(&block.pointee.log_count)
    var index = index
    if count &- index > UInt32(DSPM_LOG_LINES) { index = count &- UInt32(DSPM_LOG_LINES) }
    var lines: [LogLine] = []
    var chars = [CChar](repeating: 0, count: Int(DSPM_LOG_BYTES))
    while index != count {
      var level: UInt32 = 0
      var time: UInt64 = 0
      let read = chars.withUnsafeMutableBufferPointer {
        unsafe dspm_log_read(block, index, &level, &time, $0.baseAddress)
      }
      if read == 0 { break }
      if read > 0 {
        let text = String(decoding: chars.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        lines.append(LogLine(level: Self.level(level), time: time, text: text))
      }
      index &+= 1
    }
    return (lines, index)
  }

  private static func code(_ level: LogLevel) -> UInt32 {
    switch level {
    case .off, .error: UInt32(DSPM_LOG_ERROR)
    case .warn: UInt32(DSPM_LOG_WARN)
    case .info: UInt32(DSPM_LOG_INFO)
    case .debug: UInt32(DSPM_LOG_DEBUG)
    case .trace: UInt32(DSPM_LOG_TRACE)
    }
  }

  private static func level(_ code: UInt32) -> LogLevel {
    switch Int(code) {
    case Int(DSPM_LOG_ERROR): .error
    case Int(DSPM_LOG_WARN): .warn
    case Int(DSPM_LOG_DEBUG): .debug
    case Int(DSPM_LOG_TRACE): .trace
    default: .info
    }
  }

  /// One control-side tick, about every 250 ms: beat the engine's heart,
  /// switch telemetry on while a viewer beats its own, and return the
  /// faders to save once they have settled since the last save.
  public func housekeep() -> [FaderLevel]? {
    _ = unsafe dspm_add32(&block.pointee.engine_heartbeat, 1)
    let beat = unsafe dspm_load32(&block.pointee.viewer_heartbeat)
    let generation = unsafe dspm_load32(&block.pointee.fader_generation)
    return control.withLock { control in
      if beat != control.lastViewerBeat {
        control.lastViewerBeat = beat
        control.ticksSinceViewerBeat = 0
      } else if control.ticksSinceViewerBeat < Int.max {
        control.ticksSinceViewerBeat += 1
      }
      let watching = control.ticksSinceViewerBeat < Self.viewerTimeoutTicks
      unsafe dspm_store32(&block.pointee.telemetry_active, watching ? 1 : 0)

      // Save once the app has stopped moving a fader for one tick.
      defer { control.seenFaderGeneration = generation }
      guard generation != control.savedFaderGeneration,
        generation == control.seenFaderGeneration
      else { return nil }
      control.savedFaderGeneration = generation
      return faders()
    }
  }

  // MARK: The app's side

  /// Bump the viewer heartbeat, as the app does while it shows telemetry.
  public func beatViewer() { _ = unsafe dspm_add32(&block.pointee.viewer_heartbeat, 1) }

  /// Bump the fader generation, as the app does after setting faders.
  public func markFadersChanged() { _ = unsafe dspm_add32(&block.pointee.fader_generation, 1) }

  /// The latest `count` frames of one side's channel (oldest first).
  public func history(capture: Bool, channel: Int, count: Int) -> [Float] {
    let side = unsafe capture ? dspm_capture(block)! : dspm_playback(block)!
    let end = unsafe dspm_load64(&side.pointee.write_index)
    let n = Int(min(UInt64(min(count, Int(DSPM_HISTORY_FRAMES))), end))
    let history = unsafe dspm_side_history(side, Int32(channel))!
    return (0..<n).map { i in
      let at = Int((end - UInt64(n) + UInt64(i)) & UInt64(DSPM_HISTORY_FRAMES - 1))
      return unsafe dspm_bits_to_float(dspm_load32_relaxed(history + at))
    }
  }

  /// Linear peak of one side's channel in the latest chunk.
  public func peak(capture: Bool, channel: Int) -> Float {
    let side = unsafe capture ? dspm_capture(block)! : dspm_playback(block)!
    return unsafe dspm_bits_to_float(dspm_load32(dspm_side_peak(side, Int32(channel))))
  }

  public var engineHeartbeat: UInt32 { unsafe dspm_load32(&block.pointee.engine_heartbeat) }
  public var configGeneration: UInt32 { unsafe dspm_load32(&block.pointee.config_generation) }
  public var configApplied: Bool {
    unsafe dspm_load32(&block.pointee.config_status) == UInt32(DSPM_CONFIG_APPLIED)
  }
  public var sampleRate: Int { Int(unsafe dspm_load32(&block.pointee.sample_rate)) }
  public var channels: Int { Int(unsafe dspm_load32(&block.pointee.channels)) }
  public var chunkSize: Int { Int(unsafe dspm_load32(&block.pointee.chunk_size)) }
}

// MARK: Saved faders

/// The faders saved next to the configuration, so they survive a restart
/// of the engine (or of the machine) while no app is running.
public enum SavedFaders {
  public static func load(from path: String) -> [SharedState.FaderLevel]? {
    guard let data = FileManager.default.contents(atPath: path),
      let file = try? JSONDecoder().decode(File.self, from: data)
    else { return nil }
    return file.faders
  }

  public static func save(
    _ faders: [SharedState.FaderLevel], to path: String, creatingDirectory: Bool = false
  ) throws {
    if creatingDirectory {
      try FileManager.default.createDirectory(
        at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(File(faders: faders))
    try data.write(to: URL(fileURLWithPath: path), options: .atomic)
  }

  private struct File: Codable {
    var faders: [SharedState.FaderLevel]
  }
}
