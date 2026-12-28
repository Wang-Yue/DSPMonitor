// Biquad filter tests

import Foundation
import Testing

@testable import DSPAudio
@testable import DSPConfig
@testable import DSPFilters

// MARK: - BiquadTests

@Suite struct BiquadTests {

  private let fs: Double = 48000.0

  private func makeCoeffs(
    type: BiquadType,
    freq: Double? = nil, q: Double? = nil, gain: Double? = nil,
    slope: Double? = nil, bandwidth: Double? = nil,
    sampleRate: Int? = nil
  ) throws -> BiquadCoefficients {
    let params = BiquadParameters(
      type: type, freq: freq, gain: gain, q: q, bandwidth: bandwidth, slope: slope)
    let sr = sampleRate ?? Int(fs)
    let config = FilterConfig.biquad(params)
    try config.validate()
    try params.validate(sampleRate: sr)
    return try BiquadFilter.computeCoefficients(params, sampleRate: sr)
  }

  @Test func linearityAndTimeInvariance() throws {
    let coeffs = try makeCoeffs(type: .lowpass, freq: 2000.0, q: 0.707)
    var f1 = BiquadFilter(coefficients: coeffs)
    var f2 = BiquadFilter(coefficients: coeffs)

    let impulse: [Sample] = [1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]
    var out1 = impulse
    var out2 = impulse.map { $0 * 2.5 }
    f1.process(waveform: &out1)
    f2.process(waveform: &out2)

    for i in out1.indices {
      #expect(abs(out2[i] - out1[i] * 2.5) < 1e-12)
    }
  }

  @Test func slopeAndBandwidthParametersMatchEquivalentQ() throws {
    let lsSlope = try makeCoeffs(type: .lowshelf, freq: 200.0, gain: 6.0, slope: 12.0)
    let lsQ = try makeCoeffs(type: .lowshelf, freq: 200.0, q: 1.0, gain: 6.0)
    #expect(abs(lsSlope.b0 - lsQ.b0) < 5e-3)

    let bpBW = try makeCoeffs(type: .bandpass, freq: 1000.0, bandwidth: 1.0)
    let bpQ = try makeCoeffs(type: .bandpass, freq: 1000.0, q: 1.414213562)
    #expect(abs(bpBW.b0 - bpQ.b0) < 1e-3)

    let notchBW = try makeCoeffs(type: .notch, freq: 1000.0, bandwidth: 1.0)
    let notchQ = try makeCoeffs(type: .notch, freq: 1000.0, q: 1.414213562)
    #expect(abs(notchBW.b0 - notchQ.b0) < 1e-3)
  }

  @Test func rejectsOutOfRangeParameters() {
    #expect(throws: Error.self) {
      _ = try makeCoeffs(type: .lowpass, freq: 0.0, q: 0.7)
    }
    #expect(throws: Error.self) {
      _ = try makeCoeffs(type: .lowpass, freq: fs / 2.0, q: 0.7)
    }
    #expect(throws: Error.self) {
      _ = try makeCoeffs(type: .peaking, freq: 1000.0, q: 0.0, gain: 3.0)
    }
    #expect(throws: Error.self) {
      _ = try makeCoeffs(type: .lowshelf, freq: 200.0, gain: 3.0, slope: -1.0)
    }
  }
}

// MARK: - BiquadCascade

// MARK: - Free, GeneralNotch, LinkwitzTransform

@Suite struct BiquadSpecialTypeTests {
  private let fs = 48000

  private func coefficients(_ params: BiquadParameters, sampleRate: Int? = nil) throws
    -> BiquadCoefficients
  {
    let rate = sampleRate ?? fs
    try params.validate(sampleRate: rate)
    return try BiquadFilter.computeCoefficients(params, sampleRate: rate)
  }

  private func expectInvalid(_ params: BiquadParameters, sampleRate: Int = 48000) {
    #expect(throws: (any Error).self) { try params.validate(sampleRate: sampleRate) }
  }

