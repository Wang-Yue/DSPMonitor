// Aux faders: the Volume filter, loudness on a chosen fader, and live
// changes across pipeline rebuilds.

import Foundation
import Testing

@testable import DSPAudio
@testable import DSPConfig
@testable import DSPFilters
@testable import DSPPipeline

private let rate = 48000
private let frames = 480  // 10 ms
private let format = StreamFormat(sampleRate: rate, channels: 2)

private func config(_ filters: [String: FilterConfig], channels: Int = 2) -> DSPConfiguration {
  var config = DSPConfiguration(
    device: DeviceSettings(chunksize: frames))
  config.filters = filters
  config.pipeline = [PipelineStep(type: .filter, names: filters.keys.sorted())]
  return config
}

private func ones(channels: Int = 2) -> AudioChunk {
  var chunk = AudioChunk(frames: frames, channels: channels)
  for ch in 0..<channels {
    for t in 0..<frames { chunk[ch, t] = 1.0 }
  }
  return chunk
}

private func run(_ pipeline: inout Pipeline) throws -> AudioChunk {
  var output = AudioChunk(frames: frames, channels: pipeline.outputChannels)
  try pipeline.process(input: ones(channels: pipeline.inputChannels), into: &output)
  return output
}

private func volume(fader: Fader = .aux1, rampTime: Double = 0, limit: Double? = nil)
  -> FilterConfig
{
  .volume(VolumeParameters(rampTime: rampTime, limit: limit, fader: fader))
}

@Suite struct FaderConfigTests {
  @Test func faderCodingAcceptsNamesAndIndexes() throws {
    let decoder = JSONDecoder()
    #expect(try decoder.decode([Fader].self, from: Data(#"["Aux2", "main", 4]"#.utf8))
      == [.aux2, .main, .aux4])
    #expect(String(decoding: try JSONEncoder().encode(Fader.aux3), as: UTF8.self) == #""Aux3""#)
    #expect(throws: DecodingError.self) {
      try decoder.decode(Fader.self, from: Data(#""Aux9""#.utf8))
    }
  }

