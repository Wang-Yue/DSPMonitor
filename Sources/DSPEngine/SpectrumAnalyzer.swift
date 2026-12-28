// Log-binned magnitude spectrum of the recent signal:
//
//   1. FFT length: the next power of two of `ceil(samplerate / minFreq)`,
//      capped at the history capacity.
//   2. The latest `n` frames (one channel, or the average of all), Hann
//      window, forward FFT.
//   3. Magnitude scaled by `2 / sum(window)` (DC and Nyquist by half of
//      that), in dBFS.
//   4. `nBins` log-spaced centres from `minFreq` to `maxFreq`; each bin is
//      the maximum dB over the FFT bins in `[centre / √r, centre · √r]`
//      (the first starts at `minFreq`, the last ends at `maxFreq`), or the
//      nearest FFT bin if that range is empty.
//
// Runs on the control side (the engine actor, or an app reading the shared
// block), never on the IO thread.

import DSPAudio
import DSPConfig
import DSPFFT
import Foundation

public final class SpectrumAnalyzer {
  private struct Plan: Equatable {
    var minFreq: Double
    var maxFreq: Double
    var bins: Int
    var sampleRate: Int
    var fftLength: Int
  }

  private var fftLength = 0
  private var fft: RealFFT<Float>?
  private var window: [Float] = []
  private var windowSum: Float = 0
  private var windowed: [Float] = []
  private var real: [Float] = []
  private var imaginary: [Float] = []
  private var db: [Float] = []

  private var plan: Plan?
  private var frequencies: [Float] = []
  private var ranges: [(low: Int, high: Int, nearest: Int)] = []

  public init() {}

  static func fftLength(minFreq: Double, sampleRate: Int, capacity: Int) -> Int {
    let length = max(Int(ceil(Double(sampleRate) / minFreq)), 1)
    var p = 1
    while p < length { p <<= 1 }
    return min(p, capacity)
  }

  func compute(
    history: HistoryRing, channel: Int?, minFreq: Double, maxFreq: Double, bins: Int,
    sampleRate: Int
  ) throws -> Spectrum {
    try compute(
      channels: history.channels, capacity: history.capacity, channel: channel,
      minFreq: minFreq, maxFreq: maxFreq, bins: bins, sampleRate: sampleRate
    ) { history.latestMono($0, channel: channel) }
  }

  /// The spectrum of a signal with `channels` channels, of which `latest`
  /// returns the most recent `n` frames (of `channel`, or the average of
  /// all), or nil if it has fewer. `capacity` caps the FFT length and must
  /// be a power of two.
  public func compute(
    channels: Int, capacity: Int, channel: Int?, minFreq: Double, maxFreq: Double, bins: Int,
    sampleRate: Int, latest: (Int) -> [Float]?
  ) throws -> Spectrum {
    guard sampleRate > 0, bins >= 2, minFreq > 0, maxFreq > minFreq,
      minFreq < Double(sampleRate)
    else {
      throw AudioBackendError.spectrumCompute(message: "invalid spectrum parameters")
    }
    if let channel, channel >= channels || channel < 0 {
      throw AudioBackendError.spectrumCompute(message: "channel \(channel) out of range")
    }
    let n = Self.fftLength(minFreq: minFreq, sampleRate: sampleRate, capacity: capacity)
    try configure(length: n)
    guard let samples = latest(n), samples.count == n, fft != nil else {
      throw AudioBackendError.bufferEmpty
    }

    for i in 0..<n { windowed[i] = Float(samples[i]) * window[i] }
    var realSpan = real.mutableSpan
    var imaginarySpan = imaginary.mutableSpan
    fft?.forward(windowed.span, real: &realSpan, imag: &imaginarySpan)

    let half = n / 2
    let scale = 2 / windowSum
    for k in 0...half {
      var magnitude = scale * (real[k] * real[k] + imaginary[k] * imaginary[k]).squareRoot()
      if k == 0 || k == half { magnitude *= 0.5 }
      db[k] = 20 * log10(magnitude)
    }

    preparePlan(
      Plan(
        minFreq: minFreq, maxFreq: maxFreq, bins: bins, sampleRate: sampleRate,
        fftLength: n))

    var out = [Float](repeating: 0, count: bins)
    for i in 0..<bins {
      let range = ranges[i]
      out[i] =
        range.low <= range.high
        ? db[range.low...range.high].max() ?? db[range.nearest]
        : db[range.nearest]
    }
    return Spectrum(frequencies: frequencies, magnitudes: out)
  }

  private func configure(length n: Int) throws {
    guard n != fftLength else { return }
    guard let setup = try? RealFFT<Float>(length: n) else {
      throw AudioBackendError.spectrumCompute(message: "unsupported FFT length \(n)")
    }
    fft = setup
    fftLength = n
    // Symmetric Hann window, computed and summed in double precision so
    // long windows keep their accuracy; the transform itself runs in single
    // precision, which is plenty for display.
    var sum = 0.0
    window = (0..<n).map { i in
      let w = n > 1 ? 0.5 * (1 - cos(2 * Double.pi * Double(i) / Double(n - 1))) : 1
      sum += w
      return Float(w)
    }
    windowSum = Float(sum)
    windowed = [Float](repeating: 0, count: n)
    real = [Float](repeating: 0, count: n / 2 + 1)
    imaginary = real
    db = [Float](repeating: 0, count: n / 2 + 1)
  }

  private func preparePlan(_ next: Plan) {
    guard next != plan else { return }
    plan = next
    let ratio = pow(next.maxFreq / next.minFreq, 1 / Double(next.bins - 1))
    let sqrtRatio = ratio.squareRoot()
    let resolution = Double(next.sampleRate) / Double(next.fftLength)
    let half = next.fftLength / 2
    func clamp(_ value: Double) -> Int { Int(min(max(value, 0), Double(half))) }

    frequencies = []
    ranges = []
    for i in 0..<next.bins {
      let centre = next.minFreq * pow(ratio, Double(i))
      let low = i == 0 ? next.minFreq : centre / sqrtRatio
      let high = i == next.bins - 1 ? next.maxFreq : centre * sqrtRatio
      frequencies.append(Float(centre))
      ranges.append(
        (
          clamp(floor(low / resolution)), clamp(ceil(high / resolution)),
          clamp((centre / resolution).rounded())
        ))
    }
  }
}
