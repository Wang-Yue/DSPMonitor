// Signal levels, sample history and spectrum.

import Foundation
import Testing

@testable import DSPAudio
@testable import DSPConfig
@testable import DSPEngine

private func sineChunk(
  frames: Int, channels: Int, amplitude: Double, freq: Double, rate: Double, start: Int = 0
) -> AudioChunk {
  var chunk = AudioChunk(frames: frames, channels: channels)
  for ch in 0..<channels {
    for t in 0..<frames {
      chunk[ch, t] = amplitude * sin(2 * .pi * freq * Double(start + t) / rate)
    }
  }
  return chunk
}

@Suite struct SignalLevelsTests {
  @Test func sineLevels() {
    let levels = SignalLevels(channels: 2)
    // 1 kHz at 48 kHz: 48 samples per period, 480 frames = 10 periods.
    levels.update(sineChunk(frames: 480, channels: 2, amplitude: 0.5, freq: 1000, rate: 48000))
    let db = levels.decibels()
    for ch in 0..<2 {
      #expect(abs(db.peak[ch] - Float(20 * log10(0.5))) < 0.01)
      #expect(abs(db.rms[ch] - Float(20 * log10(0.5 / 2.0.squareRoot()))) < 0.01)
    }
  }

  @Test func silenceReadsAsFloor() {
    let levels = SignalLevels(channels: 3)
    #expect(levels.decibels().rms == [-.infinity, -.infinity, -.infinity])
    levels.update(sineChunk(frames: 256, channels: 3, amplitude: 1, freq: 1000, rate: 48000))
    levels.clear()
    #expect(levels.decibels().peak == [-.infinity, -.infinity, -.infinity])
  }

  @Test func extraChunkChannelsAreIgnored() {
    let levels = SignalLevels(channels: 1)
    levels.update(sineChunk(frames: 256, channels: 2, amplitude: 1, freq: 1000, rate: 48000))
    #expect(levels.decibels().peak.count == 1)
  }
}

@Suite struct HistoryRingTests {
  private func ramp(_ start: Int, frames: Int, channels: Int) -> AudioChunk {
    var chunk = AudioChunk(frames: frames, channels: channels)
    for ch in 0..<channels {
      for t in 0..<frames { chunk[ch, t] = Sample(start + t) + Sample(ch) * 0.5 }
    }
    return chunk
  }

  @Test func returnsTheLatestFramesOldestFirst() {
    let ring = HistoryRing(channels: 2, maxWriteFrames: 64, capacity: 256)
    #expect(ring.latest(10).allSatisfy { $0.isEmpty })
    for i in 0..<10 { ring.write(ramp(i * 64, frames: 64, channels: 2)) }
    // 640 frames written into 256: the last 100 are 540..<640.
    let latest = ring.latest(100)
    #expect(latest[0] == (540..<640).map(Float.init))
    #expect(latest[1] == (540..<640).map { Float($0) + 0.5 })
  }

  @Test func shortHistoryReturnsWhatThereIs() {
    let ring = HistoryRing(channels: 1, maxWriteFrames: 64, capacity: 256)
    ring.write(ramp(0, frames: 30, channels: 1))
    #expect(ring.latest(100)[0] == (0..<30).map(Float.init))
    #expect(ring.latestMono(100, channel: 0) == nil)
  }

  @Test func readsNeverReturnFramesAWriteMayOverwrite() {
    // Reading the whole capacity: the oldest `maxWriteFrames` may be under
    // an in-flight write, so they are dropped.
    let ring = HistoryRing(channels: 1, maxWriteFrames: 64, capacity: 256)
    for i in 0..<8 { ring.write(ramp(i * 64, frames: 64, channels: 1)) }
    let latest = ring.latest(256)[0]
    #expect(latest == (320..<512).map(Float.init))
  }

