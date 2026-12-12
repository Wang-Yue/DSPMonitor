// Minimal logger for the control side. Never call it from an audio
// callback: building the message allocates and printing is a system call.

import DSPConfig
import Synchronization

public struct Logger: Sendable {
  /// Process-wide threshold; messages less severe than this are dropped
  /// before their text is built.
  public static var level: LogLevel {
    get { threshold.withLock { $0 } }
    set { threshold.withLock { $0 = newValue } }
  }
  private static let threshold = Mutex(LogLevel.info)

  public let label: String

  public init(label: String) {
    self.label = label
  }

  public func error(_ message: @autoclosure () -> String) { log(.error, message) }
  public func warning(_ message: @autoclosure () -> String) { log(.warn, message) }
  public func info(_ message: @autoclosure () -> String) { log(.info, message) }
  public func debug(_ message: @autoclosure () -> String) { log(.debug, message) }

  private func log(_ level: LogLevel, _ message: () -> String) {
    guard level != .off, level.severity <= Self.level.severity else { return }
    // `print` writes the whole line under stdout's lock, so lines from
    // different threads never interleave.
    print("[\(level.rawValue.uppercased())] \(label): \(message())")
  }
}
