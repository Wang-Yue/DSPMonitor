// ConvolutionImportService - Turn impulse response files into a convolution preset

import DSPConfig
import DSPFilters
import Foundation

@MainActor
final class ConvolutionImportService {
  static let shared = ConvolutionImportService()

  private init() {}

  struct ImportItem: Identifiable, Equatable {
    let id: UUID
    var fileURL: URL
    var sampleRate: Int
    var format: String  // one of `formats`
    var channel: Int  // 0-based channel index, only used for WAV files

    init(fileURL: URL, sampleRate: Int, format: String, channel: Int = 0) {
      self.id = UUID()
      self.fileURL = fileURL
      self.sampleRate = sampleRate
      self.format = format
      self.channel = channel
    }
  }

  static let standardRates: [Int] = [
    5512, 8000, 11025, 16000, 22050, 32000, 44100, 48000, 64000, 88200, 96000, 176400, 192000,
    352800, 384000, 705600, 768000,
  ]

  /// Supported formats for UI picker.
  nonisolated static let formats = ["WAV", "FLOAT64", "FLOAT32", "S16_LE", "S32_LE", "TEXT"]

  /// The engine's parameters for reading `item`.
  nonisolated static func parameters(for item: ImportItem) -> ConvParameters {
    let path = item.fileURL.path
    switch item.format {
    case "WAV": return ConvParameters(type: .wav, filename: path, channel: item.channel)
    case "FLOAT64": return ConvParameters(type: .raw, filename: path, format: "F64_LE")
    case "FLOAT32": return ConvParameters(type: .raw, filename: path, format: "F32_LE")
    default: return ConvParameters(type: .raw, filename: path, format: item.format)
    }
  }

  /// Infer sample rate and format from a file URL.
  func inferMetadata(for url: URL) -> (sampleRate: Int, format: String) {
    let filename = url.lastPathComponent.lowercased()
    var inferredRate = 48000
    var inferredFormat = "FLOAT64"

    // 1. Detect format by extension
    if filename.hasSuffix(".wav") {
      inferredFormat = "WAV"
      // Read the sample rate from the WAV header.
      if let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count > 28 {
        let b = [UInt8](data.prefix(28))
        let rate = UInt32(b[24]) | UInt32(b[25]) << 8 | UInt32(b[26]) << 16 | UInt32(b[27]) << 24
        if rate >= 8000 && rate <= 384000 {
          inferredRate = Int(rate)
        }
      }
    } else if filename.hasSuffix(".txt") {
      inferredFormat = "TEXT"
    } else if filename.hasSuffix(".f32") || filename.contains("float32") || filename.contains("f32")
    {
      inferredFormat = "FLOAT32"
    } else if filename.hasSuffix(".f64") || filename.contains("float64") || filename.contains("f64")
    {
      inferredFormat = "FLOAT64"
    }

    // 2. Infer rate from filename if not already populated from WAV header
    if inferredFormat != "WAV" {
      let rates = Self.standardRates.sorted(by: >)
      for rate in rates {
        if filename.contains("\(rate)") || filename.contains("\(rate / 1000)k")
          || filename.contains("\(Double(rate) / 1000.0)k")
        {
          inferredRate = rate
          break
        }
      }
    }

    return (inferredRate, inferredFormat)
  }

  /// Loads the specified files, standardizes them, stores them under `~/Library/Application Support/DSPMonitor/IRs/`,
  /// and registers a new `ConvolutionPreset` in the `PipelineStore`.
  func importPreset(
    name: String,
    kindLabel: String,
    items: [ImportItem],
    pipeline: PipelineStore
  ) throws -> ConvolutionPreset {
    guard !items.isEmpty else {
      throw NSError(
        domain: "ConvolutionImportService", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "No files selected for import."])
    }

    let fm = FileManager.default
    let appSupport = try fm.url(
      for: .applicationSupportDirectory, in: .userDomainMask,
      appropriateFor: nil, create: true)
    let dir =
      appSupport
      .appendingPathComponent("DSPMonitor", isDirectory: true)
      .appendingPathComponent("IRs", isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)

    let presetID = UUID()
    var irPaths: [Int: String] = [:]
    var firstTapCount = 0

    for item in items {
      // 1. Load time-domain coefficients (checked: non-empty, all finite).
      let coeffs = try ImpulseResponse.coefficients(Self.parameters(for: item))

      if firstTapCount == 0 {
        firstTapCount = coeffs.count
      }

      // 2. Save standard double-precision little-endian raw floats (.f64) to the persistent directory
      let destURL = dir.appendingPathComponent(
        "Imported-\(presetID.uuidString.prefix(8))-\(item.sampleRate).f64")
      try Data(Self.float64LittleEndian(coeffs)).write(to: destURL, options: [.atomic])

      irPaths[item.sampleRate] = destURL.path
    }

    // 3. Create preset and add to pipeline
    let preset = ConvolutionPreset(
      name: name.trimmingCharacters(in: .whitespacesAndNewlines),
      irPaths: irPaths,
      taps: firstTapCount,
      kindLabel: kindLabel.trimmingCharacters(in: .whitespacesAndNewlines)
    )

    pipeline.addConvolutionPreset(preset)
    return preset
  }

  /// `values` as `F64_LE` bytes.
  nonisolated static func float64LittleEndian(_ values: [Double]) -> [UInt8] {
    var bytes: [UInt8] = []
    bytes.reserveCapacity(values.count * 8)
    for value in values {
      let bits = value.bitPattern
      for shift in stride(from: 0, to: 64, by: 8) { bytes.append(UInt8(truncatingIfNeeded: bits >> shift)) }
    }
    return bytes
  }
}
