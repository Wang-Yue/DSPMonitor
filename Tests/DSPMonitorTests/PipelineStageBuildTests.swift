// App pipeline stages: generated configs, channel routing, naming and persistence.

import Foundation
import Testing

@testable import DSPAudio
@testable import DSPConfig
import DSPFilters
@testable import DSPMonitor
@testable import DSPPipeline

private let rate = 48000
private let frames = 1024

@MainActor
private func config(_ store: PipelineStore, channels: Int) -> DSPConfiguration {
  let built = store.build(channels: channels)
  var config = DSPConfiguration(device: DeviceSettings(chunksize: frames))
  if !built.filters.isEmpty { config.filters = built.filters }
  if !built.mixers.isEmpty { config.mixers = built.mixers }
  if !built.steps.isEmpty { config.pipeline = built.steps }
  return config
}

@MainActor
private func store(
  _ stages: [PipelineStage], presets: [EQPreset] = [], convPresets: [ConvolutionPreset] = []
) -> PipelineStore {
  let store = PipelineStore()
  store.stages = stages
  store.eqPresets = presets
  store.convPresets = convPresets
  return store
}

/// Writes `taps` as an `F64_LE` file and returns its path.
private func writeIR(_ taps: [Double], name: String) throws -> String {
  let url = FileManager.default.temporaryDirectory
    .appendingPathComponent("stage-ir-\(name)-\(UUID().uuidString).f64")
  try Data(ConvolutionImportService.float64LittleEndian(taps)).write(to: url)
  return url.path
}

/// A preset whose impulse response scales by `gain` at every rate.
private func convPreset(gain: Double = 0.5) throws -> ConvolutionPreset {
  let path = try writeIR([gain], name: "gain")
  return ConvolutionPreset(
    name: "Gain", irPaths: [44100: path, 48000: path], taps: 1, kindLabel: "Imported")
}

private func stage(_ type: StageType, configure: (PipelineStage) -> Void = { _ in })
  -> PipelineStage
{
  let stage = PipelineStage(type: type, isEnabled: true)
  configure(stage)
  return stage
}

/// A sine per channel at `freqs[ch]` (0 means silence), for chunk `index`.
private func sineChunk(_ index: Int, freqs: [Double]) -> AudioChunk {
  var chunk = AudioChunk(frames: frames, channels: freqs.count)
  for (ch, freq) in freqs.enumerated() where freq > 0 {
    for t in 0..<frames {
      let n = Double(index * frames + t)
      chunk[ch, t] = 0.5 * sin(2 * .pi * freq * n / Double(rate))
    }
  }
  return chunk
}

/// Runs `chunks` chunks through the configured pipeline and returns the last
/// input and output, after the filters have settled.
private func run(_ config: DSPConfiguration, freqs: [Double], chunks: Int = 8) throws
  -> (input: AudioChunk, output: AudioChunk)
{
  let format = StreamFormat(sampleRate: rate, channels: freqs.count)
  try ConfigLoader.validate(config, for: format)
  var pipeline = try Pipeline(
    config: config, format: format, processingParams: ProcessingParameters())
  var input = sineChunk(0, freqs: freqs)
  var output = AudioChunk(frames: frames, channels: pipeline.outputChannels)
  for i in 0..<chunks {
    input = sineChunk(i, freqs: freqs)
    try pipeline.process(input: input, into: &output)
  }
  return (input, output)
}

private func rms(_ chunk: AudioChunk, _ ch: Int) -> Double {
  var sum = 0.0
  for t in 0..<chunk.validFrames { sum += Double(chunk[ch, t] * chunk[ch, t]) }
  return (sum / Double(max(1, chunk.validFrames))).squareRoot()
}

private func maxDifference(_ a: AudioChunk, _ aCh: Int, _ b: AudioChunk, _ bCh: Int) -> Double {
  var worst = 0.0
  for t in 0..<a.validFrames { worst = max(worst, Double(abs(a[aCh, t] - b[bCh, t]))) }
  return worst
}

private func preset() -> EQPreset {
  EQPreset(
    name: "Test", preampGain: -3,
    bands: [
      EQBand(type: .peaking, freq: 100, gain: 3, q: 1),
      EQBand(type: .lowshelf, freq: 200, gain: -2, q: 0.7),
    ])
}

