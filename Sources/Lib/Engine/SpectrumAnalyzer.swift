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
// Runs on the control side (the engine actor), never on the IO thread.

import Accelerate
import DSPAudio
import DSPConfig
import Foundation

final class SpectrumAnalyzer {
  private struct Plan: Equatable {
    var minFreq: Double
    var maxFreq: Double
    var bins: Int
    var sampleRate: Int
    var fftLength: Int
  }

  private var fftLength = 0
  private var dft: vDSP.DiscreteFourierTransform<Float>?
  private var window: [Float] = []
  private var windowSum: Double = 0
  private var imaginaryIn: [Float] = []
  private var real: [Float] = []
  private var imaginary: [Float] = []

  private var plan: Plan?
  private var frequencies: [Float] = []
  private var ranges: [(low: Int, high: Int, nearest: Int)] = []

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
    guard sampleRate > 0, bins >= 2, minFreq > 0, maxFreq > minFreq,
      minFreq < Double(sampleRate)
    else {
      throw AudioBackendError.spectrumCompute(message: "invalid spectrum parameters")
    }
    if let channel, channel >= history.channels || channel < 0 {
      throw AudioBackendError.spectrumCompute(message: "channel \(channel) out of range")
    }
    let n = Self.fftLength(minFreq: minFreq, sampleRate: sampleRate, capacity: history.capacity)
    try configure(length: n)
    guard let samples = history.latestMono(n, channel: channel), let dft else {
      throw AudioBackendError.bufferEmpty
    }

    let windowed = vDSP.multiply(samples, window)
    dft.transform(
      inputReal: windowed, inputImaginary: imaginaryIn,
      outputReal: &real, outputImaginary: &imaginary)

    let half = n / 2
    let scale = Float(2 / windowSum)
    var magnitudes = vDSP.hypot(real[0...half], imaginary[0...half])
    vDSP.multiply(scale, magnitudes, result: &magnitudes)
    magnitudes[0] *= 0.5
    magnitudes[half] *= 0.5
    let db = vDSP.amplitudeToDecibels(magnitudes, zeroReference: 1)

    preparePlan(
      Plan(
        minFreq: minFreq, maxFreq: maxFreq, bins: bins, sampleRate: sampleRate,
        fftLength: n))

    var out = [Float](repeating: 0, count: bins)
    for i in 0..<bins {
      let range = ranges[i]
      out[i] =
        range.low <= range.high
        ? vDSP.maximum(db[range.low...range.high])
        : db[range.nearest]
    }
    return Spectrum(frequencies: frequencies, magnitudes: out)
  }

  private func configure(length n: Int) throws {
    guard n != fftLength else { return }
    guard
      let setup = try? vDSP.DiscreteFourierTransform<Float>(
        previous: dft, count: n, direction: .forward, transformType: .complexComplex,
        ofType: Float.self)
    else {
      throw AudioBackendError.spectrumCompute(message: "unsupported FFT length \(n)")
    }
    dft = setup
    fftLength = n
    // Symmetric Hann window, summed in double precision so long windows
    // keep their accuracy.
    var sum = 0.0
    window = (0..<n).map { i in
      let w = n > 1 ? 0.5 * (1 - cos(2 * Double.pi * Double(i) / Double(n - 1))) : 1
      sum += w
      return Float(w)
    }
    windowSum = sum
    imaginaryIn = [Float](repeating: 0, count: n)
    real = [Float](repeating: 0, count: n)
    imaginary = [Float](repeating: 0, count: n)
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
