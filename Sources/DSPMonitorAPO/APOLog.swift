// The APO's log, %ProgramData%\DSPMonitor\DSPMonitorAPO.log: the APO runs
// inside audiodg.exe, which has no console. Messages from the engine
// libraries arrive here too, through `Logger`. When the file passes
// `limit` it is moved to DSPMonitorAPO.old.log and started afresh.
//
// Never call this on the audio thread.

import DSPLogging
import Foundation
import Synchronization

enum APOLog {
  static let path = ConfigFile.directory + #"\DSPMonitorAPO.log"#
  static let previousPath = ConfigFile.directory + #"\DSPMonitorAPO.old.log"#
  static let limit = 1 << 20

  private static let logger: Logger = {
    Logger.setHandler { record in
      APOLog.append("\(record.level.rawValue.uppercased()) \(record.label): \(record.message)")
    }
    return Logger(label: "apo")
  }()

  /// Serializes writers; the value is the file's size, nil until opened.
  private static let size = Mutex<Int?>(nil)

  static func write(_ message: String) {
    logger.info(message)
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
      if !files.fileExists(atPath: path) {
        _ = files.createFile(atPath: path, contents: nil)
      }
      guard let handle = FileHandle(forWritingAtPath: path) else { return }
      defer { try? handle.close() }
      _ = try? handle.seekToEnd()
      try? handle.write(contentsOf: data)
      size = current + data.count
    }
  }
}
