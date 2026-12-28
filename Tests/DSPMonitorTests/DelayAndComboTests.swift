// Delay and biquad combo filters: configuration, the signal they produce,
// and state carried across pipeline rebuilds.

import Foundation
import Testing

@testable import DSPAudio
@testable import DSPConfig
@testable import DSPFilters
@testable import DSPPipeline

private let rate = 48000
private let frames = 480
private let format = StreamFormat(sampleRate: rate, channels: 1)

private func config(_ filters: [String: FilterConfig], channels: Int = 1) -> DSPConfiguration {
  var config = DSPConfiguration(
    device: DeviceSettings(chunksize: frames))
  config.filters = filters
  config.pipeline = [PipelineStep(type: .filter, names: filters.keys.sorted())]
  return config
}

/// Run `signal` (one channel) through `pipeline` chunk by chunk.
private func run(_ pipeline: inout Pipeline, _ signal: [Sample]) throws -> [Sample] {
  var out: [Sample] = []
  var input = AudioChunk(frames: frames, channels: 1)
  var output = AudioChunk(frames: frames, channels: 1)
  for start in stride(from: 0, to: signal.count, by: frames) {
    for t in 0..<frames { input[0, t] = start + t < signal.count ? signal[start + t] : 0 }
    try pipeline.process(input: input, into: &output)
    for t in 0..<frames { out.append(output[0, t]) }
  }
  return out
}

private func impulse(_ count: Int, at index: Int = 0) -> [Sample] {
  var signal = [Sample](repeating: 0, count: count)
  signal[index] = 1
  return signal
}

private func noise(_ count: Int) -> [Sample] {
  var generator = SystemRandomNumberGenerator()
  return (0..<count).map { _ in Sample.random(in: -0.5...0.5, using: &generator) }
}

/// Group delay in samples of a biquad near DC.
private func dcGroupDelay(_ c: BiquadCoefficients) -> Double {
  func phase(_ w: Double) -> Double {
    let numRe = c.b0 + c.b1 * cos(w) + c.b2 * cos(2 * w)
    let numIm = -c.b1 * sin(w) - c.b2 * sin(2 * w)
    let denRe = 1 + c.a1 * cos(w) + c.a2 * cos(2 * w)
    let denIm = -c.a1 * sin(w) - c.a2 * sin(2 * w)
    return atan2(numIm, numRe) - atan2(denIm, denRe)
  }
  let w = 1e-4
  return -(phase(w) - phase(-w)) / (2 * w)
}

/// Combined magnitude in dB of a combo's sections at `freq`.
private func comboGainDB(_ p: BiquadComboParameters, at freq: Double) throws -> Double {
  try p.sections(sampleRate: rate).reduce(0) { total, section in
    let c = try BiquadFilter.computeCoefficients(section.parameters, sampleRate: rate)
    return total + c.gainDB(atFreqHz: freq, sampleRate: rate)
  }
}

@Suite struct DelayTests {
  @Test func decodesUnitsAndDefaultsToMilliseconds() throws {
    let json = #"{"type":"Delay","parameters":{"delay":2.5,"delay_unit":"mm","subsample":true}}"#
    let filter = try JSONDecoder().decode(FilterConfig.self, from: Data(json.utf8))
    #expect(filter == .delay(DelayParameters(delay: 2.5, delayUnit: .mm, subsample: true)))
    let round = try JSONDecoder().decode(
      FilterConfig.self, from: JSONEncoder().encode(filter))
    #expect(round == filter)

    let bare = #"{"type":"Delay","parameters":{"delay":1}}"#
    let plain = try JSONDecoder().decode(FilterConfig.self, from: Data(bare.utf8))
    guard case .delay(let p) = plain else { Issue.record("not a delay"); return }
    #expect(p.resolvedUnit == .ms)
    #expect(p.samples(sampleRate: rate) == 48)
  }

