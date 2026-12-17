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

/// Reads the coefficients of a convolution filter.
///
/// Runs on the control plane only (it reads files and allocates). Every
/// coefficient it returns is finite, and there is at least one.
public enum ImpulseResponse {
  public static func coefficients(_ p: ConvParameters) throws -> [Double] {
    try p.validate()
    let taps: [Double]
    switch p.type {
    case .values:
      taps = p.values ?? []
    case .dummy:
      var impulse = [Double](repeating: 0, count: p.length ?? 1)
      impulse[0] = 1
      taps = impulse
    case .wav:
      let path = p.filename ?? ""
      taps = try wavChannel(read(path), channel: p.channel ?? 0, path: path)
    case .raw:
      let path = p.filename ?? ""
      let format = p.rawFormat ?? .text
      let skip = p.skipBytesLines ?? 0
      let limit = p.readBytesLines ?? 0
      taps =
        format == .text
        ? try text(read(path), skipLines: skip, readLines: limit, path: path)
        : try binary(read(path), format: format, skipBytes: skip, readBytes: limit, path: path)
    }
    guard !taps.isEmpty else {
      throw ConfigError.invalidFilter("Conv filter has no coefficients")
    }
    guard taps.count <= ConvParameters.maxLength else {
      throw ConfigError.invalidFilter(
        "Conv filter has more than \(ConvParameters.maxLength) taps")
    }
    if let index = taps.firstIndex(where: { !$0.isFinite }) {
      throw ConfigError.invalidFilter("Conv coefficient \(index) is not a finite number")
    }
    return taps
  }

  static func read(_ path: String) throws -> [UInt8] {
    let expanded = expandingTilde(path)
    guard let data = FileManager.default.contents(atPath: expanded) else {
      throw ConfigError.invalidFilter("Conv file '\(path)' cannot be opened or does not exist")
    }
    guard !data.isEmpty else {
      throw ConfigError.invalidFilter("Conv file '\(path)' is empty")
    }
    return [UInt8](data)
  }

  /// `~` and `~/…` name the user's home directory.
  static func expandingTilde(_ path: String) -> String {
    guard path == "~" || path.hasPrefix("~/") else { return path }
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return home + path.dropFirst()
  }

  // MARK: - Raw files

  /// One number per line. Blank lines and anything that isn't a single
  /// decimal number are errors.
  static func text(_ bytes: [UInt8], skipLines: Int, readLines: Int, path: String) throws
    -> [Double]
  {
    let content = String(decoding: bytes, as: UTF8.self)
    var lines = content.split(separator: "\n", omittingEmptySubsequences: false)
    // A final newline doesn't start another line.
    if lines.last?.isEmpty == true { lines.removeLast() }
    var taps: [Double] = []
    for (number, line) in lines.enumerated().dropFirst(skipLines) {
      if readLines > 0, taps.count == readLines { break }
      let field = trimmed(line)
      guard isDecimal(field), let value = Double(field) else {
        throw ConfigError.invalidFilter(
          "Conv file '\(path)' line \(number + 1): '\(field)' is not a number")
      }
      taps.append(value)
    }
    return taps
  }

  /// `line` without leading and trailing whitespace (including "\r").
  private static func trimmed(_ line: Substring) -> String {
    guard let first = line.firstIndex(where: { !$0.isWhitespace }),
      let last = line.lastIndex(where: { !$0.isWhitespace })
    else { return "" }
    return String(line[first...last])
  }

  /// A plain decimal or exponent number (no hex floats, no inf or nan).
  private static func isDecimal(_ field: String) -> Bool {
    !field.isEmpty && field.allSatisfy { $0.isASCII && ($0.isNumber || "+-.eE".contains($0)) }
  }

  static func binary(
    _ bytes: [UInt8], format: RawSampleFormat, skipBytes: Int, readBytes: Int, path: String
  ) throws -> [Double] {
    guard skipBytes < bytes.count else {
      throw ConfigError.invalidFilter(
        "Conv file '\(path)' is \(bytes.count) bytes, too short to skip \(skipBytes)")
    }
    var available = bytes.count - skipBytes
    if readBytes > 0 { available = min(available, readBytes) }
    let size = format.bytes
    return (0..<available / size).map { i in
      decode(bytes, at: skipBytes + i * size, format: format)
    }
  }

