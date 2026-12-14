// PipelineStore - Pipeline stage and EQ preset management with persistence

import DSPConfig
import Foundation
import Observation

@MainActor
@Observable
final class PipelineStore {
  let defaults = UserDefaults.standard

  var stages: [PipelineStage] = PipelineStage.defaultStages()
  var eqPresets: [EQPreset] = []
  var convPresets: [ConvolutionPreset] = []

  /// Fired after any change that requires a DSP config rebuild.
  var onChanged: (() -> Void)?

  // MARK: - Editing

  func addStage(_ type: StageType) -> PipelineStage {
    let stage = PipelineStage(type: type, isEnabled: true)
    stages.append(stage)
    onChanged?()
    return stage
  }

  func deleteStage(id: UUID) {
    stages.removeAll { $0.id == id }
    onChanged?()
  }

  func moveStages(fromOffsets source: IndexSet, toOffset destination: Int) {
    stages.move(fromOffsets: source, toOffset: destination)
    onChanged?()
  }

  func stage(id: UUID) -> PipelineStage? {
    stages.first { $0.id == id }
  }

  // MARK: - Building

  /// The channel count reaching the stage at `index`, given `channels`
  /// device channels at the start of the pipeline.
  func channelCount(beforeStageAtIndex index: Int, captureChannels channels: Int) -> Int {
    var count = channels
    for stage in stages.prefix(index) {
      count = stage.build(channels: count, eqPresets: eqPresets, convPresets: convPresets)
        .channelsOut
    }
    return count
  }

  /// Channel count leaving the last stage.
  func outputChannelCount(captureChannels channels: Int) -> Int {
    channelCount(beforeStageAtIndex: stages.count, captureChannels: channels)
  }

  /// Builds every stage in order. When the stages leave a channel count
  /// other than the device's, a final mixer passes the channels that
  /// exist through and silences the rest, so the device still plays.
  func build(channels: Int, sampleRate: Int = 48000) -> StageBuild {
    var result = StageBuild(channelsOut: channels)
    for stage in stages {
      let part = stage.build(
        channels: result.channelsOut, eqPresets: eqPresets, convPresets: convPresets,
        sampleRate: sampleRate)
      result.filters.merge(part.filters) { $1 }
      result.mixers.merge(part.mixers) { $1 }
      result.steps.append(contentsOf: part.steps)
      result.channelsOut = part.channelsOut
    }
    if result.channelsOut != channels {
      let incoming = result.channelsOut
      let mapping = (0..<channels).map { dest in
        dest < incoming
          ? MixerMapping(dest: dest, sources: [MixerSource(channel: dest, gain: 0.0)])
          : MixerMapping(dest: dest, sources: [], mute: true)
      }
      let name = "output_fit"
      result.mixers[name] = MixerConfig(
        channelsIn: incoming, channelsOut: channels, mapping: mapping)
      result.steps.append(PipelineStep(type: .mixer, name: name))
      result.channelsOut = channels
    }
    return result
  }

  // MARK: - Pipeline Stage Persistence

  func savePipelineStages() {
    let snapshots = stages.map { $0.toSnapshot() }
    if let data = try? JSONEncoder().encode(snapshots) {
      defaults.set(data, forKey: "pipelineStages")
    }
  }

  func loadPipelineStages() {
    guard let data = defaults.data(forKey: "pipelineStages"),
      let snapshots = try? JSONDecoder().decode([PipelineStage.Snapshot].self, from: data)
    else { return }
    stages = Self.stages(from: snapshots)
  }

  /// Restores saved stages, migrating snapshots written before stages had IDs.
  static func stages(from snapshots: [PipelineStage.Snapshot]) -> [PipelineStage] {
    if snapshots.contains(where: { $0.id == nil }) {
      return PipelineStage.migrateLegacy(snapshots)
    }
    return snapshots.compactMap { PipelineStage(snapshot: $0) }
  }

  // MARK: - EQ Preset Persistence

  func saveEQPresets() {
    if let data = try? JSONEncoder().encode(eqPresets) {
      defaults.set(data, forKey: "eqPresets")
    }
  }

  func loadEQPresets() -> [EQPreset] {
    guard let data = defaults.data(forKey: "eqPresets"),
      let presets = try? JSONDecoder().decode([EQPreset].self, from: data)
    else { return [] }
    return presets
  }

  func addEQPreset(name: String = "New Preset", preamp: Double = -6.0, bands: [EQBand]? = nil) {
    let preset = EQPreset(
      name: name,
      preampGain: preamp,
      bands: bands ?? [
        EQBand(type: .peaking, freq: 100, gain: 0, q: 1.0),
        EQBand(type: .peaking, freq: 1000, gain: 0, q: 1.0),
        EQBand(type: .peaking, freq: 10000, gain: 0, q: 1.0),
      ])
    eqPresets.append(preset)
    saveEQPresets()
  }

  func deleteEQPreset(at index: Int) {
    guard eqPresets.indices.contains(index) else { return }
    let presetToDelete = eqPresets[index]
    for stage in stages {
      if stage.eqPresetID == presetToDelete.id { stage.eqPresetID = nil }
    }
    eqPresets.remove(at: index)
    saveEQPresets()
    onChanged?()
  }

  // MARK: - Convolution Preset Persistence

  func saveConvPresets() {
    if let data = try? JSONEncoder().encode(convPresets) {
      defaults.set(data, forKey: "convPresets")
    }
  }

  func loadConvPresets() -> [ConvolutionPreset] {
    guard let data = defaults.data(forKey: "convPresets"),
      let presets = try? JSONDecoder().decode([ConvolutionPreset].self, from: data)
    else { return [] }
    return presets
  }

  func addConvolutionPreset(_ preset: ConvolutionPreset) {
    convPresets.append(preset)
    saveConvPresets()
  }

  /// Removes the preset, and its files if they were imported into the
  /// app's IR folder.
  func deleteConvPreset(at index: Int) {
    guard convPresets.indices.contains(index) else { return }
    let toDelete = convPresets[index]
    for stage in stages where stage.convPresetID == toDelete.id {
      stage.convPresetID = nil
    }
    for path in toDelete.irPaths.values where path.contains("/DSPMonitor/IRs/") {
      try? FileManager.default.removeItem(atPath: path)
    }
    convPresets.remove(at: index)
    saveConvPresets()
    onChanged?()
  }

  func updateConvPreset() {
    saveConvPresets()
    onChanged?()
  }

}
