// Offline configuration check, for the command-line tools: everything the
// engine checks before it runs a configuration, at each of a list of
// formats instead of the device's. Building the pipeline is part of it, so
// rate-dependent filter limits (a biquad below Nyquist, a delay within
// range) and unreadable Conv files are reported too.

import DSPAudio
import DSPConfig
import DSPFilters

public struct ConfigCheck: Sendable, CustomStringConvertible {
  /// Formats to check when none are given: stereo at common rates.
  public static let defaultFormats = [44100, 48000, 96000].map {
    StreamFormat(sampleRate: $0, channels: 2)
  }

  public struct FormatResult: Sendable {
    public let format: StreamFormat
    /// Why the configuration cannot run at `format`; nil if it can.
    public let problem: String?
  }

  /// Why the configuration cannot run at any format (it does not parse,
  /// or a format-independent check fails); nil if it parsed.
  public let problem: String?
  /// One result per checked format; empty if `problem` is set.
  public let results: [FormatResult]

  public var passed: Bool { problem == nil && results.allSatisfy { $0.problem == nil } }

  public init(json: String, formats: [StreamFormat] = ConfigCheck.defaultFormats) {
    let config: DSPConfiguration
    do {
      config = try ConfigLoader.parse(json: json)
    } catch {
      problem = "\(error)"
      results = []
      return
    }
    problem = nil
    results = formats.map { format in
      do {
        try ConfigLoader.validate(config, for: format)
        _ = try Pipeline(config: config, format: format, processingParams: ProcessingParameters())
        return FormatResult(format: format, problem: nil)
      } catch {
        return FormatResult(format: format, problem: "\(error)")
      }
    }
  }

  /// One line per finding, then a verdict.
  public var description: String {
    if let problem { return "Invalid: \(problem)" }
    var lines = results.map { result in
      let format = "\(result.format.sampleRate) Hz, \(result.format.channels) ch"
      return result.problem.map { "\(format): \($0)" } ?? "\(format): OK"
    }
    lines.append(passed ? "Valid." : "Not valid at every format.")
    return lines.joined(separator: "\n")
  }

  /// Parses a comma-separated rate list such as "44100,48000".
  public static func rates(_ text: String) -> [Int]? {
    let rates = text.split(separator: ",", omittingEmptySubsequences: false).map { Int($0) }
    guard !rates.isEmpty, rates.allSatisfy({ ($0 ?? 0) > 0 }) else { return nil }
    return rates.compactMap { $0 }
  }
}
