// Config diff and filter-state transfer across pipeline rebuilds.

import Foundation
import Testing

@testable import DSPAudio
@testable import DSPConfig
@testable import DSPFilters
@testable import DSPMixer
@testable import DSPPipeline

private let rate = 44100
private let frames = 512
private let format = StreamFormat(sampleRate: rate, channels: 2)

private func baseConfig(channels: Int = 2) -> DSPConfiguration {
  DSPConfiguration(
    device: DeviceSettings(chunksize: frames))
}

private func peaking(gain: Double, freq: Double = 1000) -> FilterConfig {
  .biquad(BiquadParameters(type: .peaking, freq: freq, gain: gain, q: 1))
}

/// Chunk `index` of a continuous sine (a different frequency per channel).
private func sineChunk(_ index: Int, channels: Int = 2) -> AudioChunk {
  var chunk = AudioChunk(frames: frames, channels: channels)
  for ch in 0..<channels {
    let freq = 700.0 + 450.0 * Double(ch)
    for t in 0..<frames {
      let n = Double(index * frames + t)
      chunk[ch, t] = 0.5 * sin(2 * .pi * freq * n / Double(rate))
    }
  }
  return chunk
}

private func run(_ pipeline: inout Pipeline, chunk index: Int, channels: Int = 2) throws
  -> AudioChunk
{
  var output = AudioChunk(frames: frames, channels: pipeline.outputChannels)
  try pipeline.process(input: sineChunk(index, channels: channels), into: &output)
  return output
}

private func maxDifference(_ a: AudioChunk, _ b: AudioChunk, scale: PrcFmt = 1) -> PrcFmt {
  var worst: PrcFmt = 0
  for ch in 0..<a.channels {
    for t in 0..<a.validFrames {
      worst = max(worst, abs(a[ch, t] - scale * b[ch, t]))
    }
  }
  return worst
}

private func cascade(_ pipeline: Pipeline, chain: Int, filter: Int = 0) -> BiquadCascade? {
  if case .biquads(let cascade) = pipeline.chains[chain][filter] { return cascade }
  return nil
}

// MARK: - Config diff

@Suite struct ConfigDiffTests {

  private func config() -> DSPConfiguration {
    var config = baseConfig()
    config.filters = ["peq": peaking(gain: 3), "lp": .biquad(BiquadParameters(type: .lowpass, freq: 8000, q: 0.7))]
    config.mixers = [
      "m": MixerConfig(
        channelsIn: 2, channelsOut: 2,
        mapping: [
          MixerMapping(dest: 0, sources: [MixerSource(channel: 0)]),
          MixerMapping(dest: 1, sources: [MixerSource(channel: 1)]),
        ])
    ]
    config.pipeline = [
      PipelineStep(type: .filter, names: ["peq"]),
      PipelineStep(type: .mixer, name: "m"),
    ]
    return config
  }

  @Test func identicalIsNone() {
    #expect(ConfigChange.between(config(), config()) == .none)
  }

  @Test func filterParameterChange() {
    var new = config()
    new.filters?["peq"] = peaking(gain: 4)
    #expect(ConfigChange.between(config(), new) == .filterParameters)
  }

  @Test func addingAnUnusedFilterIsAParameterChange() {
    var new = config()
    new.filters?["spare"] = peaking(gain: 1)
    #expect(ConfigChange.between(config(), new) == .filterParameters)
  }

  @Test func mixerChange() {
    var new = config()
    new.mixers?["m"]?.mapping[0].sources[0].gain = -6
    new.filters?["peq"] = peaking(gain: 4)
    #expect(ConfigChange.between(config(), new) == .mixerParameters)
  }

  @Test func stepChangeIsPipeline() {
    var new = config()
    new.pipeline?[0].names = ["peq", "lp"]
    #expect(ConfigChange.between(config(), new) == .pipeline)
    var bypassed = config()
    bypassed.pipeline?[0].bypassed = true
    #expect(ConfigChange.between(config(), bypassed) == .pipeline)
  }

  @Test func filterTypeChangeIsPipeline() {
    var new = config()
    new.filters?["peq"] = .gain(GainParameters(gain: -3))
    #expect(ConfigChange.between(config(), new) == .pipeline)
  }