  @Test func convertsEveryUnit() {
    let fs = Double(rate)
    #expect(DelayUnit.ms.toSamples(delay: 1, sampleRate: fs) == 48)
    #expect(DelayUnit.us.toSamples(delay: 1000, sampleRate: fs) == 48)
    #expect(DelayUnit.s.toSamples(delay: 0.5, sampleRate: fs) == 24000)
    #expect(DelayUnit.samples.toSamples(delay: 7, sampleRate: fs) == 7)
    // 343 mm at 343 m/s is 1 ms.
    #expect(abs(DelayUnit.mm.toSamples(delay: 343, sampleRate: fs) - 48) < 1e-9)
  }

  @Test func rejectsBadDelays() {
    #expect(throws: ConfigError.self) { try DelayParameters(delay: -1).validate() }
    #expect(throws: ConfigError.self) { try DelayParameters(delay: .nan).validate() }
    #expect(throws: ConfigError.self) {
      try DelayParameters(delay: 2e8, delayUnit: .samples).validate()
    }
    #expect(throws: ConfigError.self) {
      try DelayParameters(delay: 3000, delayUnit: .s).validate(sampleRate: rate)
    }
    #expect(throws: Never.self) { try DelayParameters(delay: 0).validate(sampleRate: rate) }
  }

  @Test func delaysByWholeSamplesAcrossChunks() throws {
    var pipeline = try Pipeline(
      config: config(["d": .delay(DelayParameters(delay: 600, delayUnit: .samples))]),
      format: format, processingParams: ProcessingParameters())
    let out = try run(&pipeline, impulse(frames * 3, at: 5))
    #expect(out[605] == 1)
    #expect(out.enumerated().allSatisfy { $0.offset == 605 || $0.element == 0 })
  }

  @Test func roundsWithoutSubsample() {
    #expect(DelayFilter.design(samples: 10.4, subsample: false).wholeSamples == 10)
    #expect(DelayFilter.design(samples: 10.6, subsample: false).wholeSamples == 11)
    #expect(DelayFilter.design(samples: 10.6, subsample: false).allpass == nil)
  }

  @Test(arguments: [0.3, 0.5, 1.0, 1.001, 1.05, 1.2, 1.7, 10.05, 10.3, 99.9])
  func subsampleDelayAddsUpToTheRequest(samples: Double) {
    let design = DelayFilter.design(samples: samples, subsample: true)

    let nearestInt = samples.rounded()
    if samples == nearestInt {
      #expect(design.allpass == nil)
      #expect(design.wholeSamples == Int(nearestInt))
      return
    }

    guard let allpass = design.allpass else {
      Issue.record("Expected allpass section for non-integer delay \(samples)")
      return
    }

    let total = Double(design.wholeSamples) + dcGroupDelay(allpass)
    #expect(abs(total - samples) < 1e-3)
    // The all-pass keeps the level.
    for f in [100.0, 1000.0, 10000.0] {
      #expect(abs(allpass.gainDB(atFreqHz: f, sampleRate: rate)) < 1e-9)
    }
  }

  /// No delay from one sample up may put a pole near the unit circle, where
  /// the all-pass would ring, or stray far from the request at 10 kHz.
  @Test func subsampleDelaysSettleFastAndStayAccurate() {
    for step in 1...4000 {
      let samples = 1.0 + Double(step) * 0.001
      let design = DelayFilter.design(samples: samples, subsample: true)
      guard let c = design.allpass else { continue }

      let half = -c.a1 / 2
      let discriminant = half * half - c.a2
      let radius =
        discriminant < 0
        ? c.a2.squareRoot() : abs(half) + discriminant.squareRoot()
      #expect(radius < 0.8, "pole at \(radius) for \(samples) samples")

      // Phase delay at 10 kHz, compared modulo one period.
      let w = 2 * Double.pi * 10_000 / Double(rate)
      let phase =
        c.phaseRad(atFreqHz: 10_000, sampleRate: rate) + w * (samples - Double(design.wholeSamples))
      let error = abs(phase.remainder(dividingBy: 2 * .pi)) / w
      #expect(error < 0.08, "off by \(error) for \(samples) samples")
    }
  }

  @Test func tinySubsampleDelayIsNone() {
    let design = DelayFilter.design(samples: 0.05, subsample: true)
    #expect(design.wholeSamples == 0)
    #expect(design.allpass == nil)
  }

  @Test func rebuildOfTheSameLengthKeepsTheLine() throws {
    let params = ProcessingParameters()
    var registry = FilterSlotRegistry()
    var running = try Pipeline(
      config: config(["d": .delay(DelayParameters(delay: 600, delayUnit: .samples))]),
      format: format, processingParams: params, registry: &registry)
    _ = try run(&running, impulse(frames, at: 400))

    // Same length in another unit: a parameter change that keeps the line,
    // so the impulse still comes out 600 samples after it went in.
    var next = try Pipeline(
      config: config(["d": .delay(DelayParameters(delay: 12.5, delayUnit: .ms))]),
      format: format, processingParams: params, registry: &registry)
    next.adoptState(from: running)
    let out = try run(&next, [Sample](repeating: 0, count: frames * 2))
    #expect(out[1000 - frames] == 1)
  }

  @Test func rebuildWithAnotherLengthStartsSilent() throws {
    let params = ProcessingParameters()
    var registry = FilterSlotRegistry()
    var running = try Pipeline(
      config: config(["d": .delay(DelayParameters(delay: 600, delayUnit: .samples))]),
      format: format, processingParams: params, registry: &registry)
    _ = try run(&running, noise(frames))

    var next = try Pipeline(
      config: config(["d": .delay(DelayParameters(delay: 700, delayUnit: .samples))]),
      format: format, processingParams: params, registry: &registry)
    next.adoptState(from: running)
    let out = try run(&next, [Sample](repeating: 0, count: frames * 2))
    #expect(out.allSatisfy { $0 == 0 })
  }
}

