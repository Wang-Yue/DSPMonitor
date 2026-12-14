// PipelineStage+Builders - Translate a stage into filters, mixers and pipeline steps

import DSPConfig
import Foundation

/// The configuration one stage contributes to the pipeline.
struct StageBuild {
  var filters: [String: FilterConfig] = [:]
  var mixers: [String: MixerConfig] = [:]
  var steps: [PipelineStep] = []
  /// Channel count leaving the stage.
  var channelsOut: Int
}

extension PipelineStage {

  /// Builds the stage for `channels` incoming channels. An inactive stage,
  /// or one whose channels do not fit, passes the signal through untouched.
  /// A convolution uses its preset's impulse response for `sampleRate`.
  func build(
    channels: Int, eqPresets: [EQPreset], convPresets: [ConvolutionPreset] = [],
    sampleRate: Int = 48000
  ) -> StageBuild {
    var out = StageBuild(channelsOut: channels)
    guard isActive, channels > 0 else { return out }
    let prefix = namePrefix
    let targets = targetChannels(channels: channels)

    func filterStep(_ names: [String], on channelList: [Int] = targets) {
      guard !channelList.isEmpty else { return }
      out.steps.append(PipelineStep(type: .filter, channels: channelList, names: names))
    }
    func mixer(_ name: String, _ config: MixerConfig) {
      out.mixers[name] = config
      out.steps.append(PipelineStep(type: .mixer, name: name))
      out.channelsOut = config.channelsOut
    }

    switch type {
    case .phaseInvert:
      out.filters["\(prefix)_invert"] = .gain(GainParameters(gain: 0.0, inverted: true))
      filterStep(["\(prefix)_invert"])

    case .gain:
      out.filters["\(prefix)_gain"] = .gain(
        GainParameters(gain: gainValue, scale: .dB, inverted: gainInverted, mute: gainMuted))
      filterStep(["\(prefix)_gain"])

    case .eq:
      guard let preset = eqPresets.first(where: { $0.id == eqPresetID }) else { break }
      var names = ["\(prefix)_preamp"]
      out.filters["\(prefix)_preamp"] = .gain(GainParameters(gain: preset.preampGain))
      for (i, band) in preset.bands.enumerated() where band.isEnabled {
        let name = "\(prefix)_\(i + 1)"
        out.filters[name] = .biquad(
          BiquadParameters(
            type: BiquadType(rawValue: band.type.rawValue) ?? .peaking, freq: band.freq,
            gain: band.type.hasGain ? band.gain : nil, q: band.type.hasQ ? band.q : nil))
        names.append(name)
      }
      filterStep(names)

    case .convolution:
      guard let preset = convPresets.first(where: { $0.id == convPresetID }),
        let path = preset.irPath(forSampleRate: sampleRate)
      else { break }
      out.filters["\(prefix)_conv"] = .conv(
        ConvParameters(type: .raw, filename: path, format: "F64_LE"))
      filterStep(["\(prefix)_conv"])

    case .loudness:
      out.filters["\(prefix)_loudness"] = .loudness(
        LoudnessParameters(
          referenceLevel: loudnessReference, highBoost: loudnessHighBoost,
          lowBoost: loudnessLowBoost, attenuateMid: loudnessAttenuateMid,
          fader: loudnessFader == .main ? nil : loudnessFader))
      filterStep(["\(prefix)_loudness"])

    case .volume:
      out.filters["\(prefix)_volume"] = .volume(
        VolumeParameters(
          rampTime: volumeRampTime, limit: volumeLimit,
          fader: volumeFader == .main ? .aux1 : volumeFader))
      filterStep(["\(prefix)_volume"])

    case .delay:
      out.filters["\(prefix)_delay"] = .delay(
        DelayParameters(delay: max(0, delayValue), delayUnit: delayUnit, subsample: delaySubsample))
      filterStep(["\(prefix)_delay"])

    case .biquadCombo:
      var combo = BiquadComboParameters(type: comboType)
      switch comboType {
      case .butterworthLowpass, .butterworthHighpass, .linkwitzRileyLowpass,
        .linkwitzRileyHighpass:
        combo.freq = comboFreq
        combo.order = comboOrder
      case .tilt:
        combo.gain = comboGain
      case .fivePointPeq:
        let b = peqBands
        guard b.count == 5 else { break }
        (combo.fls, combo.qls, combo.gls) = (b[0].freq, b[0].q, b[0].gain)
        (combo.fp1, combo.qp1, combo.gp1) = (b[1].freq, b[1].q, b[1].gain)
        (combo.fp2, combo.qp2, combo.gp2) = (b[2].freq, b[2].q, b[2].gain)
        (combo.fp3, combo.qp3, combo.gp3) = (b[3].freq, b[3].q, b[3].gain)
        (combo.fhs, combo.qhs, combo.ghs) = (b[4].freq, b[4].q, b[4].gain)
      case .nPointPeq:
        combo.bands = peqBands
      case .graphicEqualizer:
        break
      }
      out.filters["\(prefix)_combo"] = .biquadCombo(combo)
      filterStep(["\(prefix)_combo"])

    case .graphicEQ:
      out.filters["\(prefix)_geq"] = .biquadCombo(
        BiquadComboParameters(
          type: .graphicEqualizer, freqMin: graphicEQFreqMin, freqMax: graphicEQFreqMax,
          gains: graphicEQGains))
      filterStep(["\(prefix)_geq"])

    case .emphasis:
      let gain = emphasisMode == .preEmphasis ? 9.5 : -9.5
      out.filters["\(prefix)_emphasis"] = .biquad(
        BiquadParameters(type: .highshelf, freq: 5200, gain: gain, q: 0.5))
      filterStep(["\(prefix)_emphasis"])

    case .dcProtection:
      out.filters["\(prefix)_dcp"] = .biquad(BiquadParameters(type: .highpassFO, freq: 7.0))
      filterStep(["\(prefix)_dcp"])

    case .mixer:
      mixer(prefix, matrixMixer(channels: channels))

    case .balance, .width, .msProc:
      guard let pair = stereoPair(channels: channels) else { break }
      mixer(prefix, pairMixer(channels: channels, pair: pair))

    case .crossfeed:
      guard let pair = stereoPair(channels: channels) else { break }
      // Split L and R into direct (0, 3) and cross (1, 2) paths, filter
      // them, then sum each direct path with the opposite cross path.
      let cx = activeCrossfeedParams
      out.filters["\(prefix)_hi"] = .biquad(
        BiquadParameters(type: .lowshelf, freq: cx.hiFreq, gain: cx.hiGain, q: cx.hiQ))
      out.filters["\(prefix)_lo"] = .biquad(BiquadParameters(type: .lowpassFO, freq: cx.loFreq))
      out.filters["\(prefix)_lo_gain"] = .gain(GainParameters(gain: cx.loGain))
      let (split, merge) = splitMixers(
        channels: channels, pair: pair, order: [pair.left, pair.left, pair.right, pair.right],
        left: [(0, 1.0), (2, 1.0)], right: [(1, 1.0), (3, 1.0)])
      mixer("\(prefix)_split", split)
      filterStep(["\(prefix)_hi"], on: [0, 3])
      filterStep(["\(prefix)_lo", "\(prefix)_lo_gain"], on: [1, 2])
      mixer("\(prefix)_merge", merge)

    case .splitWidth:
      guard let pair = stereoPair(channels: channels) else { break }
      // Fourth-order Linkwitz-Riley crossover: two cascaded second-order
      // Butterworth sections per band. The low band (0, 1) passes as is;
      // the high band (2, 3) gets the width matrix.
      let butterworthQ = 0.5.squareRoot()
      out.filters["\(prefix)_lp"] = .biquad(
        BiquadParameters(type: .lowpass, freq: splitWidthCrossover, q: butterworthQ))
      out.filters["\(prefix)_hp"] = .biquad(
        BiquadParameters(type: .highpass, freq: splitWidthCrossover, q: butterworthQ))
      let c1 = 0.5 * (1.0 + splitWidthAmount)
      let c2 = 0.5 * (1.0 - splitWidthAmount)
      let (split, merge) = splitMixers(
        channels: channels, pair: pair, order: [pair.left, pair.right, pair.left, pair.right],
        left: [(0, 1.0), (2, c1), (3, c2)], right: [(1, 1.0), (2, c2), (3, c1)])
      mixer("\(prefix)_split", split)
      filterStep(["\(prefix)_lp", "\(prefix)_lp"], on: [0, 1])
      filterStep(["\(prefix)_hp", "\(prefix)_hp"], on: [2, 3])
      mixer("\(prefix)_merge", merge)
    }
    return out
  }