  @Test func deviceChangeWins() {
    var new = config()
    new.device.chunksize = 256
    new.pipeline = []
    #expect(ConfigChange.between(config(), new) == .device)
  }

  @Test func ordering() {
    #expect(ConfigChange.none < .filterParameters)
    #expect(ConfigChange.filterParameters < .mixerParameters)
    #expect(ConfigChange.mixerParameters < .pipeline)
    #expect(ConfigChange.pipeline < .device)
  }
}

// MARK: - Biquad state transfer

@Suite struct BiquadStateTransferTests {

  private func coefficients(gain: Double) throws -> BiquadCoefficients {
    try BiquadFilter.computeCoefficients(
      BiquadParameters(type: .peaking, freq: 1000, gain: gain, q: 1), sampleRate: rate)
  }

  private func primed(_ c: BiquadCoefficients) -> BiquadFilter {
    var filter = BiquadFilter(coefficients: c)
    var wave = (0..<300).map { sin(2 * .pi * 1000 * Double($0) / Double(rate)) }
    filter.process(waveform: &wave)
    return filter
  }

  @Test func sameCoefficientsCopyTheStateExactly() throws {
    let c = try coefficients(gain: 6)
    let source = primed(c)
    var target = BiquadFilter(coefficients: c)
    target.takeState(from: source)
    #expect(target.delayLine == source.delayLine)
  }

  @Test func nonFiniteStateIsDiscarded() throws {
    let c = try coefficients(gain: 6)
    var source = BiquadFilter(coefficients: BiquadCoefficients(b0: 1, b1: 0, b2: 0, a1: -2.5, a2: 1.5))
    var wave = [PrcFmt](repeating: 1e300, count: 64)
    source.process(waveform: &wave)
    #expect(!source.delayLine.0.isFinite || !source.delayLine.1.isFinite)
    var target = primed(c)
    target.takeState(from: source)
    #expect(target.delayLine == (0, 0))
  }

  @Test func louderRingingIsScaledDown() throws {
    // A very low lowpass has its poles next to z = 1, so the same delay
    // line rings far louder through it; the transfer limits the state to
    // the old ring amplitude.
    let mild = try coefficients(gain: 1)
    let sharp = try BiquadFilter.computeCoefficients(
      BiquadParameters(type: .lowpass, freq: 20, q: 0.7), sampleRate: rate)
    let source = primed(mild)
    var target = BiquadFilter(coefficients: sharp)
    target.takeState(from: source)
    let (s1, s2) = source.delayLine
    let (t1, t2) = target.delayLine
    let before = BiquadFilter.ringEstimate(mild, s1, s2)
    let after = BiquadFilter.ringEstimate(sharp, t1, t2)
    #expect(BiquadFilter.ringEstimate(sharp, s1, s2) > before)
    #expect(abs(after - before) <= 1e-9 * max(1, before))
  }

  @Test func ringEstimateOfUnstableSectionIsInfinite() {
    let unstable = BiquadCoefficients(b0: 1, b1: 0, b2: 0, a1: -2.5, a2: 1.5)
    #expect(BiquadFilter.ringEstimate(unstable, 0.1, 0.1) == .infinity)
    #expect(BiquadFilter.ringEstimate(.passthrough, 0, 0) == 0)
  }
}

// MARK: - Pipeline state transfer

@Suite struct PipelineStateTransferTests {

  private let params = ProcessingParameters()

  /// Rebuild `config` with the shared registry and adopt `running`'s state.
  private func rebuild(
    _ config: DSPConfiguration, from running: Pipeline, registry: inout FilterSlotRegistry
  ) throws -> Pipeline {
    var next = try Pipeline(
      config: config, format: format, processingParams: params, registry: &registry)
    next.adoptState(from: running)
    return next
  }

  @Test func rebuildingTheSameConfigIsSeamless() throws {
    var config = baseConfig()
    var loudness = LoudnessParameters()
    loudness.referenceLevel = -25
    config.filters = [
      "hp": .biquad(BiquadParameters(type: .highpass, freq: 40, q: 0.7)),
      "peq": peaking(gain: 6),
      "loud": .loudness(loudness),
    ]
    config.pipeline = [PipelineStep(type: .filter, names: ["hp", "peq", "loud"])]
    var registry = FilterSlotRegistry()
    var running = try Pipeline(
      config: config, format: format, processingParams: params, registry: &registry)
    for i in 0..<5 { _ = try run(&running, chunk: i) }

    var next = try rebuild(config, from: running, registry: &registry)
    var continued = running
    for i in 5..<8 {
      #expect(maxDifference(try run(&next, chunk: i), try run(&continued, chunk: i)) == 0)
    }
  }

