import DSPConfig
import Foundation

/// One biquad of a combo, with the position it stands for in the combo's
/// layout (section k of a crossover, band k of an equalizer). The position
/// stays put when other sections come and go, e.g. a graphic EQ band at
/// 0 dB being left out, so a rebuild hands each band its own state.
public struct ComboSection: Equatable, Sendable {
  public var position: Int
  public var parameters: BiquadParameters
}

extension BiquadComboParameters {
  /// Q of each section of a Butterworth filter of `order`, low to high. An
  /// odd order ends with `nil`: its real pole is a first-order section.
  public static func butterworthQ(order: Int) -> [Double?] {
    guard order >= 1 else { return [] }
    var qs: [Double?] = (0..<(order / 2)).map { k in
      1.0 / (2.0 * sin(Double.pi / Double(order) * (Double(k) + 0.5)))
    }
    if order % 2 != 0 { qs.append(nil) }
    return qs
  }

  /// Q of each section of a Linkwitz-Riley filter of (even) `order`: two
  /// Butterworth filters of half the order in series. When the half order
  /// is odd, the two first-order sections combine into one second-order
  /// section with Q 0.5.
  public static func linkwitzRileyQ(order: Int) -> [Double] {
    guard order >= 2, order % 2 == 0 else { return [] }
    let half = butterworthQ(order: order / 2).compactMap { $0 }
    return half + half + (order % 4 != 0 ? [0.5] : [])
  }

  /// The PEQ bands, from `bands` or the five-point fields.
  var peqBands: [PeqBand]? {
    switch type {
    case .nPointPeq:
      return bands
    case .fivePointPeq:
      let fields = [
        (fls, qls, gls), (fp1, qp1, gp1), (fp2, qp2, gp2), (fp3, qp3, gp3), (fhs, qhs, ghs),
      ]
      var result: [PeqBand] = []
      for (f, q, g) in fields {
        guard let f, let q, let g else { return nil }
        result.append(PeqBand(freq: f, q: q, gain: g))
      }
      return result
    default:
      return nil
    }
  }

  /// The biquads this combo runs, in processing order. Call `validate`
  /// first.
  public func sections(sampleRate: Int) -> [ComboSection] {
    let nyquist = Double(sampleRate) / 2.0
    switch type {
    case .butterworthLowpass, .butterworthHighpass, .linkwitzRileyLowpass,
      .linkwitzRileyHighpass:
      let highpass = type == .butterworthHighpass || type == .linkwitzRileyHighpass
      let order = order ?? 0
      let qs: [Double?] =
        type == .butterworthLowpass || type == .butterworthHighpass
        ? Self.butterworthQ(order: order) : Self.linkwitzRileyQ(order: order)
      return qs.enumerated().map { k, q in
        let kind: BiquadType =
          q == nil
          ? (highpass ? .highpassFO : .lowpassFO) : (highpass ? .highpass : .lowpass)
        return ComboSection(
          position: k, parameters: BiquadParameters(type: kind, freq: freq, q: q ?? 0.707))
      }

    case .tilt:
      // A shelf that doesn't fit below Nyquist is left out.
      let gain = gain ?? 0
      var result: [ComboSection] = []
      if 110.0 < nyquist {
        result.append(
          ComboSection(
            position: 0,
            parameters: BiquadParameters(type: .lowshelf, freq: 110, gain: -gain / 2, q: 0.35)))
      }
      if 3500.0 < nyquist {
        result.append(
          ComboSection(
            position: 1,
            parameters: BiquadParameters(type: .highshelf, freq: 3500, gain: gain / 2, q: 0.35)))
      }
      return result

    case .graphicEqualizer:
      let gains = gains ?? []
      guard !gains.isEmpty else { return [] }
      let low = freqMin ?? Self.defaultFreqMin
      let high = freqMax ?? Self.defaultFreqMax
      let octaves = Self.graphicEqBandwidth(count: gains.count, freqMin: low, freqMax: high)
      return gains.enumerated().compactMap { k, gain in
        guard abs(gain) > 0.001 else { return nil }
        let freq = Self.graphicEqBandCenter(
          index: k, count: gains.count, freqMin: low, freqMax: high)
        return ComboSection(
          position: k,
          parameters: BiquadParameters(
            type: .peaking, freq: freq, gain: gain, bandwidth: octaves))
      }

    case .fivePointPeq, .nPointPeq:
      let bands = peqBands ?? []
      return bands.enumerated().compactMap { k, band in
        guard abs(band.gain) > 0.001 else { return nil }
        return ComboSection(
          position: k, parameters: Self.peqParameters(band, index: k, count: bands.count))
      }
    }
  }

