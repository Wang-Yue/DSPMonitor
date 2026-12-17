import DSPAudio
import DSPConfig

public struct GainFilter: Filter {
  private let linearGain: PrcFmt
  private let muted: Bool

  /// A pass-through gain, used as a placeholder when moving filters out of
  /// an array.
  public static let unity = GainFilter(parameters: GainParameters(gain: 0))

  init(parameters: GainParameters) {
    self.muted = parameters.mute ?? false
    let gainValue = parameters.gain ?? 0.0
    var computedGain = parameters.scale == .linear ? gainValue : PrcFmt.fromDB(gainValue)
    if parameters.inverted == true {
      computedGain *= -1.0
    }
    self.linearGain = computedGain
  }

  public mutating func process(_ samples: inout MutableSpan<PrcFmt>) {
    apply(&samples)
  }

  /// Stateless, so it can also be applied without mutating the filter.
  func apply(_ samples: inout MutableSpan<PrcFmt>) {
    if muted {
      DSPOps.clear(&samples)
    } else if linearGain != 1.0 {
      DSPOps.scalarMultiply(&samples, by: linearGain)
    }
  }
}