  // MARK: - Mixers

  /// A source with a linear gain, expressed in dB with polarity.
  private static func source(_ channel: Int, linear: Double) -> MixerSource? {
    let magnitude = abs(linear)
    guard magnitude > 1e-6 else { return nil }
    return MixerSource(
      channel: channel, gain: 20.0 * log10(magnitude), inverted: linear < 0 ? true : nil)
  }

  /// A mixer that rewrites the stereo pair and passes other channels through.
  private func pairMixer(channels: Int, pair: (left: Int, right: Int)) -> MixerConfig {
    // Linear gains from (left, right) into each output of the pair.
    let toLeft: (Double, Double)
    let toRight: (Double, Double)
    switch type {
    case .balance:
      toLeft = (1.0 - max(0.0, balancePosition), 0)
      toRight = (0, 1.0 + min(0.0, balancePosition))
    case .width:
      let direct = (1.0 + widthAmount) / 2.0
      let cross = (1.0 - widthAmount) / 2.0
      toLeft = (direct, cross)
      toRight = (cross, direct)
    default:  // Mid/side: M = (L + R) / 2, S = (L - R) / 2.
      toLeft = (0.5, 0.5)
      toRight = (0.5, -0.5)
    }
    let mapping = (0..<channels).map { dest -> MixerMapping in
      let gains: (Double, Double)
      if dest == pair.left {
        gains = toLeft
      } else if dest == pair.right {
        gains = toRight
      } else {
        return MixerMapping(dest: dest, sources: [MixerSource(channel: dest, gain: 0.0)])
      }
      // A fully attenuated output keeps a silent mapping rather than none.
      let sources = [
        Self.source(pair.left, linear: gains.0), Self.source(pair.right, linear: gains.1),
      ].compactMap { $0 }
      return MixerMapping(dest: dest, sources: sources, mute: sources.isEmpty ? true : nil)
    }
    return MixerConfig(channelsIn: channels, channelsOut: channels, mapping: mapping)
  }