/// One of every stage type, configured so each one is active.
private func everyStage(
  presetID: UUID, convID: UUID? = nil, left: Int = 0, right: Int = 1
) -> [PipelineStage] {
  StageType.allCases.map { type in
    stage(type) { s in
      s.convPresetID = convID
      s.leftChannel = left
      s.rightChannel = right
      s.balancePosition = 0.3
      s.widthAmount = 0.5
      s.eqPresetID = presetID
      s.gainValue = -2
    }
  }
}

// MARK: - Generated configuration

@MainActor
@Suite struct StageConfigTests {

  @Test(arguments: [1, 2, 6])
  func everyStageBuildsAValidPipeline(channels: Int) throws {
    let eq = preset()
    let conv = try convPreset()
    let stages = everyStage(
      presetID: eq.id, convID: conv.id, left: channels > 2 ? 2 : 0, right: channels > 2 ? 3 : 1)
    let config = config(store(stages, presets: [eq], convPresets: [conv]), channels: channels)
    let (_, output) = try run(config, freqs: Array(repeating: 1000, count: channels))
    #expect(output.channels == channels)
  }

  @Test func eachStageAloneBuildsAValidPipeline() throws {
    let eq = preset()
    let conv = try convPreset()
    for type in StageType.allCases {
      let s = everyStage(presetID: eq.id, convID: conv.id).first { $0.type == type }!
      let config = config(store([s], presets: [eq], convPresets: [conv]), channels: 2)
      #expect(config.pipeline?.isEmpty == false, "\(type) produced no steps")
      _ = try run(config, freqs: [1000, 1500])
    }
  }

  @Test func inactiveStagesContributeNothing() {
    let stages = [
      PipelineStage(type: .gain),  // disabled
      stage(.balance),  // centred
      stage(.width),  // 100 %
      stage(.eq),  // no preset
      stage(.convolution),  // no preset
    ]
    let config = config(store(stages), channels: 2)
    #expect(config.pipeline == nil)
    #expect(config.filters == nil)
    #expect(config.mixers == nil)
  }

  @Test func namesDependOnTheStageIDOnly() {
    let gain = stage(.gain)
    let loudness = stage(.loudness)
    let first = config(store([gain, loudness]), channels: 2)
    gain.name = "Renamed"
    let reordered = config(store([loudness, gain]), channels: 2)
    #expect(Set(first.filters!.keys) == Set(reordered.filters!.keys))
    #expect(first.filters!.keys.allSatisfy { $0.hasPrefix("gain_") || $0.hasPrefix("loudness_") })
  }

  @Test func sameTypeStagesGetDistinctNames() {
    let a = stage(.gain) { $0.gainValue = -1 }
    let b = stage(.gain) { $0.gainValue = -2 }
    let config = config(store([a, b]), channels: 2)
    #expect(config.filters?.count == 2)
  }

  @Test func movingASliderIsAParameterChange() {
    let gain = stage(.gain)
    let balance = stage(.balance) { $0.balancePosition = 0.2 }
    let s = store([gain, balance])
    let before = config(s, channels: 2)
    gain.gainValue = -4
    #expect(ConfigChange.between(before, config(s, channels: 2)) == .filterParameters)
    let middle = config(s, channels: 2)
    balance.balancePosition = 0.4
    #expect(ConfigChange.between(middle, config(s, channels: 2)) == .mixerParameters)
  }

  @Test func filterStagesOnlyTouchTheirChannels() throws {
    let s = stage(.gain) {
      $0.gainValue = -6
      $0.channels = [1, 3, 9]  // 9 does not exist and is ignored
    }
    let (input, output) = try run(config(store([s]), channels: 4), freqs: [500, 600, 700, 800])
    #expect(maxDifference(input, 0, output, 0) == 0)
    #expect(maxDifference(input, 2, output, 2) == 0)
    #expect(abs(rms(output, 1) / rms(input, 1) - 0.501) < 0.01)
    #expect(abs(rms(output, 3) / rms(input, 3) - 0.501) < 0.01)
  }
}

// MARK: - Channel routing

@MainActor
@Suite struct StageChannelTests {

