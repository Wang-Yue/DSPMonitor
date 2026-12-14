// PipelineStage - Dynamic, reorderable DSP pipeline stages

import DSPConfig
import Foundation
import Observation

enum StageCategory: String, CaseIterable, Identifiable {
  case filters = "Filters"
  case mixer = "Mixer"
  case stereo = "Stereo"
  var id: String { rawValue }
}

enum StageType: String, CaseIterable, Codable, Identifiable {
  case balance = "Balance"
  case width = "Width"
  case msProc = "M/S Proc"
  case phaseInvert = "Phase Invert"
  case crossfeed = "Crossfeed"
  case splitWidth = "Split Width"
  case eq = "EQ"
  case loudness = "Loudness"
  case emphasis = "Emphasis"
  case dcProtection = "DC Protection"
  case gain = "Gain"
  case volume = "Volume"
  case delay = "Delay"
  case biquadCombo = "Biquad Combo"
  case graphicEQ = "Graphic EQ"
  case convolution = "Convolution"
  case mixer = "Matrix Mixer"

  var id: String { rawValue }

  /// Stable, name-safe token used in generated filter and mixer names.
  var slug: String {
    switch self {
    case .balance: return "balance"
    case .width: return "width"
    case .msProc: return "msproc"
    case .phaseInvert: return "invert"
    case .crossfeed: return "crossfeed"
    case .splitWidth: return "splitwidth"
    case .eq: return "eq"
    case .loudness: return "loudness"
    case .emphasis: return "emphasis"
    case .dcProtection: return "dcp"
    case .gain: return "gain"
    case .volume: return "volume"
    case .delay: return "delay"
    case .biquadCombo: return "combo"
    case .graphicEQ: return "geq"
    case .convolution: return "conv"
    case .mixer: return "mixer"
    }
  }

  var category: StageCategory {
    switch self {
    case .eq, .graphicEQ, .convolution, .biquadCombo, .loudness, .emphasis, .dcProtection, .gain, .volume,
      .delay, .phaseInvert:
      return .filters
    case .mixer: return .mixer
    case .balance, .width, .msProc, .crossfeed, .splitWidth: return .stereo
    }
  }

  /// Stages that act on a left/right channel pair rather than a channel set.
  var isStereoPair: Bool { category == .stereo }

  var icon: String {
    switch self {
    case .balance: return "dial.low"
    case .width: return "arrow.left.and.right"
    case .msProc: return "waveform.path"
    case .phaseInvert: return "waveform.path.ecg"
    case .crossfeed: return "headphones"
    case .splitWidth: return "arrow.left.and.right.circle"
    case .eq: return "slider.horizontal.3"
    case .loudness: return "ear"
    case .emphasis: return "waveform"
    case .dcProtection: return "bolt.shield"
    case .gain: return "plus.minus"
    case .volume: return "speaker.wave.2"
    case .delay: return "clock"
    case .biquadCombo: return "arrow.up.and.down.and.arrow.left.and.right"
    case .graphicEQ: return "slider.vertical.3"
    case .convolution: return "waveform.badge.magnifyingglass"
    case .mixer: return "grid"
    }
  }
}

enum CrossfeedLevel: String, CaseIterable, Identifiable, Codable {
  case off = "Off"
  case l1 = "L1"
  case l2 = "L2"
  case l3 = "L3"
  case l4 = "L4"
  case l5 = "L5"
  var id: String { rawValue }
  var description: String {
    switch self {
    case .off: ""
    case .l1: "Just a touch"
    case .l2: "Jan Meier"
    case .l3: "Chu Moy"
    case .l4: "30° 3m"
    case .l5: "Strong"
    }
  }
}

enum EmphasisMode: String, CaseIterable, Identifiable, Codable {
  case off = "Off"
  case deEmphasis = "De-Emphasis"
  case preEmphasis = "Pre-Emphasis"
  var id: String { rawValue }
  var description: String {
    switch self {
    case .off: ""
    case .deEmphasis: "Highshelf at 5200 Hz, -9.5 dB, Q 0.5 (undo pre-emphasis)"
    case .preEmphasis: "Highshelf at 5200 Hz, +9.5 dB, Q 0.5 (boost highs)"
    }
  }
}

extension BiquadComboType {
  /// The combo types the Biquad Combo stage offers. The graphic equalizer
  /// has a stage of its own.
  static let stageChoices: [BiquadComboType] = [
    .butterworthLowpass, .butterworthHighpass, .linkwitzRileyLowpass, .linkwitzRileyHighpass,
    .tilt, .nPointPeq,
  ]

