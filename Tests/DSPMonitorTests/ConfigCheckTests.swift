// The offline configuration check behind `dspmonitor --check` and the
// Windows package's Check.cmd.

import Testing

@testable import DSPConfig
@testable import DSPPipeline

private let stereo48k = StreamFormat(sampleRate: 48000, channels: 2)
private let stereo96k = StreamFormat(sampleRate: 96000, channels: 2)

private func config(filters: String, pipeline: String) -> String {
  #"{"filters":{\#(filters)},"pipeline":[\#(pipeline)]}"#
}

@Suite struct ConfigCheckTests {
  @Test func validConfigPassesAtEveryFormat() {
    let json = config(
      filters: #""g":{"type":"Gain","parameters":{"gain":-6}}"#,
      pipeline: #"{"type":"Filter","channels":[0,1],"names":["g"]}"#)
    let check = ConfigCheck(json: json)
    #expect(check.passed)
    #expect(check.problem == nil)
    #expect(check.results.map(\.format) == ConfigCheck.defaultFormats)
    #expect(check.description.hasSuffix("Valid."))
  }

  @Test func unparsableConfigIsInvalidEverywhere() {
    let check = ConfigCheck(json: #"{"filters":"#)
    #expect(!check.passed)
    #expect(check.results.isEmpty)
    #expect(check.description.hasPrefix("Invalid: "))
  }

  @Test func undefinedFilterIsReported() {
    let json = config(filters: "", pipeline: #"{"type":"Filter","names":["missing"]}"#)
    let check = ConfigCheck(json: json)
    #expect(check.problem?.contains("'missing'") == true)
  }

  /// A 30 kHz peak is above Nyquist at 48 kHz but not at 96 kHz: only
  /// building the pipeline finds that.
  @Test func rateDependentLimitsAreCheckedPerFormat() throws {
    let json = config(
      filters: #""p":{"type":"Biquad","parameters":{"type":"Peaking","freq":30000,"q":1,"gain":3}}"#,
      pipeline: #"{"type":"Filter","names":["p"]}"#)
    let check = ConfigCheck(json: json, formats: [stereo48k, stereo96k])
    try #require(check.results.count == 2, "\(check)")
    #expect(!check.passed)
    let problems = check.results.map(\.problem)
    #expect(problems[0]?.contains("Nyquist") == true)
    #expect(problems[1] == nil)
    #expect(check.description.contains("96000 Hz, 2 ch: OK"))
  }

  @Test func channelWalkIsCheckedPerFormat() throws {
    let json = config(filters: #""g":{"type":"Gain","parameters":{"gain":0}}"#,
      pipeline: #"{"type":"Filter","channels":[5],"names":["g"]}"#)
    let surround = StreamFormat(sampleRate: 48000, channels: 6)
    let check = ConfigCheck(json: json, formats: [stereo48k, surround])
    try #require(check.results.count == 2, "\(check)")
    #expect(check.results[0].problem != nil)
    #expect(check.results[1].problem == nil)
  }

  /// `g_$samplerate$` becomes a second `g_48000` at 48 kHz only.
  @Test func tokensResolvePerFormat() throws {
    let json = config(
      filters: #""g_$samplerate$":{"type":"Gain","parameters":{"gain":0}},"g_48000":{"type":"Gain","parameters":{"gain":0}}"#,
      pipeline: #"{"type":"Filter","names":["g_48000"]}"#)
    let check = ConfigCheck(json: json, formats: [stereo48k, stereo96k])
    try #require(check.results.count == 2, "\(check)")
    #expect(check.results[0].problem?.contains("g_48000") == true)
    #expect(check.results[1].problem == nil)
  }

  @Test func missingConvFileIsReported() throws {
    let json = config(
      filters: #""fir":{"type":"Conv","parameters":{"type":"Raw","filename":"/nonexistent/ir.raw","format":"F32_LE"}}"#,
      pipeline: #"{"type":"Filter","names":["fir"]}"#)
    let check = ConfigCheck(json: json, formats: [stereo48k])
    try #require(check.results.count == 1, "\(check)")
    #expect(check.results[0].problem?.contains("ir.raw") == true)
  }

  @Test func rateLists() {
    #expect(ConfigCheck.rates("44100,48000") == [44100, 48000])
    #expect(ConfigCheck.rates("48000") == [48000])
    #expect(ConfigCheck.rates("") == nil)
    #expect(ConfigCheck.rates("48000,") == nil)
    #expect(ConfigCheck.rates("48k") == nil)
    #expect(ConfigCheck.rates("0") == nil)
  }
}