  @Test func parameterChangeContinuesFromTheRunningState() throws {
    // Moving an EQ slider: the rebuilt filter should behave like the
    // running one with its coefficients swapped in place, not like a filter
    // starting from silence.
    var config = baseConfig()
    config.filters = ["peq": peaking(gain: 6)]
    config.pipeline = [PipelineStep(type: .filter, names: ["peq"])]
    var registry = FilterSlotRegistry()
    var running = try Pipeline(
      config: config, format: format, processingParams: params, registry: &registry)
    for i in 0..<5 { _ = try run(&running, chunk: i) }

    config.filters?["peq"] = peaking(gain: 7)
    var adopted = try rebuild(config, from: running, registry: &registry)
    var fresh = try Pipeline(config: config, format: format, processingParams: params)
    let adoptedOut = try run(&adopted, chunk: 5)
    let freshOut = try run(&fresh, chunk: 5)

    // Reference: standalone biquads whose coefficients are updated in place.
    let old = try BiquadFilter.computeCoefficients(
      BiquadParameters(type: .peaking, freq: 1000, gain: 6, q: 1), sampleRate: rate)
    let new = try BiquadFilter.computeCoefficients(
      BiquadParameters(type: .peaking, freq: 1000, gain: 7, q: 1), sampleRate: rate)
    var reference = AudioChunk(frames: frames, channels: 2)
    for ch in 0..<2 {
      var filter = BiquadFilter(coefficients: old)
      for i in 0...5 {
        if i == 5 { filter.update(coefficients: new) }
        let chunk = sineChunk(i)
        var wave = (0..<frames).map { chunk[ch, $0] }
        filter.process(waveform: &wave)
        if i == 5 { for t in 0..<frames { reference[ch, t] = wave[t] } }
      }
    }

    // The transfer may scale the state down slightly (the sharper filter
    // would ring louder), so allow a small difference.
    let adoptedError = maxDifference(adoptedOut, reference)
    let freshError = maxDifference(freshOut, reference)
    #expect(adoptedError < 0.01)
    #expect(freshError > 10 * adoptedError)
  }

  @Test func mixerChangeKeepsFilterState() throws {
    var config = baseConfig()
    config.filters = ["peq": peaking(gain: 6)]
    func mixer(gain: Double) -> MixerConfig {
      MixerConfig(
        channelsIn: 2, channelsOut: 2,
        mapping: [
          MixerMapping(dest: 0, sources: [MixerSource(channel: 0, gain: gain)]),
          MixerMapping(dest: 1, sources: [MixerSource(channel: 1, gain: gain)]),
        ])
    }
    config.mixers = ["m": mixer(gain: 0)]
    config.pipeline = [
      PipelineStep(type: .filter, names: ["peq"]),
      PipelineStep(type: .mixer, name: "m"),
    ]
    var registry = FilterSlotRegistry()
    var running = try Pipeline(
      config: config, format: format, processingParams: params, registry: &registry)
    for i in 0..<5 { _ = try run(&running, chunk: i) }

    let before = config
    config.mixers = ["m": mixer(gain: -6)]
    #expect(ConfigChange.between(before, config) == .mixerParameters)
    var next = try rebuild(config, from: running, registry: &registry)
    var continued = running
    let expected = try run(&continued, chunk: 5)
    let got = try run(&next, chunk: 5)
    #expect(maxDifference(got, expected, scale: PrcFmt.fromDB(-6)) < 1e-12)
  }