  @Test func stereoStagesPassOtherChannelsThrough() throws {
    for type in StageType.allCases where type.isStereoPair {
      let s = stage(type) {
        $0.leftChannel = 2
        $0.rightChannel = 4
        $0.balancePosition = 0.5
        $0.widthAmount = 0
      }
      let (input, output) = try run(
        config(store([s]), channels: 6), freqs: [300, 400, 500, 600, 700, 800])
      for ch in [0, 1, 3, 5] {
        #expect(maxDifference(input, ch, output, ch) < 1e-6, "\(type) changed channel \(ch)")
      }
    }
  }

  @Test func balanceAttenuatesTheResolvedPair() throws {
    let s = stage(.balance) {
      $0.leftChannel = 1
      $0.rightChannel = 0
      $0.balancePosition = 1  // fully right: "left" (channel 1) silent
    }
    let (input, output) = try run(config(store([s]), channels: 2), freqs: [500, 700])
    #expect(rms(output, 1) < 1e-9)
    #expect(maxDifference(input, 0, output, 0) < 1e-6)
  }

  @Test func overlappingPairBypassesTheStage() {
    let s = stage(.width) {
      $0.widthAmount = 0
      $0.leftChannel = 1
      $0.rightChannel = 1
    }
    #expect(config(store([s]), channels: 2).pipeline == nil)
  }

  @Test func mixerChangesTheChannelCountDownstream() throws {
    let mixer = stage(.mixer) {
      $0.mixerChannelsOut = 4
      $0.mixerMappings = (0..<4).map {
        MixerMapping(dest: $0, sources: [MixerSource(channel: $0 % 2, gain: 0)])
      }
    }
    let gain = stage(.gain) { $0.channels = [0, 1, 2, 3] }
    let s = store([mixer, gain])
    #expect(s.channelCount(beforeStageAtIndex: 1, captureChannels: 2) == 4)
    #expect(s.outputChannelCount(captureChannels: 2) == 4)

    // The four channels are folded back to the device's two.
    let config = config(s, channels: 2)
    #expect(config.pipeline?.last?.name == "output_fit")
    let (input, output) = try run(config, freqs: [500, 700])
    #expect(output.channels == 2)
    #expect(maxDifference(input, 0, output, 0) < 1e-6)
  }

  @Test func mixerSourcesBeyondTheInputAreDropped() throws {
    let mixer = stage(.mixer) {
      $0.mixerChannelsOut = 2
      $0.mixerMappings = [
        MixerMapping(dest: 0, sources: [MixerSource(channel: 0), MixerSource(channel: 5)]),
        MixerMapping(dest: 1, sources: [MixerSource(channel: 1)]),
      ]
    }
    _ = try run(config(store([mixer]), channels: 2), freqs: [500, 700])
  }

  @Test func narrowPipelineSilencesTheExtraDeviceChannels() throws {
    let mixer = stage(.mixer) {
      $0.mixerChannelsOut = 1
      $0.mixerMappings = [MixerMapping(dest: 0, sources: [MixerSource(channel: 0)])]
    }
    let (_, output) = try run(config(store([mixer]), channels: 2), freqs: [500, 700])
    #expect(output.channels == 2)
    #expect(rms(output, 1) == 0)
  }
}

// MARK: - Split width

@MainActor
@Suite struct SplitWidthTests {

  private func splitWidth(_ amount: Double) -> PipelineStage {
    stage(.splitWidth) {
      $0.splitWidthCrossover = 200
      $0.splitWidthAmount = amount
    }
  }

  /// Bin `k` of a chunk: a whole number of periods, so RMS is phase-independent.
  private static func bin(_ k: Int) -> Double { Double(k * rate) / Double(frames) }

  @Test(arguments: [1, 4, 42])
  func normalWidthKeepsTheLevel(bin k: Int) throws {
    // The crossover bands sum to an allpass, so the level is unchanged.
    let (input, output) = try run(
      config(store([splitWidth(1)]), channels: 2), freqs: [Self.bin(k), Self.bin(2 * k)],
      chunks: 16)
    for ch in 0..<2 {
      #expect(abs(rms(output, ch) / rms(input, ch) - 1) < 0.02)
    }
  }

