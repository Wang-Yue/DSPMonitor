// The APO's log, %ProgramData%\DSPMonitor\DSPMonitorAPO.log: the APO runs
// inside audiodg.exe, which has no console. Messages from the engine
// libraries arrive here too, through `Logger`. When the file passes
// `limit` it is moved to DSPMonitorAPO.old.log and started afresh.
//
// Every line also goes to the shared blocks, so control apps show the log.
// The APO's lines are not per device: each block gets all of them, and a
// block opened later starts with the most recent ones.
//
// Never call this on the audio thread.

import DSPLogging
#if canImport(FoundationEssentials)
  // Not Foundation: it would pull ICU into the Windows APO.
  import FoundationEssentials
  #if canImport(ucrt)
    import ucrt
  #elseif canImport(Glibc)
    import Glibc
  #endif
#else
  import Foundation
#endif
import DSPShared
import Synchronization
import WinSDK

enum APOLog {
  static let path = ConfigFile.directory + #"\DSPMonitorAPO.log"#
  static let previousPath = ConfigFile.directory + #"\DSPMonitorAPO.old.log"#
  static let limit = 1 << 20

  private static let logger: Logger = {
    Logger.setHandler { record in
      APOLog.append("\(record.level.rawValue.uppercased()) \(record.label): \(record.message)")
      APOLog.mirror(
        SharedState.LogLine(
          level: record.level, time: UInt64(max(0, record.timestamp.timeIntervalSince1970 * 1000)),
          text: "\(record.label): \(record.message)"))
    }
    return Logger(label: "apo")
  }()

  /// Serializes writers; the value is the file's size, nil until opened.
  private static let size = Mutex<Int?>(nil)

  static func write(_ message: String) {
    logger.info(message)
  }

  static func debug(_ message: String) {
    logger.debug(message)
  }

  private struct Mirror: Sendable {
    var blocks: [SharedState] = []
    /// The latest lines, for blocks opened later.
    var recent: [SharedState.LogLine] = []
  }
  private static let recentLimit = 64
  /// Its own lock: lines are logged while SharedBlock holds its own.
  private static let mirrors = Mutex(Mirror())

  /// Send the log to `block` from now on, starting with the latest lines.
  static func mirror(to block: SharedState) {
    mirrors.withLock { mirror in
      for line in mirror.recent { block.appendLog(level: line.level, time: line.time, text: line.text) }
      mirror.blocks.append(block)
    }
  }

  private static func mirror(_ line: SharedState.LogLine) {
    mirrors.withLock { mirror in
      mirror.recent.append(line)
      if mirror.recent.count > recentLimit { mirror.recent.removeFirst(mirror.recent.count - recentLimit) }
      for block in mirror.blocks { block.appendLog(level: line.level, time: line.time, text: line.text) }
    }
  }

  private static func append(_ line: String) {
    let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true))
    let data = Data("\(stamp) [\(ProcessInfo.processInfo.processIdentifier)] \(line)\r\n".utf8)
    size.withLock { size in
      let files = FileManager.default
      var current = size ?? ((try? files.attributesOfItem(atPath: path)[.size] as? Int) ?? 0)
      if current + data.count > limit {
        try? files.removeItem(atPath: previousPath)
        try? files.moveItem(atPath: path, toPath: previousPath)
        current = 0
      }
      Self.appendToFile(data)
      size = current + data.count
    }
  }

  /// FileHandle is Foundation-only (ICU), so open the file with Win32.
  private static func appendToFile(_ data: Data) {
    let handle = path.withCString(encodedAs: UTF16.self) {
      unsafe CreateFileW(
        $0, DWORD(FILE_APPEND_DATA), DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
        nil, DWORD(OPEN_ALWAYS), DWORD(FILE_ATTRIBUTE_NORMAL), nil)
    }
    guard let handle = unsafe handle, unsafe handle != INVALID_HANDLE_VALUE else { return }
    defer { unsafe CloseHandle(handle) }
    unsafe data.withUnsafeBytes { bytes in
      var written: DWORD = 0
      _ = unsafe WriteFile(handle, bytes.baseAddress, DWORD(bytes.count), &written, nil)
    }
  }
}