  @Test func freeUsesTheCoefficientsAsGiven() throws {
    let params = BiquadParameters(type: .free, a1: -1.5, a2: 0.6, b0: 0.9, b1: -1.6, b2: 0.75)
    // No sample rate needed.
    let c = try coefficients(params, sampleRate: 0)
    #expect(c == BiquadCoefficients(b0: 0.9, b1: -1.6, b2: 0.75, a1: -1.5, a2: 0.6))
  }

  @Test func freeNeedsEveryCoefficientAndStability() {
    expectInvalid(BiquadParameters(type: .free, a1: -1.5, a2: 0.6, b0: 0.9, b1: -1.6))
    expectInvalid(BiquadParameters(type: .free, a1: -2.5, a2: 1.2, b0: 1, b1: 0, b2: 0))
    expectInvalid(BiquadParameters(type: .free, a1: .nan, a2: 0, b0: 1, b1: 0, b2: 0))
  }

  @Test func generalNotchValidation() {
    expectInvalid(BiquadParameters(type: .generalNotch, freqZero: 1000, freqPole: 1400))
    expectInvalid(BiquadParameters(type: .generalNotch, freqZero: 1000, freqPole: 1400, qPole: 0))
    expectInvalid(BiquadParameters(type: .generalNotch, freqZero: 0, freqPole: 1400, qPole: 1))
    expectInvalid(BiquadParameters(type: .generalNotch, freqZero: 1000, freqPole: 24000, qPole: 1))
  }

  @Test func linkwitzTransformValidation() {
    expectInvalid(BiquadParameters(type: .linkwitzTransform, freqActual: 55, qActual: 0.9, freqTarget: 28))
    expectInvalid(
      BiquadParameters(
        type: .linkwitzTransform, freqActual: 55, qActual: 0, freqTarget: 28, qTarget: 0.6))
    expectInvalid(
      BiquadParameters(
        type: .linkwitzTransform, freqActual: 30000, qActual: 0.9, freqTarget: 28, qTarget: 0.6))
  }

  @Test func newTypesRoundTripThroughJSON() throws {
    let json = #"{"type":"GeneralNotch","freq_z":1000,"freq_p":1400,"q_p":0.8,"normalize_at_dc":true}"#
    let params = try JSONDecoder().decode(BiquadParameters.self, from: Data(json.utf8))
    #expect(params.freqZero == 1000 && params.freqPole == 1400 && params.qPole == 0.8)
    #expect(params.normalizeAtDC == true)
    let lt = #"{"type":"LinkwitzTransform","freq_act":55,"q_act":0.9,"freq_target":28,"q_target":0.6}"#
    let ltParams = try JSONDecoder().decode(BiquadParameters.self, from: Data(lt.utf8))
    #expect(ltParams.freqActual == 55 && ltParams.qTarget == 0.6)
    let again = try JSONDecoder().decode(
      BiquadParameters.self, from: JSONEncoder().encode(ltParams))
    #expect(again == ltParams)
  }
}

@Suite struct BiquadCascadeTests {

  /// Distinct, stable sections (lowpass, highpass, peaking, shelf, ...).
  private static let sections: [BiquadCoefficients] = {
    let params: [BiquadParameters] = [
      BiquadParameters(type: .lowpass, freq: 8000, q: 0.7),
      BiquadParameters(type: .highpass, freq: 30, q: 0.5),
      BiquadParameters(type: .peaking, freq: 1000, gain: 6, q: 2),
      BiquadParameters(type: .lowshelf, freq: 120, gain: -4, slope: 12),
      BiquadParameters(type: .highshelf, freq: 6000, gain: 3, slope: 6),
      BiquadParameters(type: .peaking, freq: 250, gain: -9, q: 4),
      BiquadParameters(type: .highpass, freq: 60, q: 0.707),
      BiquadParameters(type: .peaking, freq: 3800, gain: 2, q: 1.4),
    ]
    return params.map { BiquadCoefficients.compute(parameters: $0, sampleRate: 48000)! }
  }()

  private func noise(_ frames: Int, seed: UInt64) -> [Sample] {
    var state = seed
    return (0..<frames).map { _ in
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return Sample(Int64(bitPattern: state >> 11) % 2000) / 1000.0 - 1.0
    }
  }

