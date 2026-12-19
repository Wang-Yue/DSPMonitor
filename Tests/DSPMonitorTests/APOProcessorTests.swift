// The Windows APO's processing core, which is free of COM.

import Foundation
import Testing

@testable import DSPConfig
@testable import DSPPipeline
@testable import DSPShared
@testable import DSPWindowsAPO

private let stereo = StreamFormat(sampleRate: 48000, channels: 2)

private func configJson(gain: Double, chunksize: Int = 1024) throws -> String {
  let config = DSPConfiguration(
    device: DeviceSettings(chunksize: chunksize),
    filters: ["g": .gain(GainParameters(gain: gain))],
    pipeline: [PipelineStep(type: .filter, names: ["g"])])
  return String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
}

/// Run `processor` over `samples` in place; returns whether it processed.
private func process(
  _ processor: APOProcessor, _ samples: inout [Float], frames: Int, silent: Bool = false
) -> Bool {
  var span = samples.mutableSpan
  return processor.process(&span, frames: frames, silent: silent)
}

@Suite struct APOProcessorTests {
  @Test func passesAudioThroughUntilConfigured() throws {
    let processor = try APOProcessor(format: stereo, maxFrames: 8)
    var samples: [Float] = [0.25, -0.5, 0.75, -1.0]
    #expect(process(processor, &samples, frames: 2))
    #expect(samples == [0.25, -0.5, 0.75, -1.0])
  }

  @Test func appliesAConfigurationAtTheNextCall() throws {
    let processor = try APOProcessor(format: stereo, maxFrames: 8)
    #expect(try processor.apply(configJson: configJson(gain: -6.0206)) == .applied)
    var samples: [Float] = [1, -1, 0.5, -0.5]
    #expect(process(processor, &samples, frames: 2))
    for (got, want) in zip(samples, [0.5, -0.5, 0.25, -0.25] as [Float]) {
      #expect(abs(got - want) < 1e-4)
    }
  }

  @Test func handlesShorterCallsThanTheMaximum() throws {
    let processor = try APOProcessor(format: stereo, maxFrames: 480)
    try processor.apply(configJson: configJson(gain: -6.0206))
    for frames in [480, 441, 1, 0, 480] {
      var samples = [Float](repeating: 0.8, count: frames * 2 + 2)
      #expect(process(processor, &samples, frames: frames))
      #expect(samples.prefix(frames * 2).allSatisfy { abs($0 - 0.4) < 1e-4 })
      // Samples past the call's frames are left alone.
      #expect(samples.suffix(2) == [0.8, 0.8])
    }
  }

  @Test func silentInputIsProcessedAsZeros() throws {
    let processor = try APOProcessor(format: stereo, maxFrames: 4)
    var samples: [Float] = [9, 9, 9, 9]
    #expect(process(processor, &samples, frames: 2, silent: true))
    #expect(samples == [0, 0, 0, 0])
  }

  @Test func rejectsOversizedCalls() throws {
    let processor = try APOProcessor(format: stereo, maxFrames: 4)
    var long = [Float](repeating: 1, count: 10)
    #expect(!process(processor, &long, frames: 5))
    var short = [Float](repeating: 1, count: 3)
    #expect(!process(processor, &short, frames: 2))
    #expect(long.allSatisfy { $0 == 1 } && short.allSatisfy { $0 == 1 })
  }

  @Test func sameTextIsNotRebuilt() throws {
    let processor = try APOProcessor(format: stereo, maxFrames: 8)
    let json = try configJson(gain: -3)
    #expect(try processor.apply(configJson: json) == .applied)
    #expect(try processor.apply(configJson: json) == .unchanged)
  }

  @Test func invalidConfigurationKeepsTheRunningOne() throws {
    let processor = try APOProcessor(format: stereo, maxFrames: 8)
    try processor.apply(configJson: configJson(gain: -6.0206))
    #expect(throws: (any Error).self) { try processor.apply(configJson: "{ not json") }
    // A mixer to a different channel count cannot run in place.
    let mono = """
      {"device": {}, "mixers": {"m": {"channels": {"in": 2, "out": 1},
        "mapping": [{"dest": 0, "sources": [{"channel": 0}]}]}},
       "pipeline": [{"type": "Mixer", "name": "m"}]}
      """
    #expect(throws: (any Error).self) { try processor.apply(configJson: mono) }
    var samples: [Float] = [1, 1]
    #expect(process(processor, &samples, frames: 1))
    #expect(abs(samples[0] - 0.5) < 1e-4)
  }