@Suite struct BiquadComboTests {
  @Test func butterworthAndLinkwitzRileyQs() {
    let bw4 = BiquadComboParameters.butterworthQ(order: 4).compactMap { $0 }
    #expect(bw4.count == 2)
    #expect(abs(bw4[0] - 1.306563) < 1e-6)
    #expect(abs(bw4[1] - 0.541196) < 1e-6)
    let bw3 = BiquadComboParameters.butterworthQ(order: 3)
    #expect(bw3.count == 2)
    #expect(abs(bw3[0]! - 1.0) < 1e-9)
    #expect(bw3[1] == nil)

    #expect(BiquadComboParameters.linkwitzRileyQ(order: 2) == [0.5])
    let lr4 = BiquadComboParameters.linkwitzRileyQ(order: 4)
    #expect(lr4.count == 2 && lr4.allSatisfy { abs($0 - 0.5.squareRoot() * 1) < 1e-6 })
    #expect(BiquadComboParameters.linkwitzRileyQ(order: 6).count == 3)
    #expect(BiquadComboParameters.linkwitzRileyQ(order: 6).last == 0.5)
  }

  @Test func crossoverLevelsAtTheCrossoverFrequency() throws {
    let fc = 2000.0
    for order in [2, 4, 8] {
      let lr = BiquadComboParameters(type: .linkwitzRileyLowpass, freq: fc, order: order)
      try lr.validate(sampleRate: rate)
      #expect(abs(try comboGainDB(lr, at: fc) + 6.0206) < 0.01)
      let hp = BiquadComboParameters(type: .linkwitzRileyHighpass, freq: fc, order: order)
      #expect(abs(try comboGainDB(hp, at: fc) + 6.0206) < 0.01)
    }
    for order in [1, 3, 4, 5] {
      let bw = BiquadComboParameters(type: .butterworthLowpass, freq: fc, order: order)
      try bw.validate(sampleRate: rate)
      #expect(abs(try comboGainDB(bw, at: fc) + 3.0103) < 0.01)
      // Passband flat, stopband falling at 6 dB/oct per order (checked on the
      // highpass side, away from the warping near Nyquist).
      #expect(abs(try comboGainDB(bw, at: 20)) < 0.01)
      let hp = BiquadComboParameters(type: .butterworthHighpass, freq: fc, order: order)
      #expect(abs(try comboGainDB(hp, at: fc) + 3.0103) < 0.01)
      let drop = try comboGainDB(hp, at: fc / 4) - comboGainDB(hp, at: fc / 8)
      #expect(abs(drop - 6.0 * Double(order)) < 1.0)
    }
  }