  @Test(arguments: 1...8)
  func MatchesSequentialSectionsExactly(count: Int) {
    var cascade = BiquadCascade(BiquadFilter(coefficients: Self.sections[0]))
    for c in Self.sections[1..<count] {
      let appended = cascade.append(BiquadFilter(coefficients: c))
      #expect(appended)
    }
    var separate = Self.sections[0..<count].map { BiquadFilter(coefficients: $0) }

    // Several chunks, including an odd length, so state carries over.
    for (i, frames) in [128, 77, 128].enumerated() {
      let input = noise(frames, seed: UInt64(i + 1))
      var merged = input
      cascade.process(waveform: &merged)
      var reference = input
      for k in separate.indices { separate[k].process(waveform: &reference) }
      #expect(merged == reference)
    }
  }

  @Test(arguments: [2, 4], 1...8)
  func LanesMatchPerChannelCascadesExactly(lanes: Int, count: Int) {
    // Each lane gets its own section order, so lanes can't be swapped.
    func cascade(lane: Int) -> BiquadCascade {
      let order = (0..<count).map { Self.sections[($0 + lane) % Self.sections.count] }
      var cascade = BiquadCascade(BiquadFilter(coefficients: order[0]))
      for c in order.dropFirst() { _ = cascade.append(BiquadFilter(coefficients: c)) }
      return cascade
    }
    var reference = (0..<lanes).map(cascade(lane:))
    var cascades = InlineArray<4, BiquadCascade>(repeating: reference[0])
    for lane in 0..<lanes { cascades[lane] = reference[lane] }

    // Five channels of 160 frames; the lanes use channels out of order and
    // leave one alone. Chunks shorter than the skew depth included.
    let stride = 160
    let channels = [3, 0, 4, 1].prefix(lanes)
    var starts = InlineArray<4, Int>(repeating: 0)
    for (lane, channel) in channels.enumerated() { starts[lane] = channel * stride }
    for (i, frames) in [128, 1, 2, 3, 77, 160].enumerated() {
      var buffer = noise(5 * stride, seed: UInt64(i + 1))
      var expected = buffer
      for (lane, channel) in channels.enumerated() {
        var samples = Array(expected[(channel * stride)..<(channel * stride + frames)])
        reference[lane].process(waveform: &samples)
        expected.replaceSubrange((channel * stride)..<(channel * stride + frames), with: samples)
      }
      var span = buffer.mutableSpan
      BiquadCascade.process(
        lanes: &cascades, count: lanes, starts: starts, frames: frames, samples: &span)
      #expect(buffer == expected, "chunk \(i), \(frames) frames")
      for lane in 0..<lanes {
        let state = { (c: BiquadCascade) in c.sections.flatMap { [$0.delayLine.0, $0.delayLine.1] } }
        #expect(state(cascades[lane]) == state(reference[lane]))
      }
    }
  }

  @Test func AppendStopsAtCapacity() {
    var cascade = BiquadCascade(BiquadFilter(coefficients: .passthrough))
    for _ in 1..<BiquadCascade.capacity {
      let appended = cascade.append(BiquadFilter(coefficients: .passthrough))
      #expect(appended)
    }
    let overflow = cascade.append(BiquadFilter(coefficients: .passthrough))
    #expect(!overflow)
    #expect(cascade.count == BiquadCascade.capacity)
  }

  @Test func MergedPacksAdjacentBiquads() {
    let biquad = AnyFilter.biquads(BiquadCascade(BiquadFilter(coefficients: .passthrough)))
    let gain = AnyFilter.gain(GainFilter(parameters: GainParameters()))

    func shape(_ chain: [AnyFilter]) -> [String] {
      chain.map {
        if case .biquads(let c) = $0 { return "b\(c.count)" }
        return "x"
      }
    }

    #expect(shape(AnyFilter.merged(Array(repeating: biquad, count: 10))) == ["b8", "b2"])
    #expect(shape(AnyFilter.merged([biquad, biquad, gain, biquad])) == ["b2", "x", "b1"])
    #expect(shape(AnyFilter.merged([gain, gain])) == ["x", "x"])
    #expect(AnyFilter.merged([]).isEmpty)
  }
}
