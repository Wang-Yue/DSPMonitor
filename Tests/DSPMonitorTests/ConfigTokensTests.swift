// `$samplerate$` and `$channels$` in names and filenames.

import Foundation
import Testing

@testable import DSPAudio
@testable import DSPConfig
@testable import DSPPipeline

private let cd = StreamFormat(sampleRate: 44100, channels: 2)
private let surround = StreamFormat(sampleRate: 48000, channels: 6)

private func step(_ names: [String]) -> DSPConfig.PipelineStep {
  PipelineStep(type: .filter, names: names)
}

@Suite struct ConfigTokensTests {
  @Test func namesAndReferencesAreResolved() throws {
    let config = DSPConfiguration(
      filters: ["g_$samplerate$": .gain(GainParameters(gain: -3))],
      mixers: ["m_$channels$": MixerConfig(channelsIn: 2, channelsOut: 2, mapping: [])],
      pipeline: [step(["g_$samplerate$"]), PipelineStep(type: .mixer, name: "m_$channels$")])
    let resolved = try config.resolvingTokens(for: cd)
    #expect(Set(resolved.filters!.keys) == ["g_44100"])
    #expect(Set(resolved.mixers!.keys) == ["m_2"])
    #expect(resolved.pipeline?[0].names == ["g_44100"])
    #expect(resolved.pipeline?[1].name == "m_2")
  }

  @Test func filenamesAreResolved() throws {
    let conv = ConvParameters(
      type: .raw, filename: "/ir/$channels$ch/room_$samplerate$.raw", format: "FLOAT64LE")
    let config = DSPConfiguration(filters: ["fir": .conv(conv)], pipeline: [step(["fir"])])
    guard case .conv(let p) = try config.resolvingTokens(for: surround).filters?["fir"] else {
      Issue.record("conv filter missing")
      return
    }
    #expect(p.filename == "/ir/6ch/room_48000.raw")
  }

  @Test func configWithoutTokensIsUnchanged() throws {
    let config = DSPConfiguration(
      filters: ["g": .gain(GainParameters())], pipeline: [step(["g"])])
    #expect(!config.usesFormatTokens)
    #expect(try config.resolvingTokens(for: cd) == config)
  }

  @Test func collidingNamesAreRejected() {
    let config = DSPConfiguration(
      filters: [
        "g_$samplerate$": .gain(GainParameters()), "g_44100": .gain(GainParameters()),
      ],
      pipeline: [step(["g_44100"])])
    #expect(throws: ConfigError.self) { try config.resolvingTokens(for: cd) }
    #expect(throws: ConfigError.self) { try ConfigLoader.validate(config, for: cd) }
    #expect(throws: Never.self) {
      try ConfigLoader.validate(config, for: StreamFormat(sampleRate: 48000, channels: 2))
    }
  }

  @Test func channelWalkUsesResolvedNames() throws {
    let up = MixerConfig(
      channelsIn: 2, channelsOut: 4,
      mapping: (0..<4).map { MixerMapping(dest: $0, sources: [MixerSource(channel: $0 % 2)]) })
    let down = MixerConfig(
      channelsIn: 4, channelsOut: 2,
      mapping: (0..<2).map { MixerMapping(dest: $0, sources: [MixerSource(channel: $0)]) })
    // Only the 2-channel mixer pair exists, so only a 2-channel device fits.
    let config = DSPConfiguration(
      mixers: ["up_2": up, "down_2": down],
      pipeline: [
        PipelineStep(type: .mixer, name: "up_$channels$"),
        PipelineStep(type: .mixer, name: "down_$channels$"),
      ])
    try ConfigLoader.validate(config.resolvingTokens(for: cd))
    try ConfigLoader.validate(config, for: cd)
    // At 6 channels the steps name mixers that don't exist.
    #expect(throws: ConfigError.self) { try ConfigLoader.validate(config, for: surround) }
  }

  /// One impulse response per rate: each pipeline picks up its own file.
  @Test func pipelineLoadsTheFileForItsRate() throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("tokens-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try "1.0\n".write(
      to: dir.appendingPathComponent("ir_44100.txt"), atomically: true, encoding: .utf8)
    try "0.5\n".write(
      to: dir.appendingPathComponent("ir_48000.txt"), atomically: true, encoding: .utf8)

    let conv = ConvParameters(
      type: .raw, filename: dir.path + "/ir_$samplerate$.txt", format: "TEXT")
    let config = DSPConfiguration(
      device: DeviceSettings(chunksize: 64), filters: ["fir_$samplerate$": .conv(conv)],
      pipeline: [step(["fir_$samplerate$"])])
    try ConfigLoader.validate(config)

    for (rate, gain) in [(44100, 1.0), (48000, 0.5)] {
      var pipeline = try Pipeline(
        config: config, format: StreamFormat(sampleRate: rate, channels: 1),
        processingParams: ProcessingParameters())
      var input = AudioChunk(frames: 64, channels: 1)
      input[0, 0] = 1
      var output = AudioChunk(frames: 64, channels: 1)
      try pipeline.process(input: input, into: &output)
      #expect(abs(output[0, 0] - gain) < 1e-9, "at \(rate) Hz")
    }

    // A rate with no file fails to build.
    #expect(throws: (any Error).self) {
      try Pipeline(
        config: config, format: StreamFormat(sampleRate: 96000, channels: 1),
        processingParams: ProcessingParameters())
    }
  }
}