  @Test func monoHighBandLeavesTheLowBandAlone() throws {
    // Left only: highs are shared equally, lows stay on the left.
    let high = try run(config(store([splitWidth(0)]), channels: 2), freqs: [5000, 0], chunks: 16)
    #expect(abs(rms(high.output, 0) - rms(high.output, 1)) < 0.01 * rms(high.input, 0))
    let low = try run(config(store([splitWidth(0)]), channels: 2), freqs: [30, 0], chunks: 16)
    #expect(rms(low.output, 1) < 0.05 * rms(low.input, 0))
  }
}

// MARK: - Persistence

@MainActor
@Suite struct StagePersistenceTests {

  private func roundTrip(_ stages: [PipelineStage]) throws -> [PipelineStage] {
    let data = try JSONEncoder().encode(stages.map { $0.toSnapshot() })
    let snapshots = try JSONDecoder().decode([PipelineStage.Snapshot].self, from: data)
    return PipelineStore.stages(from: snapshots)
  }

  @Test func snapshotsRoundTrip() throws {
    let mixer = stage(.mixer) {
      $0.name = "Upmix"
      $0.mixerChannelsOut = 3
      $0.mixerMappings = [MixerMapping(dest: 2, sources: [MixerSource(channel: 0, gain: -3)])]
    }
    let gain = stage(.gain) {
      $0.channels = [0, 2]
      $0.gainValue = -7
      $0.gainInverted = true
    }
    let pair = stage(.crossfeed) {
      $0.leftChannel = 2
      $0.rightChannel = 3
      $0.crossfeedLevel = .l4
    }
    let restored = try roundTrip([mixer, gain, pair])
    #expect(restored.map(\.id) == [mixer.id, gain.id, pair.id])
    #expect(restored[0].name == "Upmix")
    #expect(restored[0].mixerChannelsOut == 3)
    #expect(restored[0].mixerMappings == mixer.mixerMappings)
    #expect(restored[1].channels == [0, 2])
    #expect(restored[1].gainValue == -7)
    #expect(restored[1].gainInverted)
    #expect(restored[2].leftChannel == 2)
    #expect(restored[2].crossfeedLevel == .l4)
    // Same IDs mean the same filter names, so the engine keeps its state.
    #expect(
      Set(config(store(restored), channels: 4).filters!.keys)
        == Set(config(store([mixer, gain, pair]), channels: 4).filters!.keys))
  }

  @Test func unknownStageTypesAreSkipped() throws {
    let json = """
      [{"id":"\(UUID().uuidString)","stageType":"Something New"},
       {"id":"\(UUID().uuidString)","stageType":"Gain","isEnabled":true}]
      """
    let snapshots = try JSONDecoder().decode(
      [PipelineStage.Snapshot].self, from: Data(json.utf8))
    let stages = PipelineStore.stages(from: snapshots)
    #expect(stages.map(\.type) == [.gain])
    #expect(stages[0].isEnabled)
  }

  @Test func fixedPipelineSnapshotsMigrate() throws {
    let left = UUID()
    let right = UUID()
    // Shape written by the fixed two-channel pipeline: one entry per type, no IDs.
    func legacy(
      _ type: String, enabled: Bool = true, invert: String = "Off",
      eqMode: String = "Same L/R"
    ) -> String {
      """
      {"stageType":"\(type)","isEnabled":\(enabled),"balancePosition":0.25,"widthAmount":1,
       "phaseInvertMode":"\(invert)","crossfeedLevel":"L2","eqChannelMode":"\(eqMode)",
       "eqLeftPresetID":"\(left)","eqRightPresetID":"\(right)",
       "emphasisMode":"De-Emphasis","cxCustomEnabled":false,"cxFc":700,"cxDb":6,
       "loudnessReference":-20,"loudnessHighBoost":5,"loudnessLowBoost":6}
      """
    }
    let json =
      "["
      + [
        legacy("Balance"),
        legacy("Phase Invert", invert: "Right"),
        legacy("EQ", eqMode: "Separate L/R"),
        legacy("Loudness", enabled: false),
      ].joined(separator: ",") + "]"
    let snapshots = try JSONDecoder().decode(
      [PipelineStage.Snapshot].self, from: Data(json.utf8))
    let stages = PipelineStore.stages(from: snapshots)

    #expect(stages.map(\.type) == [.balance, .phaseInvert, .eq, .eq, .loudness])
    #expect(stages[0].balancePosition == 0.25)
    #expect(stages[1].channels == [1])
    #expect(stages[1].isEnabled)
    #expect(stages[2].channels == [0])
    #expect(stages[2].eqPresetID == left)
    #expect(stages[3].channels == [1])
    #expect(stages[3].eqPresetID == right)
    #expect(stages[3].isEnabled)
    #expect(!stages[4].isEnabled)
    #expect(stages[4].loudnessReference == -20)
    #expect(Set(stages.map(\.id)).count == stages.count)
  }

  @Test func phaseInvertOffMigratesDisabled() throws {
    let json = #"[{"stageType":"Phase Invert","isEnabled":true,"phaseInvertMode":"Off"}]"#
    let snapshots = try JSONDecoder().decode(
      [PipelineStage.Snapshot].self, from: Data(json.utf8))
    #expect(PipelineStore.stages(from: snapshots).first?.isEnabled == false)
  }
}