  @Test func silenceAndMono() {
    let ring = HistoryRing(channels: 2, maxWriteFrames: 64, capacity: 256)
    ring.write(ramp(0, frames: 64, channels: 2))
    ring.writeSilence(frames: 16)
    let mono = ring.latestMono(32, channel: nil)!
    #expect(Array(mono[0..<16]) == (48..<64).map { Float($0) + 0.25 })
    #expect(Array(mono[16...]) == Array(repeating: 0, count: 16))
    #expect(ring.latestMono(32, channel: 1)![0] == 48.5)
  }
}

@Suite struct SpectrumAnalyzerTests {
  private let rate = 48000

  private func history(freq: Double, amplitude: Double) -> HistoryRing {
    let ring = HistoryRing(channels: 2, maxWriteFrames: 1024)
    for i in 0..<16 {
      ring.write(
        sineChunk(
          frames: 1024, channels: 2, amplitude: amplitude, freq: freq, rate: Double(rate),
          start: i * 1024))
    }
    return ring
  }

  @Test func fftLength() {
    #expect(SpectrumAnalyzer.fftLength(minFreq: 20, sampleRate: 48000, capacity: 262_144) == 4096)
    #expect(SpectrumAnalyzer.fftLength(minFreq: 25, sampleRate: 44100, capacity: 262_144) == 2048)
    #expect(SpectrumAnalyzer.fftLength(minFreq: 0.01, sampleRate: 48000, capacity: 262_144) == 262_144)
  }

  @Test func binsAreLogSpaced() throws {
    let spectrum = try SpectrumAnalyzer().compute(
      history: history(freq: 1000, amplitude: 0.5), channel: nil, minFreq: 20, maxFreq: 20000,
      bins: 31, sampleRate: rate)
    #expect(spectrum.frequencies.count == 31)
    #expect(abs(spectrum.frequencies[0] - 20) < 1e-3)
    #expect(abs(spectrum.frequencies[30] - 20000) < 0.1)
    #expect(abs(spectrum.frequencies[15] - Float(20 * 1000.0.squareRoot())) < 0.1)
  }

  @Test func sineShowsUpAtItsAmplitude() throws {
    // A bin-centred sine: 48000 / 4096 * 85 ≈ 996 Hz.
    let freq = Double(rate) / 4096 * 85
    let analyzer = SpectrumAnalyzer()
    let spectrum = try analyzer.compute(
      history: history(freq: freq, amplitude: 0.5), channel: 0, minFreq: 20, maxFreq: 20000,
      bins: 200, sampleRate: rate)
    let peak = spectrum.magnitudes.indices.max { spectrum.magnitudes[$0] < spectrum.magnitudes[$1] }!
    #expect(abs(Double(spectrum.frequencies[peak]) - freq) / freq < 0.05)
    #expect(abs(spectrum.magnitudes[peak] - Float(20 * log10(0.5))) < 0.1)
    // Far from the tone, only Hann sidelobes remain.
    let far = spectrum.frequencies.indices.filter { spectrum.frequencies[$0] > 8000 }
    #expect(far.allSatisfy { spectrum.magnitudes[$0] < -80 })
  }

  @Test func rejectsBadParameters() {
    let ring = history(freq: 1000, amplitude: 0.5)
    #expect(throws: AudioBackendError.self) {
      try SpectrumAnalyzer().compute(
        history: ring, channel: nil, minFreq: 100, maxFreq: 50, bins: 10, sampleRate: rate)
    }
    #expect(throws: AudioBackendError.self) {
      try SpectrumAnalyzer().compute(
        history: ring, channel: 5, minFreq: 20, maxFreq: 20000, bins: 10, sampleRate: rate)
    }
  }

  @Test func emptyHistoryIsBufferEmpty() {
    let ring = HistoryRing(channels: 1, maxWriteFrames: 1024)
    #expect(throws: AudioBackendError.self) {
      try SpectrumAnalyzer().compute(
        history: ring, channel: nil, minFreq: 20, maxFreq: 20000, bins: 10, sampleRate: rate)
    }
  }
}
