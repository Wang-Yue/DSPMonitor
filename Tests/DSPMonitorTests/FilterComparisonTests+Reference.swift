// Reference comparisons for the filters not covered by the raw-coefficient
// cases: parametric biquads, biquad combos, delay and convolution, including
// the impulse response file readers.
//
// Where the harness takes a filter config (`filter_json`), both sides decode
// the same JSON, so the comparison also checks that the configs agree.

import Foundation
import Testing

@testable import DSPAudio
@testable import DSPConfig
@testable import DSPFilters

extension FilterComparisonTests {

  // MARK: - Helpers

  /// Runs `config` through the Swift filters, one chunk at a time.
  private func swiftOutput(_ config: FilterConfig, input: [Double]) throws -> [Double] {
    var filters = try FilterFactory.parts(
      config: config, sampleRate: Self.sampleRate, chunkSize: Self.chunkSize
    ).map(\.filter)
    var output = input
    var start = 0
    while start < output.count {
      let end = min(start + Self.chunkSize, output.count)
      var slice = Array(output[start..<end])
      for i in filters.indices { filters[i].process(waveform: &slice) }
      output.replaceSubrange(start..<end, with: slice)
      start = end
    }
    return output
  }

  /// Runs the harness `mode` with `args`, then the input and output paths.
  /// Nil when the harness is missing.
  private func reference(_ mode: String, _ args: [String], label: String, input: [Double])
    throws -> [Double]?
  {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let inPath = directory.appendingPathComponent("\(mode)_\(label)_in.raw").path
    let refPath = directory.appendingPathComponent("\(mode)_\(label)_ref.raw").path
    try writeRaw(input, to: inPath)
    guard try runHarness([mode] + args + [inPath, refPath]) else { return nil }
    return try readRaw(from: refPath)
  }

  private func jsonString(_ value: String) throws -> String {
    String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
  }

  private func decode(_ json: String) throws -> FilterConfig {
    try JSONDecoder().decode(FilterConfig.self, from: Data(json.utf8))
  }

  /// Compares `json` run by the harness's `filter_json` mode and by Swift.
  private func compareConfig(_ json: String, label: String, tolerance: Double) throws {
    let input = makeTestSignal()
    guard
      let ref = try reference(
        "filter_json", [json, String(Self.sampleRate), String(Self.chunkSize)],
        label: label, input: input)
    else { return }
    expectMatch(try swiftOutput(decode(json), input: input), ref, label, tolerance)
  }

  private func expectMatch(
    _ swift: [Double], _ ref: [Double], _ label: String, _ tolerance: Double
  ) {
    #expect(swift.count == ref.count, "\(label)")
    var worst = 0.0
    for i in 0..<min(swift.count, ref.count) { worst = max(worst, abs(swift[i] - ref[i])) }
    print("[\(label)] maxAbsDiff=\(worst) (n=\(swift.count))")
    #expect(worst < tolerance, "\(label): maxAbsDiff \(worst)")
  }

  private static func number(_ value: Double) -> String { "\(value)" }

  // MARK: - Parametric biquads

