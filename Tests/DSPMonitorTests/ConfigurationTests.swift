import Foundation
import Testing

@testable import DSPAudio
@testable import DSPConfig
@testable import DSPPipeline

private let stereo = StreamFormat(sampleRate: 48000, channels: 2)

private func expectError(
  _ body: () throws -> Void, sourceLocation: SourceLocation = #_sourceLocation,
  _ check: (ConfigError) -> Bool
) {
  do {
    try body()
    Issue.record("Expected an error", sourceLocation: sourceLocation)
  } catch let error as ConfigError {
    #expect(check(error), "unexpected \(error)", sourceLocation: sourceLocation)
  } catch {
    Issue.record("Expected ConfigError, got \(error)", sourceLocation: sourceLocation)
  }
}

private func pipelineError(_ text: String) -> (ConfigError) -> Bool {
  { if case .invalidPipeline(let msg) = $0 { msg.contains(text) } else { false } }
}

private func validationError(_ text: String) -> (ConfigError) -> Bool {
  { if case .validationError(let msg) = $0 { msg.contains(text) } else { false } }
}

private func config(
  filters: [String: FilterConfig]? = nil, mixers: [String: MixerConfig]? = nil,
  pipeline: [DSPConfig.PipelineStep]
) -> DSPConfiguration {
  DSPConfiguration(filters: filters, mixers: mixers, pipeline: pipeline)
}

@Suite struct ConfigurationTests {

  // MARK: - Device section