  /// A PEQ band as a biquad: the first is a low shelf, the last a high
  /// shelf, the rest peaks.
  private static func peqParameters(_ band: PeqBand, index: Int, count: Int) -> BiquadParameters
  {
    let kind: BiquadType = index == 0 ? .lowshelf : index == count - 1 ? .highshelf : .peaking
    return BiquadParameters(type: kind, freq: band.freq, gain: band.gain, q: band.q)
  }

  /// Reject a combo that couldn't be built at `sampleRate`, including any
  /// of its sections being out of range or unstable.
  public func validate(sampleRate: Int) throws {
    let nyquist = Double(sampleRate) / 2.0
    func checkFreq() throws {
      guard let freq, freq > 0 else {
        throw ConfigError.invalidFilter("Frequency must be > 0")
      }
      guard freq < nyquist else {
        throw ConfigError.invalidFilter("Frequency must be < samplerate/2")
      }
    }

    switch type {
    case .butterworthLowpass, .butterworthHighpass:
      try checkFreq()
      guard let order, order > 0 else {
        throw ConfigError.invalidFilter("Butterworth order must be larger than zero")
      }
    case .linkwitzRileyLowpass, .linkwitzRileyHighpass:
      try checkFreq()
      guard let order, order > 0, order % 2 == 0 else {
        throw ConfigError.invalidFilter("Linkwitz-Riley order must be an even non-zero number")
      }
    case .tilt:
      guard let gain else {
        throw ConfigError.invalidFilter("Tilt: gain must be set")
      }
      guard gain > -100, gain < 100 else {
        throw ConfigError.invalidFilter("Tilt gain must be in (-100, 100) dB")
      }
    case .fivePointPeq, .nPointPeq:
      guard let bands = peqBands else {
        throw ConfigError.invalidFilter("FivePointPeq needs every frequency, Q and gain")
      }
      guard bands.count >= 2 else {
        throw ConfigError.invalidFilter(
          "At least two bands are needed, for the low and high shelves")
      }
      // Every band is checked, including those at 0 dB that are left out.
      for (k, band) in bands.enumerated() {
        try Self.peqParameters(band, index: k, count: bands.count)
          .validate(sampleRate: sampleRate)
      }
      for k in bands.indices.dropFirst() where bands[k].freq < bands[k - 1].freq {
        throw ConfigError.invalidFilter("Band frequencies must not decrease along the list")
      }
    case .graphicEqualizer:
      let fMin = freqMin ?? Self.defaultFreqMin
      let fMax = freqMax ?? Self.defaultFreqMax
      guard fMin > 0, fMax > 0 else {
        throw ConfigError.invalidFilter("Min and max frequencies must be > 0")
      }
      guard fMin < nyquist, fMax < nyquist else {
        throw ConfigError.invalidFilter("Min and max frequencies must be < samplerate/2")
      }
      guard fMin < fMax else {
        throw ConfigError.invalidFilter("Min frequency must be lower than max frequency")
      }
      for gain in gains ?? [] where !(-40.0...40.0).contains(gain) {
        throw ConfigError.invalidFilter("Equalizer gains must be within ±40 dB")
      }
    }

    for section in sections(sampleRate: sampleRate) {
      try section.parameters.validate(sampleRate: sampleRate)
    }
  }
}
