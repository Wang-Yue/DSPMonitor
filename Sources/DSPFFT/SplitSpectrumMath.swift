// Bin-by-bin products of split spectra (real parts, then imaginary parts),
// the layout both backends keep their native spectra in.
//
// A plain loop over split arrays vectorizes without shuffles, and measures
// faster than both an interleaved loop and vDSP's own complex multiply-add
// at the sizes convolution uses. The loops are written once, generically,
// and reach the engines through `SplitSpectrumMath`, whose Float and Double
// conformances inline them, so they always run as concrete code.

/// Where the parts of one split spectrum lie, in scalars from its start.
struct SplitLayout {
  /// Offset of the imaginary parts.
  var imag: Int
  /// Complex values per spectrum.
  var bins: Int
  /// Distance from one spectrum to the next.
  var stride: Int
  /// Whether bin 0 packs two real bins, DC in its real part and Nyquist in
  /// its imaginary part, rather than holding one complex value.
  var packed = false
}

protocol SplitSpectrumMath: FFTScalar {
  /// `z = x · y`, or `z += x · y` when `accumulate`.
  static func multiply(
    _ x: UnsafePointer<Self>, _ y: UnsafePointer<Self>, into z: UnsafeMutablePointer<Self>,
    _ layout: SplitLayout, accumulate: Bool)
  /// `z = Σ x[(newest − s) mod ring] · y[s]` for `s < terms`.
  static func multiplySum(
    ring x: UnsafePointer<Self>, count ring: Int, newest: Int, by y: UnsafePointer<Self>,
    terms: Int, into z: UnsafeMutablePointer<Self>, _ layout: SplitLayout)
}

/// The same on spans, which is what the engines call. The sizes are checked
/// once per call, so the loops themselves need no bounds checks.
extension SplitSpectrumMath {
  @inline(__always)
  static func multiply(
    _ x: Span<Self>, _ y: Span<Self>, into z: inout MutableSpan<Self>, _ layout: SplitLayout,
    accumulate: Bool
  ) {
    precondition(
      x.count >= layout.stride && y.count >= layout.stride && z.count >= layout.stride,
      "SplitSpectrumMath.multiply: spectrum too short")
    x.withUnsafeBufferPointer { x in
      y.withUnsafeBufferPointer { y in
        z.withUnsafeMutableBufferPointer { z in
          unsafe multiply(
            x.baseAddress!, y.baseAddress!, into: z.baseAddress!, layout, accumulate: accumulate)
        }
      }
    }
  }

  @inline(__always)
  static func multiplySum(
    ring x: Span<Self>, count ring: Int, newest: Int, by y: Span<Self>, terms: Int,
    into z: inout MutableSpan<Self>, _ layout: SplitLayout
  ) {
    precondition(
      newest >= 0 && newest < ring && x.count >= ring * layout.stride
        && y.count >= terms * layout.stride && z.count >= layout.stride,
      "SplitSpectrumMath.multiplySum: spectra too short")
    x.withUnsafeBufferPointer { x in
      y.withUnsafeBufferPointer { y in
        z.withUnsafeMutableBufferPointer { z in
          unsafe multiplySum(
            ring: x.baseAddress!, count: ring, newest: newest, by: y.baseAddress!, terms: terms,
            into: z.baseAddress!, layout)
        }
      }
    }
  }
}

extension Double: SplitSpectrumMath {
  static func multiply(
    _ x: UnsafePointer<Double>, _ y: UnsafePointer<Double>, into z: UnsafeMutablePointer<Double>,
    _ layout: SplitLayout, accumulate: Bool
  ) { unsafe splitMultiply(x, y, z, layout, accumulate: accumulate) }
  static func multiplySum(
    ring x: UnsafePointer<Double>, count ring: Int, newest: Int, by y: UnsafePointer<Double>,
    terms: Int, into z: UnsafeMutablePointer<Double>, _ layout: SplitLayout
  ) { unsafe splitMultiplySum(x, ring, newest, y, terms, z, layout) }
}

extension Float: SplitSpectrumMath {
  static func multiply(
    _ x: UnsafePointer<Float>, _ y: UnsafePointer<Float>, into z: UnsafeMutablePointer<Float>,
    _ layout: SplitLayout, accumulate: Bool
  ) { unsafe splitMultiply(x, y, z, layout, accumulate: accumulate) }
  static func multiplySum(
    ring x: UnsafePointer<Float>, count ring: Int, newest: Int, by y: UnsafePointer<Float>,
    terms: Int, into z: UnsafeMutablePointer<Float>, _ layout: SplitLayout
  ) { unsafe splitMultiplySum(x, ring, newest, y, terms, z, layout) }
}

@inline(__always)
private func splitMultiply<T: FFTScalar>(
  _ x: UnsafePointer<T>, _ y: UnsafePointer<T>, _ z: UnsafeMutablePointer<T>,
  _ layout: SplitLayout, accumulate: Bool
) {
  let (xr, xi) = unsafe (x, x + layout.imag)
  let (yr, yi) = unsafe (y, y + layout.imag)
  let (zr, zi) = unsafe (z, z + layout.imag)
  // Taken before the loop treats bin 0 as complex, and put back after it.
  // Done here, per spectrum, while its lines are in cache: a separate pass
  // over a ring of spectra costs as much again as the products themselves.
  let (dc, nyquist) = unsafe (xr[0] * yr[0], xi[0] * yi[0])
  let (zdc, znyquist) = unsafe accumulate ? (zr[0], zi[0]) : (0, 0)
  if accumulate {
    for k in 0..<layout.bins {
      let (a, b, c, d) = unsafe (xr[k], xi[k], yr[k], yi[k])
      unsafe zr[k] += a * c - b * d
      unsafe zi[k] += a * d + b * c
    }
  } else {
    for k in 0..<layout.bins {
      let (a, b, c, d) = unsafe (xr[k], xi[k], yr[k], yi[k])
      unsafe zr[k] = a * c - b * d
      unsafe zi[k] = a * d + b * c
    }
  }
  if layout.packed {
    unsafe zr[0] = zdc + dc
    unsafe zi[0] = znyquist + nyquist
  }
}

@inline(__always)
private func splitMultiplySum<T: FFTScalar>(
  _ x: UnsafePointer<T>, _ ring: Int, _ newest: Int, _ y: UnsafePointer<T>, _ terms: Int,
  _ z: UnsafeMutablePointer<T>, _ layout: SplitLayout
) {
  var h = newest
  for s in 0..<terms {
    unsafe splitMultiply(
      x + h * layout.stride, y + s * layout.stride, z, layout, accumulate: s > 0)
    h = h == 0 ? ring - 1 : h - 1
  }
}
