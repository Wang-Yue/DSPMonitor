// RME ADI-2 DAC Loudness Curves
// https://www.rme-audio.de/downloads/adi2dac_e.pdf

import DSPAudio
import DSPConfig
#if canImport(FoundationEssentials)
  // Not Foundation: it would pull ICU into the Windows APO.
  import FoundationEssentials
  #if canImport(ucrt)
    import ucrt
  #elseif canImport(Glibc)
    import Glibc
  #endif
#else
  import Foundation
#endif

/// Volume-dependent bass/treble boost. Follows the current volume of its
/// fader (Main unless the parameters choose an aux fader); the pipeline
/// attaches the engine's parameters, and without them the filter passes
/// audio through.
public struct LoudnessFilter: Filter {
  private let sampleRate: Int
  private let params: LoudnessParameters

  /// High shelf (section 0) then low shelf (section 1), in one pass.
  private var shelves: BiquadCascade = {
    var cascade = BiquadCascade(BiquadFilter(coefficients: .passthrough))
    _ = cascade.append(BiquadFilter(coefficients: .passthrough))
    return cascade
  }()

  private var lastVolume: PrcFmt = 0.0
  private var hasCoefficients = false
  private var isActive = false
  private var midbandGain: PrcFmt = 1.0

  public let fader: Fader
  private var faderState: FaderState?

  /// The engine's fader state. Setting it picks this filter's fader.
  public var processingParameters: ProcessingParameters? {
    didSet { faderState = processingParameters?.fader(fader) }
  }

  init(parameters: LoudnessParameters, sampleRate: Int) {
    self.sampleRate = sampleRate
    self.params = parameters
    self.fader = parameters.fader ?? .main
  }

  public mutating func process(_ samples: inout MutableSpan<PrcFmt>) {
    guard let volume = faderState?.currentVolume else { return }

    if !hasCoefficients || abs(volume - lastVolume) > 0.01 {
      lastVolume = volume
      hasCoefficients = true
      recomputeShelves(volume: volume)
    }
    guard isActive else { return }

    shelves.process(&samples)
    if midbandGain != 1.0 {
      DSPOps.scalarMultiply(&samples, by: midbandGain)
    }
  }

  /// Continue from `source`: take over its shelves (coefficients and delay
  /// lines) and recompute them for this filter's own parameters on the next
  /// chunk. The recompute updates coefficients in place, exactly as a
  /// volume change does, so the shelves keep ringing without a reset.
  mutating func takeState(from source: LoudnessFilter) {
    for section in 0..<2 {
      shelves.copySection(section, from: source.shelves.section(section))
    }
    isActive = source.isActive
    midbandGain = source.midbandGain
    hasCoefficients = false
  }

  /// The compensation `parameters` apply at `volume` dB: low and high shelf
  /// coefficients and the midband gain in dB. `active` is false when the
  /// volume is at or above the reference, where the filter passes audio
  /// through. Allocation-free.
  public static func curve(
    parameters: LoudnessParameters, volume: Double, sampleRate: Int
  ) -> (active: Bool, low: BiquadCoefficients, high: BiquadCoefficients, midbandDB: Double) {
    let ref = parameters.referenceLevel ?? -25.0
    let boostFactor = max(0.0, min(1.0, (ref - volume) / 20.0))
    let lowBoost = (parameters.lowBoost ?? 10.0) * boostFactor
    let highBoost = (parameters.highBoost ?? 10.0) * boostFactor
    let midbandDB = parameters.attenuateMid == true ? -max(lowBoost, highBoost) : 0

    // Low shelf at 70 Hz and high shelf at 3500 Hz, 12 dB/oct slope.
    let low = BiquadParameters(type: .lowshelf, freq: 70.0, gain: lowBoost, slope: 12.0)
    let high = BiquadParameters(type: .highshelf, freq: 3500.0, gain: highBoost, slope: 12.0)
    return (
      boostFactor > 0.001,
      BiquadCoefficients.compute(parameters: low, sampleRate: sampleRate) ?? .passthrough,
      BiquadCoefficients.compute(parameters: high, sampleRate: sampleRate) ?? .passthrough,
      midbandDB
    )
  }

  /// Allocation-free: only scalar math and in-place coefficient updates,
  /// which keep the shelves' delay lines (no clicks).
  private mutating func recomputeShelves(volume: PrcFmt) {
    let curve = Self.curve(parameters: params, volume: Double(volume), sampleRate: sampleRate)
    isActive = curve.active
    midbandGain = abs(curve.midbandDB) > 0.001 ? PrcFmt.fromDB(curve.midbandDB) : 1.0
    shelves.update(section: 1, coefficients: curve.low)
    shelves.update(section: 0, coefficients: curve.high)
  }
}