  @Test func chunkSizeInTheConfigurationIsIgnored() throws {
    let processor = try APOProcessor(format: stereo, maxFrames: 480)
    try processor.apply(configJson: configJson(gain: 0, chunksize: 64))
    var samples = [Float](repeating: 0.5, count: 960)
    #expect(process(processor, &samples, frames: 480))
    #expect(samples.allSatisfy { abs($0 - 0.5) < 1e-6 })
  }

  @Test func filterStateCarriesAcrossReloads() throws {
    // A delay holds samples across calls; a reload that kept no state would
    // drop the pending impulse.
    let processor = try APOProcessor(format: StreamFormat(sampleRate: 48000, channels: 1), maxFrames: 4)
    func delay(gain: Double) -> String {
      """
      {"device": {}, "filters": {
        "d": {"type": "Delay", "parameters": {"delay": 6, "delay_unit": "samples"}},
        "g": {"type": "Gain", "parameters": {"gain": \(gain)}}},
       "pipeline": [{"type": "Filter", "names": ["d", "g"]}]}
      """
    }
    try processor.apply(configJson: delay(gain: 0))
    var first: [Float] = [1, 0, 0, 0]
    #expect(process(processor, &first, frames: 4))
    #expect(first == [0, 0, 0, 0])
    try processor.apply(configJson: delay(gain: -6.0206))
    var second: [Float] = [0, 0, 0, 0]
    #expect(process(processor, &second, frames: 4))
    #expect(abs(second[2] - 0.5) < 1e-4, "\(first) \(second)")
  }
}

/// The main fader following the endpoint volume, as the APO's housekeeping
/// feeds it from volume notifications.
@Suite struct APOSystemVolumeTests {
  private func followingJson(_ follow: Bool) throws -> String {
    let config = DSPConfiguration(device: DeviceSettings(chunksize: 64, followSystemVolume: follow))
    return String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
  }

  private func level(_ shared: SharedState) -> SystemVolume {
    let fader = shared.fader(.main)
    return SystemVolume(volume: Double(fader.volume), muted: fader.mute)
  }

  @Test func mainFaderFollowsTheEndpointVolume() throws {
    let shared = SharedState.inMemory()
    let processor = try APOProcessor(format: stereo, maxFrames: 64, shared: shared)
    try processor.apply(configJson: followingJson(true))

    processor.syncSystemVolume(SystemVolume(volume: -20, muted: false))
    #expect(processor.isMainLinked)
    #expect(shared.isMainLinked)
    #expect(level(shared) == SystemVolume(volume: -20, muted: false))

    // The app's own write is overridden on the next tick.
    shared.setFader(.main, SharedState.FaderLevel(volume: -5, mute: true))
    processor.syncSystemVolume(SystemVolume(volume: -20, muted: false))
    #expect(level(shared) == SystemVolume(volume: -20, muted: false))

    // The endpoint applies the level: the audio passes at unity.
    var samples = [Float](repeating: 0.5, count: 128)
    for _ in 0..<4 { #expect(process(processor, &samples, frames: 64)) }
    #expect(samples.allSatisfy { abs($0 - 0.5) < 1e-4 })
  }

  @Test func unlinkingGivesTheFaderBackAtZero() throws {
    let shared = SharedState.inMemory()
    let processor = try APOProcessor(format: stereo, maxFrames: 64, shared: shared)
    try processor.apply(configJson: followingJson(true))
    processor.syncSystemVolume(SystemVolume(volume: -30, muted: true))
    #expect(shared.isMainLinked)

    try processor.apply(configJson: followingJson(false))
    processor.syncSystemVolume(SystemVolume(volume: -30, muted: true))
    #expect(!processor.isMainLinked)
    #expect(!shared.isMainLinked)
    #expect(level(shared) == SystemVolume(volume: 0, muted: false))
  }

  @Test func staysManualUntilTheVolumeIsKnown() throws {
    let shared = SharedState.inMemory()
    let processor = try APOProcessor(format: stereo, maxFrames: 64, shared: shared)
    try processor.apply(configJson: followingJson(true))
    shared.setFader(.main, SharedState.FaderLevel(volume: -6, mute: false))
    processor.syncSystemVolume(nil)
    #expect(!shared.isMainLinked)
    #expect(level(shared) == SystemVolume(volume: -6, muted: false))
  }

  @Test func unlockingUnlinks() throws {
    let shared = SharedState.inMemory()
    let processor = try APOProcessor(format: stereo, maxFrames: 64, shared: shared)
    try processor.apply(configJson: followingJson(true))
    processor.syncSystemVolume(SystemVolume(volume: -12, muted: false))
    processor.unlinkMain()
    #expect(!shared.isMainLinked)
    #expect(level(shared) == SystemVolume(volume: 0, muted: false))
  }
}