@MainActor @Suite struct FaderStageTests {

  @Test func volumeStageFollowsItsAuxFader() throws {
    let volume = stage(.volume) {
      $0.volumeFader = .aux3
      $0.volumeRampTime = 0
      $0.channels = [1]
    }
    let config = config(store([volume]), channels: 2)
    #expect(config.filters?["\(volume.namePrefix)_volume"]
      == .volume(VolumeParameters(rampTime: 0, limit: 10, fader: .aux3)))

    let params = ProcessingParameters()
    params.fader(.aux3).targetVolume = -12
    params.fader(.aux1).targetVolume = -40
    var pipeline = try Pipeline(
      config: config, format: StreamFormat(sampleRate: rate, channels: 2), processingParams: params)
    var input = AudioChunk(frames: frames, channels: 2)
    for ch in 0..<2 { for t in 0..<frames { input[ch, t] = 1 } }
    var output = AudioChunk(frames: frames, channels: 2)
    try pipeline.process(input: input, into: &output)
    #expect(output[0, 5] == 1)
    #expect(abs(output[1, 5] - PrcFmt.fromDB(-12)) < 1e-12)
  }

  @Test func loudnessNamesItsFaderOnlyWhenNotMain() {
    let main = stage(.loudness)
    let aux = stage(.loudness) { $0.loudnessFader = .aux2 }
    let filters = config(store([main, aux]), channels: 2).filters ?? [:]
    guard case .loudness(let p1) = filters["\(main.namePrefix)_loudness"],
      case .loudness(let p2) = filters["\(aux.namePrefix)_loudness"]
    else {
      Issue.record("missing loudness filters")
      return
    }
    #expect(p1.fader == nil)
    #expect(p2.fader == .aux2)
  }

  @Test func faderSettingsAreParameterChanges() {
    let volume = stage(.volume)
    let loud = stage(.loudness)
    let s = store([volume, loud])
    let before = config(s, channels: 2)
    volume.volumeRampTime = 800
    volume.volumeLimit = 0
    volume.volumeFader = .aux4
    #expect(ConfigChange.between(before, config(s, channels: 2)) == .filterParameters)
    let middle = config(s, channels: 2)
    loud.loudnessFader = .aux4
    #expect(ConfigChange.between(middle, config(s, channels: 2)) == .filterParameters)
  }

  @Test func faderSettingsPersist() throws {
    let volume = stage(.volume) {
      $0.volumeFader = .aux2
      $0.volumeRampTime = 150
      $0.volumeLimit = -3
    }
    let loud = stage(.loudness) { $0.loudnessFader = .aux4 }
    let data = try JSONEncoder().encode([volume, loud].map { $0.toSnapshot() })
    let restored = PipelineStore.stages(
      from: try JSONDecoder().decode([PipelineStage.Snapshot].self, from: data))
    #expect(restored[0].volumeFader == .aux2)
    #expect(restored[0].volumeRampTime == 150)
    #expect(restored[0].volumeLimit == -3)
    #expect(restored[1].loudnessFader == .aux4)

    // A volume stage can never end up on the main fader: it keeps the
    // default instead.
    var snapshot = volume.toSnapshot()
    snapshot.volumeFader = Fader.main.rawValue
    #expect(PipelineStage(snapshot: snapshot)?.volumeFader == .aux1)
  }
}

