public enum LogLevel: String, CaseIterable, Identifiable, Sendable {
  case off = "Off"
  case error = "Error"
  case warn = "Warn"
  case info = "Info"
  case debug = "Debug"
  case trace = "Trace"
  public var id: String { rawValue }

  /// Lower is more severe; a message is printed when its severity is at
  /// most the current threshold's.
  public var severity: Int {
    switch self {
    case .off: 0
    case .error: 1
    case .warn: 2
    case .info: 3
    case .debug: 4
    case .trace: 5
    }
  }
}