  @Test func parsesDeviceSection() throws {
    let config = try ConfigLoader.parse(
      json: #"""
        {
          "device": {
            "name": "USB DAC", "chunksize": 512,
            "silence_threshold": -70, "silence_timeout": 3
          }
        }
        """#)
    #expect(config.device.name == "USB DAC")
    #expect(config.device.chunksize == 512)
    #expect(config.device.silenceThreshold == -70)
    #expect(config.device.silenceTimeout == 3)
  }

  @Test func deviceSectionIsOptional() throws {
    let config = try ConfigLoader.parse(json: "{}")
    #expect(config.device == DeviceSettings())
    #expect(config.device.name == nil)
    #expect(config.device.chunksize == nil)
    #expect(config.device.chunkFrames == DeviceSettings.defaultChunkSize)
  }

  @Test func unsetChunkSizeIsNotWritten() throws {
    let data = try JSONEncoder().encode(DeviceSettings(name: "DAC"))
    #expect(!String(decoding: data, as: UTF8.self).contains("chunksize"))
  }

  @Test func emptyDeviceNameMeansDefaultDevice() throws {
    let config = try ConfigLoader.parse(json: #"{ "device": { "name": "" } }"#)
    #expect(config.device.name == nil)
  }

  @Test func legacyDevicesSectionIsRejected() {
    expectError({
      _ = try ConfigLoader.parse(
        json: #"{ "devices": { "samplerate": 44100, "chunksize": 1024 } }"#)
    }) {
      if case .parseError(let msg) = $0 { msg.contains("device") } else { false }
    }
  }

  @Test func deviceSettingsRoundTrip() throws {
    var original = DSPConfiguration(device: DeviceSettings(name: "DAC", chunksize: 256))
    original.pipeline = []
    let data = try JSONEncoder().encode(original)
    let decoded = try JSONDecoder().decode(DSPConfiguration.self, from: data)
    #expect(decoded.device == original.device)
    #expect(!String(decoding: data, as: UTF8.self).contains("samplerate"))
  }

  @Test func ParseInvalidJSON() {
    expectError({ _ = try ConfigLoader.parse(json: #"{ "device": { "chunksize": 1024 "#) }) {
      if case .parseError = $0 { true } else { false }
    }
  }

  @Test func ValidateChunkSize() {
    expectError({
      try ConfigLoader.validate(DSPConfiguration(device: DeviceSettings(chunksize: 0)))
    }, validationError("Chunk size must be positive"))
  }

  @Test func ValidateSilenceTimeout() {
    expectError({
      try ConfigLoader.validate(
        DSPConfiguration(device: DeviceSettings(silenceThreshold: -60, silenceTimeout: -1)))
    }, validationError("Silence timeout"))
  }

  @Test func ValidateDeviceFormat() {
    expectError({
      try ConfigLoader.validate(
        DSPConfiguration(), for: StreamFormat(sampleRate: 0, channels: 2))
    }, validationError("not usable"))
    expectError({
      try ConfigLoader.validate(
        DSPConfiguration(), for: StreamFormat(sampleRate: 48000, channels: 0))
    }, validationError("not usable"))
  }

  // MARK: - Pipeline steps (format independent)

  @Test func ValidatePipelineFilterMissingNames() {
    expectError({
      try ConfigLoader.validate(config(pipeline: [PipelineStep(type: .filter, channel: 0)]))
    }, pipelineError("must have 'names'"))
  }

  @Test func filterStepWithoutChannelsAppliesToAll() throws {
    let c = config(
      filters: ["g": .gain(GainParameters())],
      pipeline: [PipelineStep(type: .filter, names: ["g"])])
    try ConfigLoader.validate(c)
    try ConfigLoader.validate(c, for: StreamFormat(sampleRate: 44100, channels: 6))
  }

  @Test func ValidatePipelineFilterUndefined() {
    expectError({
      try ConfigLoader.validate(
        config(pipeline: [PipelineStep(type: .filter, channel: 0, names: ["undefined_filter"])]))
    }, pipelineError("referenced in pipeline but not defined"))
  }

  @Test func ValidatePipelineMixerMissingName() {
    expectError({
      try ConfigLoader.validate(config(pipeline: [PipelineStep(type: .mixer)]))
    }, pipelineError("must have 'name'"))
  }

  @Test func ValidatePipelineMixerUndefined() {
    expectError({
      try ConfigLoader.validate(
        config(pipeline: [PipelineStep(type: .mixer, name: "undefined_mixer")]))
    }, pipelineError("referenced in pipeline but not defined"))
  }

  // MARK: - Channel walk (against the device format)

  @Test func channelCountIsOnlyCheckedAgainstADevice() throws {
    let c = config(
      filters: ["g": .gain(GainParameters())],
      pipeline: [PipelineStep(type: .filter, channel: 2, names: ["g"])])
    try ConfigLoader.validate(c)
    try ConfigLoader.validate(c, for: StreamFormat(sampleRate: 48000, channels: 4))
    expectError({ try ConfigLoader.validate(c, for: stereo) },
      pipelineError("references channel 2 but pipeline only has 2"))
  }

  @Test func ValidatePipelineMixerInputMismatch() {
    let c = config(
      mixers: ["m": MixerConfig(channelsIn: 3, channelsOut: 2, mapping: [])],
      pipeline: [PipelineStep(type: .mixer, name: "m")])
    expectError({ try ConfigLoader.validate(c, for: stereo) },
      pipelineError("expects 3 input channel(s) but pipeline has 2"))
  }

  @Test func ValidatePipelineOutputMismatch() {
    let c = config(
      mixers: ["m": MixerConfig(channelsIn: 2, channelsOut: 3, mapping: [])],
      pipeline: [PipelineStep(type: .mixer, name: "m")])
    expectError({ try ConfigLoader.validate(c, for: stereo) },
      pipelineError("outputs 3 channel(s) but the device has 2"))
  }

  @Test func mixerRoundTripBackToDeviceChannels() throws {
    let up = MixerConfig(
      channelsIn: 2, channelsOut: 4,
      mapping: (0..<4).map { MixerMapping(dest: $0, sources: [MixerSource(channel: $0 % 2)]) })
    let down = MixerConfig(
      channelsIn: 4, channelsOut: 2,
      mapping: (0..<2).map { MixerMapping(dest: $0, sources: [MixerSource(channel: $0)]) })
    let c = config(
      filters: ["g": .gain(GainParameters())],
      mixers: ["up": up, "down": down],
      pipeline: [
        PipelineStep(type: .mixer, name: "up"),
        PipelineStep(type: .filter, channel: 3, names: ["g"]),
        PipelineStep(type: .mixer, name: "down"),
      ])
    try ConfigLoader.validate(c, for: stereo)
  }

  @Test func ValidatePipelineBypassedStep() throws {
    // Channel 2 is out of range, but the step is bypassed.
    let c = config(
      filters: ["g": .gain(GainParameters())],
      pipeline: [PipelineStep(type: .filter, channel: 2, names: ["g"], bypassed: true)])
    try ConfigLoader.validate(c, for: stereo)
  }

  @Test func ConfigErrorDescription() {
    #expect(ConfigError.parseError("test").description == "Parse error: test")
    #expect(ConfigError.validationError("test").description == "Validation error: test")
    #expect(ConfigError.invalidFilter("test").description == "Invalid filter: test")
    #expect(ConfigError.invalidMixer("test").description == "Invalid mixer: test")
    #expect(ConfigError.invalidPipeline("test").description == "Invalid pipeline: test")
  }

  @Test func MixerValidatorDestOutOfRange() {
    let mapping = MixerMapping(dest: 2, sources: [])  // Dest 2 >= channelsOut 2
    let mixer = MixerConfig(channelsIn: 2, channelsOut: 2, mapping: [mapping])
    do {
      try mixer.validate()
      Issue.record("Expected error to be thrown")
    } catch {
      guard case ConfigError.invalidMixer(let msg) = error else {
        Issue.record("Expected invalidMixer, got \(error)")
        return
      }
      #expect(msg.contains("mixer dest 2 >= channels_out 2"))

    }
  }

  @Test func MixerValidatorDuplicateDest() {
    let mapping1 = MixerMapping(dest: 0, sources: [])
    let mapping2 = MixerMapping(dest: 0, sources: [])
    let mixer = MixerConfig(channelsIn: 2, channelsOut: 2, mapping: [mapping1, mapping2])
    do {
      try mixer.validate()
      Issue.record("Expected error to be thrown")
    } catch {
      guard case ConfigError.invalidMixer(let msg) = error else {
        Issue.record("Expected invalidMixer, got \(error)")
        return
      }
      #expect(msg.contains("mixer dest 0 mapped more than once"))

    }
  }

  @Test func MixerValidatorSourceOutOfRange() {
    let source = MixerSource(channel: 2)  // Source 2 >= channelsIn 2
    let mapping = MixerMapping(dest: 0, sources: [source])
    let mixer = MixerConfig(channelsIn: 2, channelsOut: 2, mapping: [mapping])
    do {
      try mixer.validate()
      Issue.record("Expected error to be thrown")
    } catch {
      guard case ConfigError.invalidMixer(let msg) = error else {
        Issue.record("Expected invalidMixer, got \(error)")
        return
      }
      #expect(msg.contains("mixer source channel 2 >= channels_in 2"))

    }
  }

  @Test func MixerValidatorDuplicateSource() {
    let source1 = MixerSource(channel: 0)
    let source2 = MixerSource(channel: 0)
    let mapping = MixerMapping(dest: 0, sources: [source1, source2])
    let mixer = MixerConfig(channelsIn: 2, channelsOut: 2, mapping: [mapping])
    do {
      try mixer.validate()
      Issue.record("Expected error to be thrown")
    } catch {
      guard case ConfigError.invalidMixer(let msg) = error else {
        Issue.record("Expected invalidMixer, got \(error)")
        return
      }
      #expect(msg.contains("mixer source channel 0 listed more than once for dest 0"))

    }
  }

  @Test func ValidateInvalidFilterConfig() {
    var params = GainParameters()
    params.gain = 200.0  // Invalid (>150)
    let filter = FilterConfig.gain(params)
    let config = DSPConfiguration(
      device: DeviceSettings(chunksize: 1024))
    var fullConfig = config
    fullConfig.filters = ["mygain": filter]
    do {
      _ = try ConfigLoader.validate(fullConfig)
      Issue.record("Expected error to be thrown")
    } catch {
      guard case ConfigError.invalidFilter(let msg) = error else {
        Issue.record("Expected invalidFilter, got \(error)")
        return
      }
      #expect(msg.contains("gain must be in (-150, 150)"))

    }
  }

  @Test func ValidateInvalidMixerConfig() {
    let mapping = MixerMapping(dest: 5, sources: [])  // Invalid (dest >= channelsOut)
    let mixer = MixerConfig(channelsIn: 2, channelsOut: 2, mapping: [mapping])
    let config = DSPConfiguration(
      device: DeviceSettings(chunksize: 1024))
    var fullConfig = config
    fullConfig.mixers = ["mymixer": mixer]
    do {
      _ = try ConfigLoader.validate(fullConfig)
      Issue.record("Expected error to be thrown")
    } catch {
      guard case ConfigError.invalidMixer(let msg) = error else {
        Issue.record("Expected invalidMixer, got \(error)")
        return
      }
      #expect(msg.contains("mixer dest 5 >= channels_out 2"))

    }
  }
}