  @Test func volumeFilterRoundTripsAndDefaults() throws {
    let json = #"{"type": "Volume", "parameters": {"ramp_time": 200, "fader": "Aux3"}}"#
    let filter = try JSONDecoder().decode(FilterConfig.self, from: Data(json.utf8))
    #expect(filter == .volume(VolumeParameters(rampTime: 200, fader: .aux3)))
    let again = try JSONDecoder().decode(
      FilterConfig.self, from: try JSONEncoder().encode(filter))
    #expect(again == filter)

    let bare = try JSONDecoder().decode(FilterConfig.self, from: Data(#"{"type": "Volume"}"#.utf8))
    guard case .volume(let p) = bare else { Issue.record("not a volume filter"); return }
    #expect(p.resolvedFader == .aux1)
  }

  @Test func volumeFilterRejectsMainFaderAndBadRanges() {
    #expect(throws: ConfigError.self) { try volume(fader: .main).validate() }
    #expect(throws: ConfigError.self) { try volume(rampTime: -1).validate() }
    #expect(throws: ConfigError.self) { try volume(limit: 60).validate() }
    #expect(throws: Never.self) { try volume(fader: .aux4, rampTime: 0, limit: 0).validate() }
  }

  @Test func loudnessFaderDefaultsToMain() throws {
    let json = #"{"type": "Loudness", "parameters": {"fader": "Aux1"}}"#
    let filter = try JSONDecoder().decode(FilterConfig.self, from: Data(json.utf8))
    #expect(filter == .loudness(LoudnessParameters(fader: .aux1)))
    #expect(LoudnessParameters().fader == nil)
  }
}

@Suite struct FaderVolumeTests {
  @Test func appliesOnlyItsOwnFader() throws {
    let params = ProcessingParameters()
    params.fader(.aux1).targetVolume = -6
    params.fader(.aux2).targetVolume = -20
    var pipeline = try Pipeline(
      config: config(["v": volume(fader: .aux1)]), format: format, processingParams: params)
    let out = try run(&pipeline)
    #expect(abs(out[0, 0] - PrcFmt.fromDB(-6)) < 1e-12)
    #expect(abs(out[1, frames - 1] - PrcFmt.fromDB(-6)) < 1e-12)
    #expect(params.fader(.aux1).currentVolume == -6)
    // The main fader is not touched by an aux filter.
    #expect(params.currentVolume == 0)
  }

  @Test func mainFaderAndAuxFaderStack() throws {
    let params = ProcessingParameters()
    params.targetVolume = -3
    params.fader(.aux2).targetVolume = -9
    var pipeline = try Pipeline(
      config: config(["v": volume(fader: .aux2)]), format: format, processingParams: params)
    let out = try run(&pipeline)
    #expect(abs(out[0, 10] - PrcFmt.fromDB(-12)) < 1e-12)
  }

  @Test func limitCapsTheVolume() throws {
    let params = ProcessingParameters()
    params.fader(.aux1).targetVolume = 12
    var pipeline = try Pipeline(
      config: config(["v": volume(limit: 3)]), format: format, processingParams: params)
    let out = try run(&pipeline)
    #expect(abs(out[0, 0] - PrcFmt.fromDB(3)) < 1e-12)
    #expect(params.fader(.aux1).currentVolume == 3)
  }

  @Test func firstChunkStartsAtTheFaderLevel() throws {
    let params = ProcessingParameters()
    params.fader(.aux1).targetVolume = -20
    var pipeline = try Pipeline(
      config: config(["v": volume(rampTime: 100)]), format: format, processingParams: params)
    let out = try run(&pipeline)
    #expect(abs(out[0, 0] - PrcFmt.fromDB(-20)) < 1e-12)
  }

  @Test func changesRampSmoothlyOverTheRampTime() throws {
    let params = ProcessingParameters()
    // 20 ms = two chunks.
    var pipeline = try Pipeline(
      config: config(["v": volume(rampTime: 20)]), format: format, processingParams: params)
    _ = try run(&pipeline)

    params.fader(.aux1).targetVolume = -20
    let first = try run(&pipeline)
    let second = try run(&pipeline)
    let third = try run(&pipeline)
    let end = PrcFmt.fromDB(-20)

    var previous: PrcFmt = 1.0
    var largestStep: PrcFmt = 0
    for chunk in [first, second] {
      for t in 0..<frames {
        #expect(chunk[0, t] <= previous)
        largestStep = max(largestStep, previous - chunk[0, t])
        previous = chunk[0, t]
      }
    }
    // A linear ramp over 960 samples: no sample jumps by more than its share.
    #expect(largestStep <= (1.0 - end) / 960 + 1e-12)
    #expect(abs(first[0, frames - 1] - (1.0 + end) / 2) < 0.01)
    #expect(abs(second[0, frames - 1] - end) < 1e-3)
    #expect(abs(third[0, 0] - end) < 1e-12)
  }

  @Test func muteRampsToSilenceAndBack() throws {
    let params = ProcessingParameters()
    var pipeline = try Pipeline(
      config: config(["v": volume(rampTime: 10)]), format: format, processingParams: params)
    _ = try run(&pipeline)

    params.fader(.aux1).isMuted = true
    let fading = try run(&pipeline)
    #expect(fading[0, 0] > 0.99)
    #expect(fading[0, frames - 1] < 0.01)
    #expect(try run(&pipeline)[0, 100] == 0)

    params.fader(.aux1).isMuted = false
    let rising = try run(&pipeline)
    #expect(rising[0, 0] < 0.01)
    #expect(try run(&pipeline)[0, 0] == 1.0)
  }

  @Test func rebuildContinuesTheRunningRamp() throws {
    let params = ProcessingParameters()
    var registry = FilterSlotRegistry()
    let original = config(["v": volume(rampTime: 40)])
    var running = try Pipeline(
      config: original, format: format, processingParams: params, registry: &registry)
    _ = try run(&running)
    params.fader(.aux1).targetVolume = -20
    let before = try run(&running)

    // Change only the limit mid-ramp: the new pipeline picks up where the
    // ramp got to instead of jumping to the end or back to unity.
    var next = try Pipeline(
      config: config(["v": volume(rampTime: 40, limit: 10)]), format: format,
      processingParams: params,
      registry: &registry)
    next.adoptState(from: running)
    let after = try run(&next)
    let perSample = (1.0 - PrcFmt.fromDB(-20)) / PrcFmt(40 * rate / 1000)
    #expect(abs((before[0, frames - 1] - after[0, 0]) - perSample) < 1e-9)
    #expect(ConfigChange.between(original, config(["v": volume(rampTime: 40, limit: 10)]))
      == .filterParameters)
  }

  @Test func loudnessFollowsItsOwnFader() throws {
    let params = ProcessingParameters()
    let loud: FilterConfig = .loudness(
      LoudnessParameters(referenceLevel: -25, highBoost: 10, lowBoost: 10, fader: .aux1))
    var pipeline = try Pipeline(
      config: config(["a_v": volume(fader: .aux1), "b_loud": loud]), format: format,
      processingParams: params)

    // Aux 1 at 0 dB, above the reference: no boost, so DC passes untouched.
    params.targetVolume = -60  // main is ignored by this loudness filter
    for _ in 0..<5 { _ = try run(&pipeline) }
    let flat = try run(&pipeline)
    #expect(abs(flat[0, frames - 1] - PrcFmt.fromDB(-60)) < 1e-9)

    // Aux 1 well below the reference: the low shelf boosts DC.
    params.fader(.aux1).targetVolume = -45
    for _ in 0..<200 { _ = try run(&pipeline) }
    let boosted = try run(&pipeline)
    let expected = PrcFmt.fromDB(-60 - 45 + 10)
    #expect(abs(boosted[0, frames - 1] / expected - 1) < 0.02)
  }
}

@Suite struct MainFaderTests {
  /// 400 ms at 48 kHz.
  private let rampFrames = Int(VolumeFilter.defaultRampTime) * rate / 1000