  var displayName: String {
    switch self {
    case .butterworthLowpass: "Butterworth Lowpass"
    case .butterworthHighpass: "Butterworth Highpass"
    case .linkwitzRileyLowpass: "Linkwitz-Riley Lowpass"
    case .linkwitzRileyHighpass: "Linkwitz-Riley Highpass"
    case .tilt: "Tilt"
    case .nPointPeq: "N-Point PEQ"
    case .graphicEqualizer: "Graphic Equalizer"
    }
  }

  var isCrossover: Bool {
    switch self {
    case .butterworthLowpass, .butterworthHighpass, .linkwitzRileyLowpass,
      .linkwitzRileyHighpass:
      true
    default: false
    }
  }

  var isLinkwitzRiley: Bool { self == .linkwitzRileyLowpass || self == .linkwitzRileyHighpass }
}

@Observable
final class PipelineStage: Identifiable, Hashable {
  let id: UUID
  let type: StageType
  var name: String
  var isEnabled: Bool

  /// Channels a filter stage processes.
  var channels: Set<Int> = [0, 1]
  /// Channel pair a stereo stage processes.
  var leftChannel: Int = 0
  var rightChannel: Int = 1

  var balancePosition: Double = 0.0
  var widthAmount: Double = 1.0
  var crossfeedLevel: CrossfeedLevel = .l1
  var cxCustomEnabled: Bool = false
  var cxFc: Double = 650.0
  var cxDb: Double = 13.5
  var splitWidthCrossover: Double = 150.0
  var splitWidthAmount: Double = 1.5

  var eqPresetID: UUID?
  var convPresetID: UUID?
  var emphasisMode: EmphasisMode = .deEmphasis
  var loudnessReference: Double = -25.0
  var loudnessHighBoost: Double = 7.0
  var loudnessLowBoost: Double = 7.0
  var loudnessAttenuateMid: Bool = false
  /// Fader whose volume drives the compensation.
  var loudnessFader: Fader = .main

  var gainValue: Double = 0.0
  var gainInverted: Bool = false
  var gainMuted: Bool = false

  /// Aux fader a volume stage follows (the main fader is the built-in
  /// master volume).
  var volumeFader: Fader = .aux1
  var volumeRampTime: Double = VolumeParameters.defaultRampTime
  var volumeLimit: Double = 10.0

  var delayValue: Double = 0.0
  var delayUnit: DelayUnit = .ms
  var delaySubsample: Bool = false

  var comboType: BiquadComboType = .butterworthLowpass
  var comboFreq: Double = 1000.0
  var comboOrder: Int = 2
  /// Tilt gain.
  var comboGain: Double = 0.0
  /// N-point PEQ bands in rising frequency: a low shelf, peaks, and a
  /// high shelf.
  var peqBands: [PeqBand] = PipelineStage.defaultPeqBands

  var graphicEQFreqMin: Double = BiquadComboParameters.defaultFreqMin
  var graphicEQFreqMax: Double = BiquadComboParameters.defaultFreqMax
  var graphicEQBandCount: Int = 31 {
    didSet { graphicEQGains = Self.resized(graphicEQGains, to: graphicEQBandCount) }
  }
  var graphicEQGains: [Double] = Array(repeating: 0.0, count: 31)

  /// Matrix mixer output width. The input width is whatever reaches the stage.
  var mixerChannelsOut: Int = 2
  var mixerMappings: [MixerMapping] = PipelineStage.passthroughMapping(channels: 2)

  init(
    id: UUID = UUID(), type: StageType, name: String? = nil, isEnabled: Bool = false,
    channels: Set<Int> = [0, 1]
  ) {
    self.id = id
    self.type = type
    self.name = name ?? type.rawValue
    self.isEnabled = isEnabled
    self.channels = channels
  }

  /// Prefix shared by every filter and mixer this stage generates. Keyed
  /// by the stage ID, so renaming, reordering or editing another stage
  /// leaves these names, and the engine state behind them, intact.
  var namePrefix: String { "\(type.slug)_\(id.uuidString.prefix(8).lowercased())" }

  var balanceLeftPercent: Int { Int((1.0 - max(0, balancePosition)) * 100) }
  var balanceRightPercent: Int { Int((1.0 + min(0, balancePosition)) * 100) }
  var widthPercent: Int { Int(widthAmount * 100) }

