// PipelineStage+Defaults - Default pipeline and persistence (Snapshot)

import DSPConfig
import Foundation

extension PipelineStage {

  // MARK: - Default stages

  /// The pipeline a new user starts with.
  static func defaultStages() -> [PipelineStage] {
    [
      PipelineStage(type: .dcProtection, isEnabled: true),
      PipelineStage(type: .eq),
      PipelineStage(type: .loudness),
    ]
  }

  // MARK: - Persistence

  /// Codable snapshot of a stage. Every field except the type is optional
  /// so that older and newer snapshots both decode.
  struct Snapshot: Codable {
    var id: UUID?
    var stageType: String
    var name: String?
    var isEnabled: Bool?
    var channels: [Int]?
    var leftChannel: Int?
    var rightChannel: Int?

    var balancePosition: Double?
    var widthAmount: Double?
    var crossfeedLevel: String?
    var cxCustomEnabled: Bool?
    var cxFc: Double?
    var cxDb: Double?
    var splitWidthCrossover: Double?
    var splitWidthAmount: Double?
    var eqPresetID: String?
    var convPresetID: String?
    var emphasisMode: String?
    var loudnessReference: Double?
    var loudnessHighBoost: Double?
    var loudnessLowBoost: Double?
    var loudnessAttenuateMid: Bool?
    var loudnessFader: Int?
    var gainValue: Double?
    var gainInverted: Bool?
    var gainMuted: Bool?
    var volumeFader: Int?
    var volumeRampTime: Double?
    var volumeLimit: Double?
    var delayValue: Double?
    var delayUnit: String?
    var delaySubsample: Bool?
    var comboType: String?
    var comboFreq: Double?
    var comboOrder: Int?
    var comboGain: Double?
    var peqBands: [PeqBand]?
    var graphicEQFreqMin: Double?
    var graphicEQFreqMax: Double?
    var graphicEQGains: [Double]?
    var mixerChannelsOut: Int?
    var mixerMappings: [MixerMapping]?

    // Fields of the fixed two-channel pipeline, read only for migration.
    var phaseInvertMode: String?
    var eqChannelMode: String?
    var eqLeftPresetID: String?
    var eqRightPresetID: String?
  }

  func toSnapshot() -> Snapshot {
    Snapshot(
      id: id, stageType: type.rawValue, name: name, isEnabled: isEnabled,
      channels: channels.sorted(), leftChannel: leftChannel, rightChannel: rightChannel,
      balancePosition: balancePosition, widthAmount: widthAmount,
      crossfeedLevel: crossfeedLevel.rawValue, cxCustomEnabled: cxCustomEnabled, cxFc: cxFc,
      cxDb: cxDb, splitWidthCrossover: splitWidthCrossover, splitWidthAmount: splitWidthAmount,
      eqPresetID: eqPresetID?.uuidString, convPresetID: convPresetID?.uuidString,
      emphasisMode: emphasisMode.rawValue,
      loudnessReference: loudnessReference, loudnessHighBoost: loudnessHighBoost,
      loudnessLowBoost: loudnessLowBoost, loudnessAttenuateMid: loudnessAttenuateMid,
      loudnessFader: loudnessFader.rawValue,
      gainValue: gainValue, gainInverted: gainInverted, gainMuted: gainMuted,
      volumeFader: volumeFader.rawValue, volumeRampTime: volumeRampTime,
      volumeLimit: volumeLimit,
      delayValue: delayValue, delayUnit: delayUnit.rawValue, delaySubsample: delaySubsample,
      comboType: comboType.rawValue, comboFreq: comboFreq, comboOrder: comboOrder,
      comboGain: comboGain, peqBands: peqBands,
      graphicEQFreqMin: graphicEQFreqMin, graphicEQFreqMax: graphicEQFreqMax,
      graphicEQGains: graphicEQGains,
      mixerChannelsOut: mixerChannelsOut, mixerMappings: mixerMappings)
  }

  /// Creates a stage from a snapshot, or nil for an unknown type.
  convenience init?(snapshot s: Snapshot) {
    guard let type = StageType(rawValue: s.stageType) else { return nil }
    self.init(id: s.id ?? UUID(), type: type, name: s.name, isEnabled: s.isEnabled ?? false)
    restore(from: s)
  }