// MARK: - Delay, Biquad Combo and Graphic EQ stages

@MainActor
@Suite struct DelayAndComboStageTests {

  @Test func delayStageBuildsADelay() throws {
    let delay = stage(.delay) {
      $0.delayValue = 2.5
      $0.delayUnit = .mm
      $0.delaySubsample = true
      $0.channels = [1]
    }
    let config = config(store([delay]), channels: 2)
    #expect(config.filters?["\(delay.namePrefix)_delay"]
      == .delay(DelayParameters(delay: 2.5, delayUnit: .mm, subsample: true)))
    #expect(config.pipeline?.first?.channels == [1])
    _ = try run(config, freqs: [1000, 1000])
  }

  @Test func delayStageShiftsTheSignal() throws {
    let delay = stage(.delay) {
      $0.delayValue = 10
      $0.delayUnit = .samples
      $0.channels = [1]
    }
    let (input, output) = try run(config(store([delay]), channels: 2), freqs: [1000, 1000])
    #expect(maxDifference(input, 0, output, 0) < 1e-9)
    for t in 10..<frames { #expect(abs(output[1, t] - input[1, t - 10]) < 1e-9) }
  }

  @Test func comboStageSendsOnlyTheFieldsOfItsType() {
    let combo = stage(.biquadCombo) {
      $0.comboType = .linkwitzRileyHighpass
      $0.comboFreq = 80
      $0.comboOrder = 4
      $0.comboGain = 5
    }
    let name = "\(combo.namePrefix)_combo"
    let s = store([combo])
    #expect(config(s, channels: 2).filters?[name]
      == .biquadCombo(BiquadComboParameters(type: .linkwitzRileyHighpass, freq: 80, order: 4)))

    combo.comboType = .tilt
    #expect(config(s, channels: 2).filters?[name]
      == .biquadCombo(BiquadComboParameters(type: .tilt, gain: 5)))

    combo.comboType = .nPointPeq
    combo.peqBands[2].gain = -3
    combo.peqBands.insert(PeqBand(freq: 2000, q: 1, gain: 1), at: 3)
    guard case .biquadCombo(let peq) = config(s, channels: 2).filters?[name] else {
      Issue.record("no combo")
      return
    }
    #expect(peq.bands == combo.peqBands && peq.bands?.count == 6)
    #expect(peq.freq == nil && peq.gain == nil)
  }

  @Test(arguments: BiquadComboType.stageChoices)
  func everyComboTypeBuildsAValidPipeline(type: BiquadComboType) throws {
    let combo = stage(.biquadCombo) {
      $0.comboType = type
      $0.comboGain = 4
      $0.peqBands[1].gain = 2
    }
    let (_, output) = try run(config(store([combo]), channels: 2), freqs: [1000, 1000])
    #expect(output.channels == 2)
  }

  @Test func lowpassComboCutsHighFrequencies() throws {
    let combo = stage(.biquadCombo) {
      $0.comboType = .linkwitzRileyLowpass
      $0.comboFreq = 500
      $0.comboOrder = 4
    }
    let (input, output) = try run(config(store([combo]), channels: 2), freqs: [93.75, 8000])
    #expect(abs(rms(output, 0) / rms(input, 0) - 1) < 0.01)
    #expect(rms(output, 1) / rms(input, 1) < 0.001)
  }

  @Test func graphicEqBuildsItsBands() throws {
    let geq = stage(.graphicEQ) {
      $0.graphicEQBandCount = 10
      $0.graphicEQGains[3] = 6
    }
    let config = config(store([geq]), channels: 2)
    #expect(config.filters?["\(geq.namePrefix)_geq"]
      == .biquadCombo(
        BiquadComboParameters(
          type: .graphicEqualizer, freqMin: 20, freqMax: 20000,
          gains: [0, 0, 0, 6, 0, 0, 0, 0, 0, 0])))

    // The band the slider is labelled with gets the boost.
    let centre = geq.graphicEQBandFrequency(3)
    let (input, output) = try run(config, freqs: [centre, 20], chunks: 16)
    #expect(abs(20 * log10(rms(output, 0) / rms(input, 0)) - 6) < 0.1)
    #expect(abs(20 * log10(rms(output, 1) / rms(input, 1))) < 0.1)
  }

  @Test func graphicEqBandCountResizesTheGains() {
    let geq = stage(.graphicEQ) { $0.graphicEQGains[0] = 3 }
    geq.graphicEQBandCount = 4
    #expect(geq.graphicEQGains == [3, 0, 0, 0])
    geq.graphicEQBandCount = 6
    #expect(geq.graphicEQGains == [3, 0, 0, 0, 0, 0])
    #expect(geq[graphicEQGain: 9] == 0)
    geq[graphicEQGain: 9] = 5
    #expect(geq.graphicEQGains.count == 6)
  }

  @Test func movingABandIsAParameterChange() {
    let geq = stage(.graphicEQ)
    let delay = stage(.delay)
    let s = store([geq, delay])
    let before = config(s, channels: 2)
    geq.graphicEQGains[5] = 2
    delay.delayValue = 3
    #expect(ConfigChange.between(before, config(s, channels: 2)) == .filterParameters)
  }

  @Test func settingsPersist() throws {
    let delay = stage(.delay) {
      $0.delayValue = 1.5
      $0.delayUnit = .us
      $0.delaySubsample = true
    }
    let combo = stage(.biquadCombo) {
      $0.comboType = .nPointPeq
      $0.comboFreq = 120
      $0.comboOrder = 6
      $0.comboGain = -2
      $0.peqBands[4].q = 1.2
      $0.peqBands.removeSubrange(1...2)
    }
    let geq = stage(.graphicEQ) {
      $0.graphicEQFreqMin = 30
      $0.graphicEQFreqMax = 16000
      $0.graphicEQBandCount = 5
      $0.graphicEQGains[2] = -4
    }
    let data = try JSONEncoder().encode([delay, combo, geq].map { $0.toSnapshot() })
    let restored = PipelineStore.stages(
      from: try JSONDecoder().decode([PipelineStage.Snapshot].self, from: data))
    #expect(restored.map(\.type) == [.delay, .biquadCombo, .graphicEQ])
    #expect(restored[0].delayValue == 1.5 && restored[0].delayUnit == .us)
    #expect(restored[0].delaySubsample)
    #expect(restored[1].comboType == .nPointPeq && restored[1].comboFreq == 120)
    #expect(restored[1].comboOrder == 6 && restored[1].comboGain == -2)
    #expect(restored[1].peqBands == combo.peqBands && restored[1].peqBands.count == 3)
    #expect(restored[2].graphicEQFreqMin == 30 && restored[2].graphicEQFreqMax == 16000)
    #expect(restored[2].graphicEQBandCount == 5)
    #expect(restored[2].graphicEQGains == [0, 0, -4, 0, 0])
  }

  @Test func fivePointStagesRestoreAsNPoint() throws {
    let combo = stage(.biquadCombo) {
      $0.comboType = .nPointPeq
      $0.peqBands[1].gain = 2
    }
    var snapshot = combo.toSnapshot()
    snapshot.comboType = "FivePointPeq"
    let data = try JSONEncoder().encode([snapshot])
    let restored = PipelineStore.stages(
      from: try JSONDecoder().decode([PipelineStage.Snapshot].self, from: data))
    #expect(restored.first?.comboType == .nPointPeq)
    #expect(restored.first?.peqBands == combo.peqBands)
  }
}

