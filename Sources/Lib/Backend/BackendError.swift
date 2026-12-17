/// Errors raised by the audio backends.
public enum BackendError: Error, Sendable, CustomStringConvertible {
  case deviceNotFound(String)
  case initializationFailed(String)
  case unsupported(String)

  public var description: String {
    switch self {
    case .deviceNotFound(let msg): return "Device not found: \(msg)"
    case .initializationFailed(let msg): return "Initialization failed: \(msg)"
    case .unsupported(let msg): return "Unsupported: \(msg)"
    }
  }
}