  @Test func oddButterworthEndsWithAFirstOrderSection() {
    let sections = BiquadComboParameters(type: .butterworthHighpass, freq: 80, order: 3)
      .sections(sampleRate: rate)
    #expect(sections.map(\.parameters.type) == [.highpass, .highpassFO])
    #expect(sections.map(\.position) == [0, 1])
  }

  @Test func tiltShelvesAroundTheMidrange() throws {
    let tilt = BiquadComboParameters(type: .tilt, gain: 6)
    try tilt.validate(sampleRate: rate)
    #expect(abs(try comboGainDB(tilt, at: 10) + 3) < 0.1)
    #expect(abs(try comboGainDB(tilt, at: 22000) - 3) < 0.2)
    // A shelf at or above Nyquist is left out.
    #expect(tilt.sections(sampleRate: 6000).count == 1)
  }

  @Test func graphicEqSkipsFlatBandsAndKeepsPositions() throws {
    let geq = BiquadComboParameters(type: .graphicEqualizer, gains: [0, 3, 0, -2])
    try geq.validate(sampleRate: rate)
    let sections = geq.sections(sampleRate: rate)
    #expect(sections.map(\.position) == [1, 3])
    // Four bands across 20 Hz - 20 kHz: each band is 2.49 octaves wide,
    // band 1 centred at 20 * 2^(1.5 * 2.49).
    let octaves = log2(1000.0) / 4
    #expect(abs(sections[0].parameters.bandwidth! - octaves) < 1e-12)
    #expect(abs(sections[0].parameters.freq! - 20 * pow(2, 1.5 * octaves)) < 1e-9)
    #expect(abs(try comboGainDB(geq, at: sections[0].parameters.freq!) - 3) < 0.1)

    let flat = BiquadComboParameters(type: .graphicEqualizer, gains: [0, 0, 0])
    var pipeline = try Pipeline(
      config: config(["g": .biquadCombo(flat)]), format: format,
      processingParams: ProcessingParameters())
    let signal = noise(frames)
    #expect(try run(&pipeline, signal) == signal)
  }

  @Test func nPointPeqUsesShelvesAtTheEnds() throws {
    let peq = BiquadComboParameters(
      type: .nPointPeq,
      bands: [
        PeqBand(freq: 100, q: 0.7, gain: 2), PeqBand(freq: 500, q: 1, gain: 0),
        PeqBand(freq: 1000, q: 1, gain: -3), PeqBand(freq: 4000, q: 2, gain: 1),
        PeqBand(freq: 10000, q: 0.7, gain: -1),
      ])
    try peq.validate(sampleRate: rate)
    let sections = peq.sections(sampleRate: rate)
    // The flat band is left out but keeps its position.
    #expect(sections.map(\.position) == [0, 2, 3, 4])
    #expect(sections.map(\.parameters.type) == [.lowshelf, .peaking, .peaking, .highshelf])

    var missing = peq
    missing.bands = nil
    #expect(throws: ConfigError.self) { try missing.validate(sampleRate: rate) }
    var unordered = peq
    unordered.bands?[2].freq = 300
    #expect(throws: ConfigError.self) { try unordered.validate(sampleRate: rate) }
    var outOfRange = peq
    outOfRange.bands?[4].freq = 30000
    #expect(throws: ConfigError.self) { try outOfRange.validate(sampleRate: rate) }
  }