  /// A pair of mixers that fan the stereo pair out to four working
  /// channels (0...3, in `order`) with every other channel parked after
  /// them, and then fold the four back into the pair.
  private func splitMixers(
    channels: Int, pair: (left: Int, right: Int), order: [Int],
    left: [(Int, Double)], right: [(Int, Double)]
  ) -> (split: MixerConfig, merge: MixerConfig) {
    let others = (0..<channels).filter { $0 != pair.left && $0 != pair.right }
    var splitMap = order.enumerated().map { dest, src in
      MixerMapping(dest: dest, sources: [MixerSource(channel: src, gain: 0.0)])
    }
    for (i, ch) in others.enumerated() {
      splitMap.append(MixerMapping(dest: 4 + i, sources: [MixerSource(channel: ch, gain: 0.0)]))
    }
    var mergeMap = [MixerMapping]()
    for dest in 0..<channels {
      let gains: [(Int, Double)]
      if dest == pair.left {
        gains = left
      } else if dest == pair.right {
        gains = right
      } else if let i = others.firstIndex(of: dest) {
        gains = [(4 + i, 1.0)]
      } else {
        gains = []
      }
      let sources = gains.compactMap { Self.source($0.0, linear: $0.1) }
      mergeMap.append(
        MixerMapping(dest: dest, sources: sources, mute: sources.isEmpty ? true : nil))
    }
    let wide = channels + 2
    return (
      MixerConfig(channelsIn: channels, channelsOut: wide, mapping: splitMap),
      MixerConfig(channelsIn: wide, channelsOut: channels, mapping: mergeMap)
    )
  }

  /// The user matrix, clipped to the channels that actually arrive.
  private func matrixMixer(channels: Int) -> MixerConfig {
    let mapping = (0..<mixerChannelsOut).map { dest -> MixerMapping in
      guard let existing = mixerMappings.first(where: { $0.dest == dest }) else {
        return MixerMapping(dest: dest, sources: [], mute: true)
      }
      return MixerMapping(
        dest: dest, sources: existing.sources.filter { $0.channel < channels },
        mute: existing.mute)
    }
    return MixerConfig(channelsIn: channels, channelsOut: mixerChannelsOut, mapping: mapping)
  }
}
