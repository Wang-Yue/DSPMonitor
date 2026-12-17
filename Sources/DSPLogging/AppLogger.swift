// Minimal logger for the control side. Never call it from an audio
// callback: building the message allocates and the handler may do I/O.

import DSPConfig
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
import Synchronization

/// One log message, as delivered to the handler.
public struct LogRecord: Sendable {
  public let timestamp: Date
  public let level: LogLevel
  public let label: String
  public let message: String

  /// `[LEVEL] label: message`, the format printed when no handler is set.
  public var formatted: String {
    "[\(level.rawValue.uppercased())] \(label): \(message)"
  }
}

public struct Logger: Sendable {
  /// Receives every record that passes `level`, synchronously on the
  /// logging thread, so records arrive in the order they were logged.
  public typealias Handler = @Sendable (LogRecord) -> Void

  /// Process-wide threshold; messages less severe than this are dropped
  /// before their text is built.
  public static var level: LogLevel {
    get { shared.withLock { $0.level } }
    set { shared.withLock { $0.level = newValue } }
  }

  /// Route records to `handler` instead of stdout; `nil` restores stdout.
  public static func setHandler(_ handler: Handler?) {
    shared.withLock { $0.handler = handler }
  }

  private struct Shared {
    var level = LogLevel.info
    var handler: Handler?
  }
  private static let shared = Mutex(Shared())

  public let label: String

  public init(label: String) {
    self.label = label
  }

  public func error(_ message: @autoclosure () -> String) { log(.error, message) }
  public func warning(_ message: @autoclosure () -> String) { log(.warn, message) }
  public func info(_ message: @autoclosure () -> String) { log(.info, message) }
  public func debug(_ message: @autoclosure () -> String) { log(.debug, message) }

  private func log(_ level: LogLevel, _ message: () -> String) {
    let (threshold, handler) = Self.shared.withLock { ($0.level, $0.handler) }
    guard level != .off, level.severity <= threshold.severity else { return }
    let record = LogRecord(timestamp: Date(), level: level, label: label, message: message())
    // Call the handler outside the lock so it may itself log or change
    // the level without deadlocking.
    if let handler {
      handler(record)
    } else {
      print(record.formatted)
    }
  }
}
