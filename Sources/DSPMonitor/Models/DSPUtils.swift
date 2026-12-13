import Foundation

/// Normalize a dB value (-60..0) to 0..1 range for meter/spectrum display.
func normalizedDB(_ db: Float) -> Double {
  max(0, min(1, (Double(db) + 60) / 60))
}

/// Format a sample rate with thousands separator (e.g. "48,000 Hz").
func formatRate(_ rate: Int) -> String {
  rate.formatted(.number) + " Hz"
}

extension BinaryFloatingPoint {
  /// Fixed-point text such as `"3.5"` or `"+3.50"`, a memory-safe replacement
  /// for `String(format: "%.1f")` / `"%+.2f"`. Always uses `.` as the decimal
  /// separator and never groups thousands, so it is also safe for export.
  func fixed(_ digits: Int, sign: Bool = false) -> String {
    Double(self).formatted(
      .number
        .locale(Locale(identifier: "en_US_POSIX"))
        .precision(.fractionLength(digits))
        .grouping(.never)
        .sign(strategy: sign ? .always() : .automatic))
  }
}
