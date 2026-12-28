// Internal processing precision and the small set of vector helpers the
// filters and mixer need.
//
// Every helper works on `Span` / `MutableSpan`, so it is bounds-checked and
// memory safe. The loops are simple enough for the optimiser to vectorise.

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

/// Internal processing precision type. All audio math uses this type.
public typealias Sample = Double

extension Sample {
  /// Convert dB to linear gain.
  @inlinable
  public static func fromDB(_ db: Sample) -> Sample {
    pow(10.0, db / 20.0)
  }

  /// Convert linear gain to dB (`-.infinity` for zero, `NaN` for negative).
  @inlinable
  public static func toDB(_ linear: Sample) -> Sample {
    20.0 * log10(linear)
  }
}

/// Allocation-free sample operations, safe to call on the audio thread.
///
/// These are plain loops, not Accelerate calls: at small chunk sizes (128
/// frames) a vDSP call costs about as much as the work itself. In release
/// builds each loop compiles to NEON code with the bounds checks done once
/// before the loop, and `@inline(__always)` removes the call per channel.
public enum DSPOps {
  /// `buffer[i] *= scalar`.
  @inlinable @inline(__always)
  public static func scalarMultiply(_ buffer: inout MutableSpan<Sample>, by scalar: Sample) {
    for i in buffer.indices { buffer[i] *= scalar }
  }

  /// `buffer[i] = 0`.
  @inlinable @inline(__always)
  public static func clear(_ buffer: inout MutableSpan<Sample>) {
    buffer.update(repeating: 0)
  }

  /// `accumulator[i] += a[i]`. Both spans must have the same length.
  @inlinable @inline(__always)
  public static func add(_ a: Span<Sample>, to accumulator: inout MutableSpan<Sample>) {
    precondition(a.count == accumulator.count)
    for i in a.indices { accumulator[i] += a[i] }
  }

  /// `accumulator[i] += a[i] * scalar`. Both spans must have the same length.
  @inlinable @inline(__always)
  public static func multiplyAdd(
    _ a: Span<Sample>, _ scalar: Sample, to accumulator: inout MutableSpan<Sample>
  ) {
    precondition(a.count == accumulator.count)
    for i in a.indices { accumulator[i] = accumulator[i].addingProduct(a[i], scalar) }
  }

  /// Largest absolute sample value.
  ///
  /// Compares magnitudes as integers: with the sign bit cleared, the bit
  /// patterns of non-NaN doubles sort the same way as their values, and an
  /// integer max vectorizes where a floating-point max (which has to keep
  /// NaN ordering) does not. A NaN sample makes the result NaN.
  @inlinable @inline(__always)
  public static func peakAbsolute(_ buffer: Span<Sample>) -> Sample {
    var peak: UInt64 = 0
    for i in buffer.indices {
      peak = max(peak, buffer[i].bitPattern & 0x7FFF_FFFF_FFFF_FFFF)
    }
    return Sample(bitPattern: peak)
  }
}
