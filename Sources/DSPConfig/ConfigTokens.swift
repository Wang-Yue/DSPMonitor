// Format tokens in names and file paths.
//
// A configuration doesn't know the format it will run at, but some of it
// may depend on it: an impulse response recorded per sample rate, or a
// filter meant for one channel layout. Filter and mixer names, the names
// pipeline steps refer to, and conv filenames may therefore contain
//
//   $samplerate$   the device's sample rate, e.g. 44100
//   $channels$     the device's channel count, e.g. 2
//
// which are replaced when the configuration is checked against, and built
// for, a device format. `fir_$samplerate$` becomes `fir_44100`, and
// `/path/to/filter_$samplerate$.raw` becomes `/path/to/filter_44100.raw`.
// When the device changes format the stored configuration is resolved
// again, so the new rate picks up its own files.

extension DSPConfiguration {
  public static let sampleRateToken = "$samplerate$"
  public static let channelsToken = "$channels$"

  /// Whether any name or path in the configuration uses a format token.
  public var usesFormatTokens: Bool {
    let names =
      Array((filters ?? [:]).keys) + Array((mixers ?? [:]).keys)
      + (pipeline ?? []).flatMap { ($0.names ?? []) + ($0.name.map { [$0] } ?? []) }
      + (filters ?? [:]).values.compactMap(\.filename)
    return names.contains { Self.containsToken($0) }
  }

  /// This configuration with every format token replaced by `format`'s
  /// value. Throws if two filters or two mixers end up with the same name.
  public func resolvingTokens(for format: StreamFormat) throws -> DSPConfiguration {
    guard usesFormatTokens else { return self }
    let resolve = { (text: String) in Self.substitute(text, format: format) }

    var resolved = self
    if let filters {
      resolved.filters = try Self.renamed(filters, kind: "filter", resolve) {
        $0.withFilename(resolve)
      }
    }
    if let mixers {
      resolved.mixers = try Self.renamed(mixers, kind: "mixer", resolve) { $0 }
    }
    resolved.pipeline = pipeline?.map { step in
      var step = step
      step.name = step.name.map(resolve)
      step.names = step.names?.map(resolve)
      return step
    }
    return resolved
  }

  static func substitute(_ text: String, format: StreamFormat) -> String {
    guard containsToken(text) else { return text }
    return
      text
      .replacing(sampleRateToken, with: String(format.sampleRate))
      .replacing(channelsToken, with: String(format.channels))
  }

  private static func containsToken(_ text: String) -> Bool {
    text.contains(sampleRateToken) || text.contains(channelsToken)
  }

  private static func renamed<Value>(
    _ items: [String: Value], kind: String, _ resolve: (String) -> String,
    _ transform: (Value) -> Value
  ) throws -> [String: Value] {
    var result: [String: Value] = [:]
    result.reserveCapacity(items.count)
    for (name, value) in items {
      let newName = resolve(name)
      guard result[newName] == nil else {
        throw ConfigError.validationError(
          "Two \(kind)s are both named '\(newName)' at this format")
      }
      result[newName] = transform(value)
    }
    return result
  }
}

extension FilterConfig {
  /// The file this filter reads, if any.
  var filename: String? {
    if case .conv(let p) = self { p.filename } else { nil }
  }

  func withFilename(_ transform: (String) -> String) -> FilterConfig {
    guard case .conv(var p) = self, let filename = p.filename else { return self }
    p.filename = transform(filename)
    return .conv(p)
  }
}
