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

/// The playback device an APO instance runs on.
struct Endpoint: Hashable, Sendable {
  /// The GUID part of its endpoint ID, `{...}` in lowercase: the name of its
  /// key under the registry's MMDevices\Audio\Render.
  let id: String
  /// Its friendly name, such as "Speakers (USB DAC)" (may be empty).
  let name: String
}

/// Each device reads its own file, `devices\{guid}.json`, once there is
/// one (the app creates it); until then it reads the shared `config.json`.
/// An instance that cannot tell its device always reads `config.json`.
enum ConfigFile {
  static let directory: String = {
    let programData = ProcessInfo.processInfo.environment["ProgramData"] ?? #"C:\ProgramData"#
    return programData + #"\DSPMonitor"#
  }()

  static let path = directory + #"\config.json"#
  static let devicesDirectory = directory + #"\devices"#

  /// The file to edit for `endpoint`'s processing.
  static func path(for endpoint: Endpoint?) -> String {
    guard let endpoint else { return path }
    return devicesDirectory + #"\"# + endpoint.id + ".json"
  }

  /// Where `endpoint`'s faders are saved.
  static func fadersPath(for endpoint: Endpoint?) -> String {
    guard let endpoint else { return directory + #"\faders.json"# }
    return devicesDirectory + #"\"# + endpoint.id + ".faders.json"
  }

  struct ReadError: Error, Equatable, Sendable, CustomStringConvertible {
    let path: String
    let reason: String
    var description: String { "Cannot read \(path): \(reason)" }
  }

  /// A configuration as read for one device.
  struct Loaded: Equatable, Sendable {
    /// The file it came from.
    let path: String
    let text: Result<String, ReadError>
  }

  static func read(for endpoint: Endpoint?) -> Loaded {
    let own = path(for: endpoint)
    let chosen = FileManager.default.fileExists(atPath: own) ? own : path
    return Loaded(path: chosen, text: read(chosen))
  }

  private static func read(_ path: String) -> Result<String, ReadError> {
    do {
      let data = try Data(contentsOf: URL(fileURLWithPath: path))
      guard let text = String(data: data, encoding: .utf8) else {
        return .failure(ReadError(path: path, reason: "not UTF-8"))
      }
      return .success(text)
    } catch {
      return .failure(ReadError(path: path, reason: "\(error)"))
    }
  }
}