// MARK: - Convolution

@MainActor
@Suite struct ConvolutionStageTests {

  @Test func buildsARawFilterForTheLiveRate() throws {
    let low = try writeIR([1], name: "44k")
    let high = try writeIR([1], name: "96k")
    let preset = ConvolutionPreset(
      name: "Room", irPaths: [44100: low, 96000: high], taps: 1, kindLabel: "Imported")
    let conv = stage(.convolution) { $0.convPresetID = preset.id }

    let built = conv.build(
      channels: 2, eqPresets: [], convPresets: [preset], sampleRate: 88200)
    let filter = try #require(built.filters.values.first)
    guard case .conv(let p) = filter else {
      Issue.record("expected a convolution filter, got \(filter)")
      return
    }
    #expect(p.type == .raw && p.format == "F64_LE")
    #expect(p.filename == high)
    #expect(built.steps.count == 1)

    let exact = conv.build(channels: 2, eqPresets: [], convPresets: [preset], sampleRate: 44100)
    guard case .conv(let q) = exact.filters.values.first else {
      Issue.record("expected a convolution filter")
      return
    }
    #expect(q.filename == low)
  }

  @Test func missingPresetPassesThrough() {
    let conv = stage(.convolution) { $0.convPresetID = UUID() }
    #expect(conv.isActive)
    let built = conv.build(channels: 2, eqPresets: [], convPresets: [])
    #expect(built.steps.isEmpty && built.filters.isEmpty)
    #expect(!stage(.convolution).isActive)
  }