  static let biquadConfigs: [(String, String)] = [
    ("highpass", #"{"type":"Highpass","freq":300,"q":0.8}"#),
    ("lowpass", #"{"type":"Lowpass","freq":2500,"q":0.6}"#),
    ("highpass-fo", #"{"type":"HighpassFO","freq":150}"#),
    ("lowpass-fo", #"{"type":"LowpassFO","freq":5000}"#),
    ("peaking-q", #"{"type":"Peaking","freq":1000,"q":1.4,"gain":-4.5}"#),
    ("peaking-bw", #"{"type":"Peaking","freq":3000,"bandwidth":0.7,"gain":6}"#),
    ("highshelf-q", #"{"type":"Highshelf","freq":4000,"q":0.7,"gain":3}"#),
    ("highshelf-slope", #"{"type":"Highshelf","freq":6000,"slope":9,"gain":-5}"#),
    ("lowshelf-q", #"{"type":"Lowshelf","freq":120,"q":0.9,"gain":4}"#),
    ("lowshelf-slope", #"{"type":"Lowshelf","freq":200,"slope":6,"gain":-3}"#),
    ("highshelf-fo", #"{"type":"HighshelfFO","freq":3000,"gain":2.5}"#),
    ("lowshelf-fo", #"{"type":"LowshelfFO","freq":250,"gain":-2}"#),
    ("notch-q", #"{"type":"Notch","freq":1500,"q":4}"#),
    ("notch-bw", #"{"type":"Notch","freq":800,"bandwidth":0.3}"#),
    ("bandpass-q", #"{"type":"Bandpass","freq":2000,"q":1.2}"#),
    ("bandpass-bw", #"{"type":"Bandpass","freq":500,"bandwidth":1.5}"#),
    ("allpass-q", #"{"type":"Allpass","freq":1000,"q":0.5}"#),
    ("allpass-bw", #"{"type":"Allpass","freq":4000,"bandwidth":2}"#),
    ("allpass-fo", #"{"type":"AllpassFO","freq":700}"#),
    ("free", #"{"type":"Free","b0":0.9,"b1":-1.6,"b2":0.75,"a1":-1.55,"a2":0.62}"#),
    ("general-notch", #"{"type":"GeneralNotch","freq_z":1000,"freq_p":1400,"q_p":0.8}"#),
    (
      "general-notch-dc",
      #"{"type":"GeneralNotch","freq_z":2500,"freq_p":900,"q_p":1.6,"normalize_at_dc":true}"#
    ),
    (
      "linkwitz-transform",
      #"{"type":"LinkwitzTransform","freq_act":55,"q_act":0.9,"freq_target":28,"q_target":0.6}"#
    ),
  ]

  @Test(arguments: biquadConfigs)
  func Biquad_Parametric(label: String, parameters: String) throws {
    try compareConfig(
      #"{"type":"Biquad","parameters":\#(parameters)}"#, label: "biquad-\(label)",
      tolerance: 1e-12)
  }

  // MARK: - Biquad combos

  static let crossoverCombos: [(String, Double, Int)] = [
    ("butterworth_lowpass", 1200, 4),
    ("butterworth_highpass", 600, 3),
    ("butterworth_lowpass", 80, 1),
    ("linkwitz_riley_lowpass", 2000, 4),
    ("linkwitz_riley_highpass", 1500, 2),
    ("linkwitz_riley_highpass", 300, 8),
  ]

  @Test(arguments: crossoverCombos)
  func BiquadCombo_Crossover(mode: String, freq: Double, order: Int) throws {
    let label = "\(mode)-\(order)"
    let input = makeTestSignal()
    guard
      let ref = try reference(
        "biquad_combo",
        [mode, Self.number(freq), String(order), String(Self.sampleRate), String(Self.chunkSize)],
        label: label, input: input)
    else { return }
    let type = mode.split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst() }
      .joined()
    let config = try decode(
      #"{"type":"BiquadCombo","parameters":{"type":"\#(type)","freq":\#(freq),"order":\#(order)}}"#
    )
    expectMatch(try swiftOutput(config, input: input), ref, label, 1e-12)
  }

  @Test func BiquadCombo_Tilt() throws {
    let input = makeTestSignal()
    guard
      let ref = try reference(
        "biquad_combo", ["tilt", "4.5", String(Self.sampleRate), String(Self.chunkSize)],
        label: "tilt", input: input)
    else { return }
    let config = try decode(#"{"type":"BiquadCombo","parameters":{"type":"Tilt","gain":4.5}}"#)
    expectMatch(try swiftOutput(config, input: input), ref, "tilt", 1e-12)
  }

  @Test func BiquadCombo_GraphicEqualizer() throws {
    let input = makeTestSignal()
    let gains = [1.0, -2.0, 3.0, -1.5, 0.5, 0, 2, -4]
    guard
      let ref = try reference(
        "biquad_combo",
        [
          "graphic_equalizer", "20", "20000", gains.map(Self.number).joined(separator: ","),
          String(Self.sampleRate), String(Self.chunkSize),
        ],
        label: "geq", input: input)
    else { return }
    let config = try decode(
      #"{"type":"BiquadCombo","parameters":{"type":"GraphicEqualizer","freq_min":20,"freq_max":20000,"gains":\#(gains)}}"#
    )
    // The reference designs the bands in single precision.
    expectMatch(try swiftOutput(config, input: input), ref, "geq", 2e-7)
  }

  private static let peqBands: [PeqBand] = [
    PeqBand(freq: 80, q: 0.707, gain: 3),
    PeqBand(freq: 250, q: 1.5, gain: -2),
    PeqBand(freq: 1000, q: 2, gain: 4),
    PeqBand(freq: 4000, q: 1, gain: -1),
    PeqBand(freq: 12000, q: 0.707, gain: 2.5),
  ]

  private func peqReference(label: String, input: [Double]) throws -> [Double]? {
    let bands = Self.peqBands.map { "\($0.freq):\($0.q):\($0.gain)" }.joined(separator: ",")
    return try reference(
      "biquad_combo",
      ["n_point_peq", bands, String(Self.sampleRate), String(Self.chunkSize)],
      label: label, input: input)
  }

  @Test func BiquadCombo_NPointPeq() throws {
    let input = makeTestSignal()
    guard let ref = try peqReference(label: "n_point_peq", input: input) else { return }
    let bands = Self.peqBands.map { #"{"freq":\#($0.freq),"q":\#($0.q),"gain":\#($0.gain)}"# }
      .joined(separator: ",")
    let config = try decode(
      #"{"type":"BiquadCombo","parameters":{"type":"NPointPeq","bands":[\#(bands)]}}"#)
    expectMatch(try swiftOutput(config, input: input), ref, "n_point_peq", 1e-12)
  }

  // MARK: - Delay

  static let delays: [(Double, String, Bool)] = [
    (50, "samples", false),
    (0.6, "samples", true),
    (2.3, "samples", true),
    (7.5, "samples", false),
    (1.5, "ms", true),
    (250, "us", false),
    (100, "mm", true),
    (0.001, "s", false),
  ]

  @Test(arguments: delays)
  func Delay_Reference(delay: Double, unit: String, subsample: Bool) throws {
    let label = "\(delay)\(unit)\(subsample ? "-sub" : "")"
    let input = makeTestSignal()
    guard
      let ref = try reference(
        "delay",
        [
          Self.number(delay), unit, subsample ? "1" : "0", String(Self.sampleRate),
          String(Self.chunkSize),
        ],
        label: label, input: input)
    else { return }
    let config = try decode(
      #"{"type":"Delay","parameters":{"delay":\#(delay),"delay_unit":"\#(unit)","subsample":\#(subsample)}}"#
    )
    expectMatch(try swiftOutput(config, input: input), ref, "delay \(label)", 1e-12)
  }

  // MARK: - Convolution

  private func randomTaps(_ count: Int, seed: UInt64) -> [Double] {
    var rng = SeededRNG(seed: seed)
    return (0..<count).map { _ in Double.random(in: -1.0...1.0, using: &rng) }
  }

  @Test(arguments: [1, 100, 1024, 2000, 5000])
  func Convolution_Vs_Rust_RandomIR(taps: Int) throws {
    let label = "random-\(taps)"
    let coeffs = randomTaps(taps, seed: 0x1234_5678_9ABC_DEF0)
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let coeffsPath = directory.appendingPathComponent("conv_\(label)_coeffs.raw").path
    try writeRaw(coeffs, to: coeffsPath)
    let input = makeTestSignal()
    guard
      let ref = try reference(
        "conv", [String(Self.chunkSize), coeffsPath], label: label, input: input)
    else { return }
    var p = ConvParameters(type: .values)
    p.values = coeffs
    expectMatch(try swiftOutput(.conv(p), input: input), ref, "conv \(label)", 1e-12)
  }

  // MARK: - Impulse response files

  /// Little-endian bytes of `value`'s low `count` bytes.
  private static func bytes(_ value: UInt64, _ count: Int) -> [UInt8] {
    (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
  }

  /// `taps` encoded as `format`, scaled to full range for integer formats.
  private static func encode(_ taps: [Double], format: String) -> [UInt8] {
    func int(_ x: Double, bits: Int) -> Int64 {
      let full = Double(Int64(1) << (bits - 1))
      return Int64((x * full).rounded()).clamped(to: -Int64(full)...Int64(full) - 1)
    }
    return taps.flatMap { x -> [UInt8] in
      switch format {
      case "S16_LE": return bytes(UInt64(bitPattern: int(x, bits: 16)), 2)
      case "S24_3_LE": return bytes(UInt64(bitPattern: int(x, bits: 24)), 3)
      case "S24_4_RJ_LE": return bytes(UInt64(bitPattern: int(x, bits: 24)), 4)
      case "S24_4_LJ_LE": return bytes(UInt64(bitPattern: int(x, bits: 24) << 8), 4)
      case "S32_LE": return bytes(UInt64(bitPattern: int(x, bits: 32)), 4)
      case "F32_LE": return bytes(UInt64(Float(x).bitPattern), 4)
      case "F64_LE": return bytes(x.bitPattern, 8)
      default: return Array("\(x)\n".utf8)
      }
    }
  }

  static let rawFormats = [
    "S16_LE", "S24_3_LE", "S24_4_RJ_LE", "S24_4_LJ_LE", "S32_LE", "F32_LE", "F64_LE", "TEXT",
  ]

  @Test(arguments: rawFormats)
  func Convolution_RawFile(format: String) throws {
    let taps = randomTaps(300, seed: 0xFEED).map { $0 * 0.9 }
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("conv_ir_\(format).raw").path
    try Data(Self.encode(taps, format: format)).write(to: URL(fileURLWithPath: path))
    try compareConfig(
      #"{"type":"Conv","parameters":{"type":"Raw","filename":\#(try jsonString(path)),"format":"\#(format)"}}"#,
      label: "conv-raw-\(format)", tolerance: 1e-12)
  }

  @Test(arguments: ["S16_LE", "F32_LE", "TEXT"])
  func Convolution_RawFile_SkipAndRead(format: String) throws {
    let taps = randomTaps(400, seed: 0xBEEF).map { $0 * 0.9 }
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("conv_ir_window_\(format).raw").path
    try Data(Self.encode(taps, format: format)).write(to: URL(fileURLWithPath: path))
    // Bytes for binary formats, lines for text.
    let (skip, read) = format == "TEXT" ? (25, 200) : (format == "S16_LE" ? (50, 400) : (100, 800))
    try compareConfig(
      #"{"type":"Conv","parameters":{"type":"Raw","filename":\#(try jsonString(path)),"format":"\#(format)","skip_bytes_lines":\#(skip),"read_bytes_lines":\#(read)}}"#,
      label: "conv-window-\(format)", tolerance: 1e-12)
  }

  /// A canonical WAV file of `channels` interleaved channels.
  private static func wav(
    _ channels: [[Double]], format: UInt16, bits: Int, sampleRate: Int = 48000
  ) -> [UInt8] {
    let frames = channels[0].count
    let width = bits / 8
    var data: [UInt8] = []
    for t in 0..<frames {
      for ch in channels {
        let x = ch[t]
        if format == 3 {
          data += bits == 32 ? bytes(UInt64(Float(x).bitPattern), 4) : bytes(x.bitPattern, 8)
        } else {
          let full = Double(Int64(1) << (bits - 1))
          let v = Int64((x * full).rounded()).clamped(to: -Int64(full)...Int64(full) - 1)
          data += bytes(UInt64(bitPattern: v), width)
        }
      }
    }
    let blockAlign = channels.count * width
    var fmt: [UInt8] = bytes(UInt64(format), 2) + bytes(UInt64(channels.count), 2)
    fmt += bytes(UInt64(sampleRate), 4) + bytes(UInt64(sampleRate * blockAlign), 4)
    fmt += bytes(UInt64(blockAlign), 2) + bytes(UInt64(bits), 2)
    var body: [UInt8] = Array("WAVE".utf8)
    body += Array("fmt ".utf8) + bytes(UInt64(fmt.count), 4) + fmt
    body += Array("data".utf8) + bytes(UInt64(data.count), 4) + data
    return Array("RIFF".utf8) + bytes(UInt64(body.count), 4) + body
  }

  static let wavFormats: [(String, UInt16, Int, Int)] = [
    ("pcm16-ch1", 1, 16, 1),
    ("pcm24-ch0", 1, 24, 0),
    ("pcm32-ch1", 1, 32, 1),
    ("float32-ch0", 3, 32, 0),
    ("float64-ch1", 3, 64, 1),
  ]

  @Test(arguments: wavFormats)
  func Convolution_WavFile(label: String, format: UInt16, bits: Int, channel: Int) throws {
    let left = randomTaps(256, seed: 0xA11CE).map { $0 * 0.9 }
    let right = randomTaps(256, seed: 0xB0B).map { $0 * 0.9 }
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("conv_ir_\(label).wav").path
    try Data(Self.wav([left, right], format: format, bits: bits))
      .write(to: URL(fileURLWithPath: path))
    try compareConfig(
      #"{"type":"Conv","parameters":{"type":"Wav","filename":\#(try jsonString(path)),"channel":\#(channel)}}"#,
      label: "conv-wav-\(label)", tolerance: 1e-12)
  }
}

extension Comparable {
  fileprivate func clamped(to range: ClosedRange<Self>) -> Self {
    min(max(self, range.lowerBound), range.upperBound)
  }
}