  @Test func nPointPeqTakesAnyCountFromTwo() throws {
    let bands = [
      PeqBand(freq: 100, q: 0.7, gain: 2), PeqBand(freq: 1000, q: 1, gain: -3),
      PeqBand(freq: 8000, q: 0.7, gain: 1),
    ]
    let peq = BiquadComboParameters(type: .nPointPeq, bands: bands)
    try peq.validate(sampleRate: rate)
    #expect(peq.sections(sampleRate: rate).map(\.parameters.type) == [.lowshelf, .peaking, .highshelf])
    let shelves = BiquadComboParameters(type: .nPointPeq, bands: [bands[0], bands[2]])
    #expect(shelves.sections(sampleRate: rate).map(\.parameters.type) == [.lowshelf, .highshelf])
    let one = BiquadComboParameters(type: .nPointPeq, bands: [bands[0]])
    #expect(throws: ConfigError.self) { try one.validate(sampleRate: rate) }
  }

  @Test func rejectsInvalidCombos() {
    let bad: [BiquadComboParameters] = [
      BiquadComboParameters(type: .linkwitzRileyLowpass, freq: 100, order: 3),
      BiquadComboParameters(type: .butterworthLowpass, freq: 100, order: 0),
      BiquadComboParameters(type: .butterworthLowpass, order: 2),
      BiquadComboParameters(type: .butterworthHighpass, freq: 24000, order: 2),
      BiquadComboParameters(type: .tilt),
      BiquadComboParameters(type: .tilt, gain: 100),
      BiquadComboParameters(type: .graphicEqualizer, gains: [41]),
      BiquadComboParameters(type: .graphicEqualizer, freqMin: 2000, freqMax: 1000, gains: [1]),
    ]
    for combo in bad {
      #expect(throws: ConfigError.self) { try combo.validate(sampleRate: rate) }
      #expect(throws: ConfigError.self) {
        try FilterFactory.parts(config: .biquadCombo(combo), sampleRate: rate)
      }
    }
  }

  @Test func roundTripsThroughJson() throws {
    let json = #"""
      {"type":"BiquadCombo","parameters":{"type":"GraphicEqualizer","freq_min":30,"freq_max":16000,"gains":[1,-2,0.5]}}
      """#
    let filter = try JSONDecoder().decode(FilterConfig.self, from: Data(json.utf8))
    #expect(
      filter
        == .biquadCombo(
          BiquadComboParameters(
            type: .graphicEqualizer, freqMin: 30, freqMax: 16000, gains: [1, -2, 0.5])))
    let round = try JSONDecoder().decode(FilterConfig.self, from: JSONEncoder().encode(filter))
    #expect(round == filter)
  }

  /// More sections than one cascade holds still run in order, identical to
  /// running each section by itself.
  @Test func manySectionsMatchSectionBySection() throws {
    let lr = BiquadComboParameters(type: .linkwitzRileyLowpass, freq: 500, order: 10)
    let sections = lr.sections(sampleRate: rate)
    #expect(sections.count == 5)

    var pipeline = try Pipeline(
      config: config(["x": .biquadCombo(lr)]), format: format,
      processingParams: ProcessingParameters())
    let signal = noise(frames * 2)
    let out = try run(&pipeline, signal)

    var expected = signal
    for section in sections {
      var filter = BiquadFilter(
        coefficients: try BiquadFilter.computeCoefficients(section.parameters, sampleRate: rate))
      for start in stride(from: 0, to: expected.count, by: frames) {
        var chunk = Array(expected[start..<start + frames])
        var span = chunk.mutableSpan
        filter.process(&span)
        expected.replaceSubrange(start..<start + frames, with: chunk)
      }
    }
    for i in out.indices { #expect(abs(out[i] - expected[i]) < 1e-12) }
  }

  @Test func comboChangesAreParameterChanges() {
    let a = config(["x": .biquadCombo(BiquadComboParameters(type: .tilt, gain: 2))])
    let b = config(["x": .biquadCombo(BiquadComboParameters(type: .tilt, gain: 4))])
    #expect(ConfigChange.between(a, b) == .filterParameters)
  }
}
