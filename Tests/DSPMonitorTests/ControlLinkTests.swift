// The app's end of the shared block, as the macOS app uses it.

import Foundation
import Testing

@testable import DSPAudio
@testable import DSPConfig
@testable import DSPEngine
@testable import DSPShared

private func chunk(_ values: [[Sample]]) -> AudioChunk {
  var chunk = AudioChunk(frames: values[0].count, channels: values.count)
  for (ch, samples) in values.enumerated() {
    chunk.withMutableChannel(ch) { out in
      for (i, x) in samples.enumerated() { out[i] = x }
    }
  }
  return chunk
}

private func running(_ shared: SharedState, rate: Int = 48000, channels: Int = 2) {
  shared.publish(
    SharedState.Status(
      state: .running, format: StreamFormat(sampleRate: rate, channels: channels), chunkSize: 1024,
      device: "Test"))
}

@Suite struct ControlLinkTests {
  @Test func readsStatusAndTheLinkedMainFader() {
    let shared = SharedState.inMemory()
    let link = ControlLink(shared)
    #expect(link.state == .inactive)
    #expect(link.format == nil)
    running(shared)
    #expect(link.state == .running)
    #expect(link.format == StreamFormat(sampleRate: 48000, channels: 2))

    link.setFader(.aux1, volume: -6)
    link.setFader(.aux1, mute: true)
    #expect(link.fader(.aux1) == SharedState.FaderLevel(volume: -6, mute: true))

    #expect(link.linkedMain == nil)
    var main = MainFaderLink(params: ProcessingParameters(), shared: shared)
    main.sync(follows: true, system: SystemVolume(volume: -20, muted: true))
    #expect(link.linkedMain == SystemVolume(volume: -20, muted: true))
  }

  @Test func measuresLevelsSinceTheLastCall() throws {
    let shared = SharedState.inMemory()
    let link = ControlLink(shared)
    running(shared)
    shared.publishCapture(chunk([[0.5, -0.5, 0.5, -0.5], [0, 0, 0, 0]]))
    shared.publishPlayback(chunk([[1, 1, 1, 1], [0.1, 0, 0, 0]]))
    let first = link.levels()
    #expect(abs(first.capture_peak[0] - Float(20 * log10(0.5))) < 1e-4)
    #expect(abs(first.capture_rms[0] - Float(20 * log10(0.5))) < 1e-4)
    #expect(first.capture_peak[1] == -.infinity)
    #expect(abs(first.playback_peak[0]) < 1e-4)
    #expect(abs(first.playback_peak[1] + 20) < 1e-3)

    // Nothing new while running: the same levels again.
    #expect(link.levels() == first)

    // Not running: silence.
    shared.publish(SharedState.Status(state: .paused, format: nil, chunkSize: 0, device: ""))
    #expect(link.levels().capture_peak.allSatisfy { $0 == -.infinity })
  }

  @Test func computesTheSpectrumAndSamples() throws {
    let shared = SharedState.inMemory()
    let link = ControlLink(shared)
    #expect(throws: AudioBackendError.self) {
      try link.spectrum(isCapture: false, channel: nil, minFreq: 20, maxFreq: 20000, bins: 64)
    }
    running(shared, channels: 1)
    let rate = 48000.0
    let tone = (0..<16384).map { Sample(sin(2 * Double.pi * 1000 * Double($0) / rate)) }
    for start in stride(from: 0, to: tone.count, by: 4096) {
      shared.publishPlayback(chunk([Array(tone[start..<start + 4096])]))
    }
    let spectrum = try link.spectrum(
      isCapture: false, channel: nil, minFreq: 20, maxFreq: 20000, bins: 64)
    let loudest = spectrum.magnitudes.indices.max { spectrum.magnitudes[$0] < spectrum.magnitudes[$1] }!
    #expect(abs(spectrum.frequencies[loudest] - 1000) < 150)
    #expect(abs(spectrum.magnitudes[loudest]) < 1.5)

    let samples = try link.samples(isCapture: false, frames: 4)
    #expect(samples.channels.count == 1)
    #expect(samples.channels[0] == tone.suffix(4).map(Float.init))
  }
}