  @Test func addingAStageKeepsTheExistingFiltersState() throws {
    var config = baseConfig()
    config.filters = [
      "peq": peaking(gain: 6),
      "hp": .biquad(BiquadParameters(type: .highpass, freq: 30, q: 0.7)),
    ]
    config.pipeline = [PipelineStep(type: .filter, names: ["peq"])]
    var registry = FilterSlotRegistry()
    var running = try Pipeline(
      config: config, format: format, processingParams: params, registry: &registry)
    for i in 0..<5 { _ = try run(&running, chunk: i) }

    // A new stage in front: `peq` moves from section 0 to section 1 of
    // the merged cascade, and the new `hp` starts from silence.
    config.pipeline = [
      PipelineStep(type: .filter, names: ["hp"]),
      PipelineStep(type: .filter, names: ["peq"]),
    ]
    let next = try rebuild(config, from: running, registry: &registry)
    #expect(next.slotCount == 4)
    for chain in 0..<2 {
      let old = try #require(cascade(running, chain: chain))
      let new = try #require(cascade(next, chain: chain))
      #expect(new.count == 2)
      #expect(new.section(1).delayLine == old.section(0).delayLine)
      #expect(new.section(0).delayLine == (0, 0))
    }
  }

  @Test func removingAStageKeepsTheOthers() throws {
    var config = baseConfig()
    config.filters = [
      "peq": peaking(gain: 6),
      "hp": .biquad(BiquadParameters(type: .highpass, freq: 30, q: 0.7)),
    ]
    config.pipeline = [PipelineStep(type: .filter, names: ["hp", "peq"])]
    var registry = FilterSlotRegistry()
    var running = try Pipeline(
      config: config, format: format, processingParams: params, registry: &registry)
    for i in 0..<5 { _ = try run(&running, chunk: i) }

    config.pipeline = [PipelineStep(type: .filter, names: ["peq"])]
    let next = try rebuild(config, from: running, registry: &registry)
    for chain in 0..<2 {
      let old = try #require(cascade(running, chain: chain))
      let new = try #require(cascade(next, chain: chain))
      #expect(new.section(0).delayLine == old.section(1).delayLine)
    }
  }

  @Test func repeatedFiltersKeepTheirOwnState() throws {
    var config = baseConfig()
    config.filters = ["peq": peaking(gain: 6)]
    config.pipeline = [PipelineStep(type: .filter, names: ["peq", "peq"])]
    var registry = FilterSlotRegistry()
    var running = try Pipeline(
      config: config, format: format, processingParams: params, registry: &registry)
    #expect(running.slotCount == 4)
    for i in 0..<5 { _ = try run(&running, chunk: i) }

    let next = try rebuild(config, from: running, registry: &registry)
    for chain in 0..<2 {
      let old = try #require(cascade(running, chain: chain))
      let new = try #require(cascade(next, chain: chain))
      #expect(old.section(0).delayLine != old.section(1).delayLine)
      #expect(new.section(0).delayLine == old.section(0).delayLine)
      #expect(new.section(1).delayLine == old.section(1).delayLine)
    }
  }

  @Test func movingAFilterToAnotherChannelStartsFresh() throws {
    var config = baseConfig()
    config.filters = ["peq": peaking(gain: 6)]
    config.pipeline = [PipelineStep(type: .filter, channel: 0, names: ["peq"])]
    var registry = FilterSlotRegistry()
    var running = try Pipeline(
      config: config, format: format, processingParams: params, registry: &registry)
    for i in 0..<5 { _ = try run(&running, chunk: i) }

    config.pipeline = [PipelineStep(type: .filter, channel: 1, names: ["peq"])]
    let next = try rebuild(config, from: running, registry: &registry)
    let new = try #require(cascade(next, chain: 0))
    #expect(new.section(0).delayLine == (0, 0))
  }

  @Test func changingAFiltersKindStartsFresh() throws {
    var config = baseConfig()
    config.filters = ["x": peaking(gain: 6)]
    config.pipeline = [PipelineStep(type: .filter, names: ["x"])]
    var registry = FilterSlotRegistry()
    var running = try Pipeline(
      config: config, format: format, processingParams: params, registry: &registry)
    for i in 0..<5 { _ = try run(&running, chunk: i) }

    var loudness = LoudnessParameters()
    loudness.referenceLevel = -25
    config.filters = ["x": .loudness(loudness)]
    var next = try rebuild(config, from: running, registry: &registry)
    #expect(next.slotCount == 2)
    _ = try run(&next, chunk: 5)
  }
}
