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
public typealias PrcFmt = Double

extension PrcFmt {
  /// Convert dB to linear gain.
  @inlinable
  public static func fromDB(_ db: PrcFmt) -> PrcFmt {
    pow(10.0, db / 20.0)
  }

  /// Convert linear gain to dB. Returns -1000.0 for zero/negative input (matches Rust sentinel).
  @inlinable
  public static func toDB(_ linear: PrcFmt) -> PrcFmt {
    if linear <= 0 { return -1000.0 }
    return 20.0 * log10(linear)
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
  public static func scalarMultiply(_ buffer: inout MutableSpan<PrcFmt>, by scalar: PrcFmt) {
    for i in buffer.indices { buffer[i] *= scalar }
  }

  /// `buffer[i] = 0`.
  @inlinable @inline(__always)
  public static func clear(_ buffer: inout MutableSpan<PrcFmt>) {
    buffer.update(repeating: 0)
  }

  /// `accumulator[i] += a[i]`. Both spans must have the same length.
  @inlinable @inline(__always)
  public static func add(_ a: Span<PrcFmt>, to accumulator: inout MutableSpan<PrcFmt>) {
    precondition(a.count == accumulator.count)
    for i in a.indices { accumulator[i] += a[i] }
  }

  /// `accumulator[i] += a[i] * scalar`. Both spans must have the same length.
  @inlinable @inline(__always)
  public static func multiplyAdd(
    _ a: Span<PrcFmt>, _ scalar: PrcFmt, to accumulator: inout MutableSpan<PrcFmt>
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
  public static func peakAbsolute(_ buffer: Span<PrcFmt>) -> PrcFmt {
    var peak: UInt64 = 0
    for i in buffer.indices {
      peak = max(peak, buffer[i].bitPattern & 0x7FFF_FFFF_FFFF_FFFF)
    }
    return PrcFmt(bitPattern: peak)
  }
}