  func restore(from s: Snapshot) {
    if let v = s.name { name = v }
    if let v = s.isEnabled { isEnabled = v }
    if let v = s.channels { channels = Set(v.filter { $0 >= 0 }) }
    if let v = s.leftChannel { leftChannel = max(0, v) }
    if let v = s.rightChannel { rightChannel = max(0, v) }
    if let v = s.balancePosition { balancePosition = v }
    if let v = s.widthAmount { widthAmount = v }
    if let v = s.crossfeedLevel.flatMap(CrossfeedLevel.init(rawValue:)) { crossfeedLevel = v }
    if let v = s.cxCustomEnabled { cxCustomEnabled = v }
    if let v = s.cxFc { cxFc = v }
    if let v = s.cxDb { cxDb = v }
    if let v = s.splitWidthCrossover { splitWidthCrossover = v }
    if let v = s.splitWidthAmount { splitWidthAmount = v }
    eqPresetID = s.eqPresetID.flatMap(UUID.init(uuidString:))
    convPresetID = s.convPresetID.flatMap(UUID.init(uuidString:))
    if let v = s.emphasisMode.flatMap(EmphasisMode.init(rawValue:)) { emphasisMode = v }
    if let v = s.loudnessReference { loudnessReference = v }
    if let v = s.loudnessHighBoost { loudnessHighBoost = v }
    if let v = s.loudnessLowBoost { loudnessLowBoost = v }
    if let v = s.loudnessAttenuateMid { loudnessAttenuateMid = v }
    if let v = s.loudnessFader.flatMap(Fader.init(rawValue:)) { loudnessFader = v }
    if let v = s.gainValue { gainValue = v }
    if let v = s.gainInverted { gainInverted = v }
    if let v = s.gainMuted { gainMuted = v }
    if let v = s.volumeFader.flatMap(Fader.init(rawValue:)), v != .main { volumeFader = v }
    if let v = s.volumeRampTime { volumeRampTime = v }
    if let v = s.volumeLimit { volumeLimit = v }
    if let v = s.delayValue { delayValue = v }
    if let v = s.delayUnit.flatMap(DelayUnit.init(rawValue:)) { delayUnit = v }
    if let v = s.delaySubsample { delaySubsample = v }
    // Stages saved with the earlier five-point PEQ keep their bands as an
    // N-point PEQ.
    if s.comboType == "FivePointPeq" {
      comboType = .nPointPeq
    } else if let v = s.comboType.flatMap(BiquadComboType.init(rawValue:)) {
      comboType = v
    }
    if let v = s.comboFreq { comboFreq = v }
    if let v = s.comboOrder { comboOrder = v }
    if let v = s.comboGain { comboGain = v }
    if let v = s.peqBands, v.count >= Self.minPeqBands { peqBands = v }
    if let v = s.graphicEQFreqMin { graphicEQFreqMin = v }
    if let v = s.graphicEQFreqMax { graphicEQFreqMax = v }
    if let v = s.graphicEQGains, !v.isEmpty {
      graphicEQBandCount = v.count
      graphicEQGains = v
    }
    if let v = s.mixerChannelsOut { mixerChannelsOut = max(1, v) }
    if let v = s.mixerMappings { mixerMappings = v }
  }

  // MARK: - Migration

  /// Rebuilds stages saved by the fixed two-channel pipeline, which stored
  /// one snapshot per stage type and no IDs.
  static func migrateLegacy(_ snapshots: [Snapshot]) -> [PipelineStage] {
    var stages = [PipelineStage]()
    for s in snapshots {
      guard let type = StageType(rawValue: s.stageType),
        let stage = PipelineStage(snapshot: s)
      else { continue }

      switch type {
      case .phaseInvert:
        switch s.phaseInvertMode {
        case "Left": stage.channels = [0]
        case "Right": stage.channels = [1]
        case "Both": stage.channels = [0, 1]
        default: stage.isEnabled = false
        }
        stages.append(stage)

      case .eq where s.eqChannelMode == "Separate L/R":
        stage.channels = [0]
        stage.name = "EQ Left"
        stage.eqPresetID = s.eqLeftPresetID.flatMap(UUID.init(uuidString:))
        let right = PipelineStage(type: .eq, name: "EQ Right", isEnabled: stage.isEnabled)
        right.channels = [1]
        right.eqPresetID = s.eqRightPresetID.flatMap(UUID.init(uuidString:))
        stages.append(stage)
        stages.append(right)

      default:
        stages.append(stage)
      }
    }
    return stages
  }
}
