// One-shot FFT-domain convolution of a captured sweep with the
// Farina inverse filter, producing the system's impulse response.
//
// The math is "convolution" but the operational name is
// "deconvolution" because that's what it does to the sweep — given
// `y(t) = x(t) ⊛ h(t)` (capture = sweep ⊛ system IR) and the matched
// inverse `f(t)` such that `x(t) ⊛ f(t) ≈ δ(t - T)`, computing
// `y(t) ⊛ f(t)` yields `h(t - T)`. The resulting peak appears around
// sample `T · sampleRate − 1` (where `T` is the sweep duration);
// `centeredOnPeak()` slides `zeroIndex` onto it for downstream
// analysis.
//
// This is a single-pass batch op, not a streaming filter — the
// captured signal is finite, so we transform once at the full
// `M = capture + inverse − 1` length (rounded up to the next even
// number for `RealFFT`). Streaming overlap-save isn't needed.

import DSPFFT
import Foundation

public enum SweepDeconvolver {

  /// Convolve `captured` with `inverseFilter` via FFT, returning the
  /// raw IR samples of length `captured.count + inverseFilter.count − 1`.
  ///
  /// For the typical sweep workflow, prefer `deconvolve(captured:
  /// f1:f2:durationSeconds:sampleRate:)` which builds the matched
  /// inverse and returns a properly-centred `MeasuredImpulseResponse`.
  public static func convolve(
    _ captured: [Double],
    with inverseFilter: [Double]
  ) -> [Double] {
    precondition(!captured.isEmpty, "SweepDeconvolver: captured must be non-empty")
    precondition(!inverseFilter.isEmpty, "SweepDeconvolver: inverseFilter must be non-empty")

    let m = captured.count + inverseFilter.count - 1
    func nextPowerOfTwo(_ val: Int) -> Int {
      var p = 16
      while p < val { p *= 2 }
      return p
    }
    let n = nextPowerOfTwo(max(16, m))
    let bins = n / 2 + 1
    guard let fft = try? RealFFT<Double>(length: n) else { return [] }

    var aPadded = [Double](repeating: 0, count: n)
    var bPadded = [Double](repeating: 0, count: n)
    var outBuf = [Double](repeating: 0, count: n)
    var aRe = [Double](repeating: 0, count: bins)
    var aIm = [Double](repeating: 0, count: bins)
    var bRe = [Double](repeating: 0, count: bins)
    var bIm = [Double](repeating: 0, count: bins)
    var cRe = [Double](repeating: 0, count: bins)
    var cIm = [Double](repeating: 0, count: bins)

    aPadded.replaceSubrange(0..<captured.count, with: captured)
    bPadded.replaceSubrange(0..<inverseFilter.count, with: inverseFilter)

    fft.forward(realIn: aPadded, specRe: &aRe, specIm: &aIm)
    fft.forward(realIn: bPadded, specRe: &bRe, specIm: &bIm)

    for k in 0..<bins {
      cRe[k] = aRe[k] * bRe[k] - aIm[k] * bIm[k]
      cIm[k] = aRe[k] * bIm[k] + aIm[k] * bRe[k]
    }

    fft.inverse(specRe: cRe, specIm: cIm, realOut: &outBuf)

    let invN = 1.0 / Double(n)
    return outBuf[0..<m].map { $0 * invN }
  }

  /// Build the matched Farina inverse for `(f1, f2, durationSeconds)`,
  /// convolve `captured` with it, and return the IR with `zeroIndex`
  /// centred on the located peak.
  ///
  /// `captured` is expected to be the recording of the sweep played
  /// through the system under test (mic + room + DAC + speaker, in
  /// the room-correction case). It must be at least `T · sampleRate`
  /// samples long; trailing silence on the capture side is fine and
  /// becomes IR tail.
  public static func deconvolve(
    captured: [Double],
    f1: Double,
    f2: Double,
    durationSeconds: Double,
    sampleRate: Int
  ) -> MeasuredImpulseResponse {
    let inverse = SweepGenerator.inverseFilter(
      f1: f1, f2: f2, durationSeconds: durationSeconds, sampleRate: sampleRate)
    let raw = convolve(captured, with: inverse)
    return MeasuredImpulseResponse(samples: raw, sampleRate: sampleRate).centeredOnPeak()
  }
}