  @Test func appliesTheImpulseResponse() throws {
    let preset = try convPreset(gain: 0.5)
    let conv = stage(.convolution) { $0.convPresetID = preset.id }
    let (input, output) = try run(
      config(store([conv], convPresets: [preset]), channels: 2), freqs: [1000, 250])
    #expect(maxDifference(output, 0, input, 0) > 0.1)
    for ch in 0..<2 {
      for t in 0..<frames { #expect(abs(output[ch, t] - 0.5 * input[ch, t]) < 1e-6) }
    }
  }

  @Test func deletingAPresetDetachesItsStages() throws {
    let preset = try convPreset()
    let conv = stage(.convolution) { $0.convPresetID = preset.id }
    let store = store([conv], convPresets: [preset])
    store.deleteConvPreset(at: 0)
    #expect(store.convPresets.isEmpty)
    #expect(conv.convPresetID == nil)
  }

  @Test func presetIDPersists() throws {
    let id = UUID()
    let conv = stage(.convolution) { $0.convPresetID = id }
    let data = try JSONEncoder().encode([conv.toSnapshot()])
    let restored = PipelineStore.stages(
      from: try JSONDecoder().decode([PipelineStage.Snapshot].self, from: data))
    #expect(restored.first?.type == .convolution)
    #expect(restored.first?.convPresetID == id)
  }

  @Test func presetsRoundTripThroughJSON() throws {
    let preset = ConvolutionPreset(
      name: "Room", irPaths: [48000: "/a.f64", 96000: "/b.f64"], taps: 512,
      kindLabel: "Imported")
    let data = try JSONEncoder().encode([preset])
    let restored = try JSONDecoder().decode([ConvolutionPreset].self, from: data)
    #expect(restored == [preset])
  }

  @Test func importFormatsMapToEngineParameters() {
    let url = URL(fileURLWithPath: "/tmp/ir")
    func params(_ format: String) -> ConvParameters {
      ConvolutionImportService.parameters(
        for: .init(fileURL: url, sampleRate: 48000, format: format, channel: 1))
    }
    #expect(params("WAV").type == .wav && params("WAV").channel == 1)
    #expect(params("FLOAT64").format == "F64_LE")
    #expect(params("FLOAT32").format == "F32_LE")
    #expect(params("S16_LE").format == "S16_LE")
    #expect(params("TEXT").format == "TEXT")
    for format in ConvolutionImportService.formats {
      #expect((try? params(format).validate()) != nil, "\(format)")
    }
  }

  @Test func float64FilesReadBackExactly() throws {
    let taps = [1.0, -0.5, 0.25, .leastNonzeroMagnitude, -1e300, 0]
    let path = try writeIR(taps, name: "exact")
    let read = try ImpulseResponse.coefficients(
      ConvParameters(type: .raw, filename: path, format: "F64_LE"))
    #expect(read == taps)
  }

  @Test func convolutionUsesSampleRateTokenForMultiRatePreset() {
    let preset = ConvolutionPreset(
      name: "Room",
      irPaths: [
        44100: "/tmp/IRs/Room-1234-44100.f64",
        48000: "/tmp/IRs/Room-1234-48000.f64",
      ],
      taps: 1024,
      kindLabel: "Min-phase")
    #expect(preset.irFilename(forSampleRate: 44100) == "/tmp/IRs/Room-1234-$samplerate$.f64")
    #expect(preset.irFilename(forSampleRate: 48000) == "/tmp/IRs/Room-1234-$samplerate$.f64")
    // Missing rate falls back to closest concrete path rather than a broken token.
    #expect(preset.irFilename(forSampleRate: 96000) == "/tmp/IRs/Room-1234-48000.f64")
  }
}
