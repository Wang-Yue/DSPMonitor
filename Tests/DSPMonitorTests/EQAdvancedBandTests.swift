// EQAdvancedBandTests - Free, general notch and Linkwitz transform EQ bands

import Foundation
import Testing

@testable import DSPConfig
import DSPFilters
@testable import DSPMonitor

private func advancedBands() -> [EQBand] {
  let free = EQBand(type: .free)
  (free.b0, free.b1, free.b2, free.a1, free.a2) = (0.5, 0.25, 0.125, -0.5, 0.25)
  let notch = EQBand(type: .generalNotch)
  (notch.freqNotch, notch.freqPole, notch.qPole, notch.normalizeAtDc) = (1000, 1400, 0.9, false)
  let lt = EQBand(type: .linkwitzTransform)
  (lt.freqAct, lt.qAct, lt.freqTarget, lt.qTarget) = (55, 0.7, 28, 0.5)
  return [free, notch, lt]
}

@Suite struct EQAdvancedBandTests {

  @Test func bandsMapToTheirOwnParameters() {
    let p = advancedBands().map(\.biquadParameters)
    #expect(p[0].type == .free)
    #expect([p[0].b0, p[0].b1, p[0].b2, p[0].a1, p[0].a2] == [0.5, 0.25, 0.125, -0.5, 0.25])
    #expect(p[0].freq == nil)
    #expect(p[1].type == .generalNotch)
    #expect(p[1].freqZero == 1000 && p[1].freqPole == 1400 && p[1].qPole == 0.9)
    #expect(p[1].normalizeAtDC == false)
    #expect(p[2].type == .linkwitzTransform)
    #expect(p[2].freqActual == 55 && p[2].qActual == 0.7)
    #expect(p[2].freqTarget == 28 && p[2].qTarget == 0.5)
  }

  @Test func parametersValidateAndPlotLikeTheFilter() throws {
    for band in advancedBands() {
      let params = band.biquadParameters
      try params.validate(sampleRate: 48_000)
      let coeffs = try #require(BiquadCoefficients.compute(parameters: params, sampleRate: 48_000))
      for f in [30.0, 300, 10_000] {
        #expect(
          abs(band.response(atFreq: f, sampleRate: 48_000)
            - coeffs.gainDB(atFreqHz: f, sampleRate: 48_000)) < 1e-9)
      }
    }
  }

  @Test func csvRoundTripKeepsTheTypeAndParameters() throws {
    let preset = EQPreset(name: "x", preampGain: -3, bands: advancedBands())
    let parsed = try #require(EQPreset.fromCSV(preset.toCSV()))
    #expect(parsed.bands.map(\.type) == [.free, .generalNotch, .linkwitzTransform])
    for (a, b) in zip(preset.bands, parsed.bands) {
      #expect(a.biquadParameters == b.biquadParameters)
    }
  }

  @MainActor @Test func measurementConversionRoundTrips() throws {
    for band in advancedBands() {
      let back = try #require(MeasurementSession.eqBand(from: band.biquadParameters))
      #expect(back.biquadParameters == band.biquadParameters)
    }
  }

  @Test func peakingBandwidthIsPassedThrough() {
    let band = EQBand(type: .peaking, freq: 500, gain: 4, q: 1)
    band.bandwidth = 1.5
    band.useBandwidth = true
    let p = band.biquadParameters
    #expect(p.bandwidth == 1.5 && p.q == nil)
  }

  @Test func handleMovesTheTypesMainFrequency() {
    let bands = advancedBands()
    bands[1].handleFreq = 800
    bands[2].handleFreq = 25
    #expect(bands[1].freqNotch == 800 && bands[1].freq == 1000)
    #expect(bands[2].freqTarget == 25)
  }
}
