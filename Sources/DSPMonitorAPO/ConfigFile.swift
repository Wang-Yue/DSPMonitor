// Where the APO keeps its files: %ProgramData%\DSPMonitor, which the
// installer creates and lets the audio engine's account (LOCAL SERVICE)
// write to.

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

enum ConfigFile {
  static let directory: String = {
    let programData = ProcessInfo.processInfo.environment["ProgramData"] ?? #"C:\ProgramData"#
    return programData + #"\DSPMonitor"#
  }()

  static let path = directory + #"\config.json"#

  struct ReadError: Error, CustomStringConvertible {
    let reason: String
    var description: String { "Cannot read \(ConfigFile.path): \(reason)" }
  }

  static func read() -> Result<String, ReadError> {
    do {
      let data = try Data(contentsOf: URL(fileURLWithPath: path))
      guard let text = String(data: data, encoding: .utf8) else {
        return .failure(ReadError(reason: "not UTF-8"))
      }
      return .success(text)
    } catch {
      return .failure(ReadError(reason: "\(error)"))
    }
  }
}