  static func decode(_ b: [UInt8], at o: Int, format: RawSampleFormat) -> Double {
    switch format {
    case .text:
      return 0
    case .s16:
      return Double(Int16(bitPattern: u16(b, o))) / 32768
    case .s24Packed:
      let raw = UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16
      return Double(Int32(bitPattern: raw << 8) >> 8) / 8_388_608
    case .s24RightJustified:
      return Double(Int32(bitPattern: u32(b, o) << 8) >> 8) / 8_388_608
    case .s24LeftJustified:
      return Double(Int32(bitPattern: u32(b, o) & 0xFFFF_FF00)) / 2_147_483_648
    case .s32:
      return Double(Int32(bitPattern: u32(b, o))) / 2_147_483_648
    case .f32:
      return Double(Float(bitPattern: u32(b, o)))
    case .f64:
      return Double(bitPattern: UInt64(u32(b, o)) | UInt64(u32(b, o + 4)) << 32)
    }
  }

  private static func u16(_ b: [UInt8], _ o: Int) -> UInt16 {
    UInt16(b[o]) | UInt16(b[o + 1]) << 8
  }

  private static func u32(_ b: [UInt8], _ o: Int) -> UInt32 {
    UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
  }

  // MARK: - WAV files

  /// Channel `channel` of a WAV (RIFF or RF64) file: integer PCM of 8 to
  /// 32 bits, or 32- or 64-bit float, plain or extensible.
  static func wavChannel(_ b: [UInt8], channel: Int, path: String) throws -> [Double] {
    func fail(_ reason: String) -> ConfigError {
      ConfigError.invalidFilter("Conv file '\(path)': \(reason)")
    }
    func tag(_ o: Int) -> String { String(decoding: b[o..<o + 4], as: UTF8.self) }
    guard b.count >= 12, ["RIFF", "RF64"].contains(tag(0)), tag(8) == "WAVE" else {
      throw fail("not a WAV file")
    }
    var formatTag: UInt16?
    var channels = 0
    var blockAlign = 0
    var bits = 0
    var data: Range<Int>?
    var rf64DataSize: Int?
    var o = 12
    while o + 8 <= b.count {
      let id = tag(o)
      var size = Int(u32(b, o + 4))
      let body = o + 8
      if id == "data", size == 0xFFFF_FFFF, let rf64DataSize { size = rf64DataSize }
      let end = min(b.count, body + size)
      switch id {
      case "ds64" where size >= 16:
        rf64DataSize = Int(UInt64(u32(b, body + 8)) | UInt64(u32(b, body + 12)) << 32)
      case "fmt " where size >= 16:
        formatTag = u16(b, body)
        channels = Int(u16(b, body + 2))
        blockAlign = Int(u16(b, body + 12))
        bits = Int(u16(b, body + 14))
        // Extensible: the real format is the start of the subformat GUID.
        if formatTag == 0xFFFE, size >= 26 { formatTag = u16(b, body + 24) }
      case "data":
        data = body..<end
      default:
        break
      }
      // Chunks are padded to an even size.
      o = body + size + (size & 1)
    }
    guard let formatTag, channels > 0, blockAlign > 0 else { throw fail("no format chunk") }
    guard let data else { throw fail("no data chunk") }
    guard channel < channels else {
      throw fail("channel \(channel) requested, but the file has \(channels)")
    }
    let container = blockAlign / channels
    let format: RawSampleFormat?
    var unsigned8 = false
    switch (formatTag, container) {
    case (1, 1): format = nil; unsigned8 = true
    case (1, 2): format = .s16
    case (1, 3): format = .s24Packed
    // Valid bits sit at the top of the container, so read all 32.
    case (1, 4): format = .s32
    case (3, 4): format = .f32
    case (3, 8): format = .f64
    default:
      throw fail("unsupported encoding (format \(formatTag), \(bits) bits)")
    }
    let frames = data.count / blockAlign
    return (0..<frames).map { frame in
      let offset = data.lowerBound + frame * blockAlign + channel * container
      if unsigned8 { return (Double(b[offset]) - 128) / 128 }
      return decode(b, at: offset, format: format ?? .s16)
    }
  }
}