  @Test func firstChunkStartsAtTheMainLevel() throws {
    let params = ProcessingParameters()
    params.targetVolume = -6
    var pipeline = try Pipeline(
      config: config(["v": volume(fader: .aux2)]), format: format, processingParams: params)
    let out = try run(&pipeline)
    #expect(abs(out[0, 0] - PrcFmt.fromDB(-6)) < 1e-9)
    #expect(abs(out[1, frames - 1] - PrcFmt.fromDB(-6)) < 1e-9)
  }

  @Test func mainChangesRampOnEveryChannelAlike() throws {
    let params = ProcessingParameters()
    var pipeline = try Pipeline(
      config: config(["v": volume(fader: .aux2)]), format: format, processingParams: params)
    _ = try run(&pipeline)
    params.targetVolume = -20
    let out = try run(&pipeline)
    let perSample = (1.0 - PrcFmt.fromDB(-20)) / PrcFmt(rampFrames)
    #expect(abs(out[0, 0] - 1.0) < 1e-9)
    #expect(abs((out[0, 0] - out[0, 1]) - perSample) < 1e-9)
    for t in 0..<frames { #expect(out[0, t] == out[1, t]) }

    // The ramp reaches the target after the ramp time and stays there.
    for _ in 0..<(rampFrames / frames) { _ = try run(&pipeline) }
    let settled = try run(&pipeline)
    #expect(abs(settled[0, 0] - PrcFmt.fromDB(-20)) < 1e-9)
  }

  @Test func mainMuteRampsToSilence() throws {
    let params = ProcessingParameters()
    var pipeline = try Pipeline(
      config: config(["v": volume(fader: .aux2)]), format: format, processingParams: params)
    _ = try run(&pipeline)
    params.isMuted = true
    let fading = try run(&pipeline)
    #expect(fading[0, frames - 1] > 0.9)
    for _ in 0..<(rampFrames / frames) { _ = try run(&pipeline) }
    let silent = try run(&pipeline)
    #expect(silent[0, 0] == 0)
  }

  @Test func rebuildContinuesTheMainRamp() throws {
    let params = ProcessingParameters()
    var registry = FilterSlotRegistry()
    var running = try Pipeline(
      config: config(["v": volume(fader: .aux2)]), format: format,
      processingParams: params, registry: &registry)
    _ = try run(&running)
    params.targetVolume = -20
    let before = try run(&running)

    var next = try Pipeline(
      config: config(["v": volume(fader: .aux2)]), format: format,
      processingParams: params, registry: &registry)
    next.adoptState(from: running)
    let after = try run(&next)
    let perSample = (1.0 - PrcFmt.fromDB(-20)) / PrcFmt(rampFrames)
    #expect(abs((before[0, frames - 1] - after[0, 0]) - perSample) < 1e-9)
  }
}