  var widthDescription: String {
    if widthAmount == 1.0 { return "Normal stereo (passthrough)" }
    if widthAmount == 0.0 { return "Mono — L and R summed equally" }
    if widthAmount == -1.0 { return "Fully swapped — L and R exchanged" }
    if widthAmount < 0 { return "Partially swapped with crossfeed" }
    if widthAmount < 1.0 { return "Narrowed stereo image" }
    return "Enhanced stereo — wider than original"
  }

  /// Whether the stage contributes anything to the pipeline.
  var isActive: Bool {
    guard isEnabled else { return false }
    switch type {
    case .width: return widthAmount != 1.0
    case .balance: return balancePosition != 0.0
    case .crossfeed: return crossfeedLevel != .off
    case .emphasis: return emphasisMode != .off
    case .eq: return eqPresetID != nil
    case .convolution: return convPresetID != nil
    default: return true
    }
  }

  /// One-line summary of a Biquad Combo stage.
  var comboDescription: String {
    switch comboType {
    case _ where comboType.isCrossover:
      return "\(comboType.displayName) \(Int(comboFreq)) Hz, order \(comboOrder)"
    case .tilt: return "Tilt (\(comboGain.fixed(1, sign: true)) dB)"
    case .nPointPeq: return "\(peqBands.count)-Point PEQ"
    default: return comboType.displayName
    }
  }

  /// The stereo pair to process given `channels` incoming channels, or
  /// nil when the pair does not fit.
  func stereoPair(channels count: Int) -> (left: Int, right: Int)? {
    guard leftChannel < count, rightChannel < count, leftChannel != rightChannel else {
      return nil
    }
    return (leftChannel, rightChannel)
  }

  /// The processed channel set restricted to `channels` incoming channels.
  func targetChannels(channels count: Int) -> [Int] {
    channels.filter { $0 < count }.sorted()
  }

  /// The low and high shelves.
  static let minPeqBands = 2
  static let defaultPeqBands = [
    PeqBand(freq: 80, q: 0.707, gain: 0), PeqBand(freq: 200, q: 0.707, gain: 0),
    PeqBand(freq: 1000, q: 0.707, gain: 0), PeqBand(freq: 4000, q: 0.707, gain: 0),
    PeqBand(freq: 12000, q: 0.707, gain: 0),
  ]

  /// `gains` padded with 0 dB bands or truncated to `count`.
  static func resized(_ gains: [Double], to count: Int) -> [Double] {
    let count = max(0, count)
    return Array(gains.prefix(count)) + Array(repeating: 0.0, count: max(0, count - gains.count))
  }

  /// Centre frequency of graphic equalizer band `index`, as the engine
  /// places it.
  func graphicEQBandFrequency(_ index: Int) -> Double {
    BiquadComboParameters.graphicEqBandCenter(
      index: index, count: graphicEQBandCount, freqMin: graphicEQFreqMin,
      freqMax: graphicEQFreqMax)
  }

  subscript(graphicEQGain index: Int) -> Double {
    get { graphicEQGains.indices.contains(index) ? graphicEQGains[index] : 0.0 }
    set {
      guard graphicEQGains.indices.contains(index) else { return }
      graphicEQGains[index] = newValue
    }
  }

  static func passthroughMapping(channels: Int) -> [MixerMapping] {
    (0..<channels).map { MixerMapping(dest: $0, sources: [MixerSource(channel: $0, gain: 0.0)]) }
  }

  // Hashable & Equatable by identity.
  func hash(into hasher: inout Hasher) {
    hasher.combine(id)
  }

  static func == (lhs: PipelineStage, rhs: PipelineStage) -> Bool {
    lhs.id == rhs.id
  }

  subscript(mixerSourceGain mappingIndex: Int, sourceIndex: Int) -> Double {
    get {
      guard mixerMappings.indices.contains(mappingIndex),
        mixerMappings[mappingIndex].sources.indices.contains(sourceIndex)
      else { return 0.0 }
      return mixerMappings[mappingIndex].sources[sourceIndex].gain ?? 0.0
    }
    set {
      guard mixerMappings.indices.contains(mappingIndex),
        mixerMappings[mappingIndex].sources.indices.contains(sourceIndex)
      else { return }
      mixerMappings[mappingIndex].sources[sourceIndex].gain = newValue
    }
  }
}
