import DSPAudio
import DSPConfig

/// A `Delay` filter: a ring buffer of whole samples, plus, with
/// `subsample`, a Thiran all-pass section for the fractional part.
///
/// The line is allocated when the filter is built, so `process` never
/// allocates.
public struct DelayFilter: Filter {
  /// The last `line.count` input samples, oldest at `readIndex`.
  private var line: [PrcFmt]
  private var readIndex = 0
  /// Fractional-delay all-pass, when `subsample` asked for one.
  private var allpass: BiquadFilter?
  private let allpassCoefficients: BiquadCoefficients?

  init(parameters: DelayParameters, sampleRate: Int) throws {
    try parameters.validate(sampleRate: sampleRate)
    let design = Self.design(
      samples: parameters.samples(sampleRate: sampleRate),
      subsample: parameters.subsample ?? false)
    line = [PrcFmt](repeating: 0, count: design.wholeSamples)
    allpassCoefficients = design.allpass
    allpass = design.allpass.map { BiquadFilter(coefficients: $0) }
  }

  /// Whole samples of the delay line.
  public var wholeSamples: Int { line.count }

  /// Split a delay into whole samples and, for a subsample delay, a Thiran
  /// all-pass for the rest.
  ///
  /// A first-order all-pass covers delays below 1.1 samples (it isn't
  /// usable below 0.1). Longer delays move one or two samples from the
  /// line into a second-order all-pass, whose delay then stays in
  /// [1.1, 2.1) samples, where it is stable and flat.
  static func design(samples: Double, subsample: Bool)
    -> (wholeSamples: Int, allpass: BiquadCoefficients?)
  {
    guard samples.isFinite, samples >= 0 else { return (0, nil) }
    guard subsample else { return (Int(samples.rounded()), nil) }
    if samples < 0.1 { return (0, nil) }
    if samples < 1.1 {
      let c = (1.0 - samples) / (1.0 + samples)
      return (0, BiquadCoefficients(b0: c, b1: 1, b2: 0, a1: c, a2: 0))
    }
    var whole = samples.rounded(.down) - 1
    var fraction = samples - samples.rounded(.down) + 1
    if fraction < 1.1 {
      whole -= 1
      fraction += 1
    }
    let c1 = 2.0 * (2.0 - fraction) / (1.0 + fraction)
    let c2 = ((2.0 - fraction) / (2.0 + fraction)) * ((1.0 - fraction) / (1.0 + fraction))
    return (Int(whole), BiquadCoefficients(b0: c2, b1: c1, b2: 1, a1: c1, a2: c2))
  }

  public mutating func process(_ samples: inout MutableSpan<PrcFmt>) {
    let count = line.count
    if count > 0 {
      var r = readIndex
      for i in samples.indices {
        let delayed = line[r]
        line[r] = samples[i]
        samples[i] = delayed
        r += 1
        if r == count { r = 0 }
      }
      readIndex = r
    }
    if var section = allpass {
      section.process(&samples)
      allpass = section
    }
  }

  /// Continue from `source`'s delay line after a rebuild. Only a line of the
  /// same length (and the same all-pass) means anything: the samples are
  /// read back by age, so with any other length they would replay at the
  /// wrong time. Then nothing carries over and the new delay starts silent.
  ///
  /// Copies the line in place: allocation-free, linear in its length.
  mutating func takeState(from source: DelayFilter) {
    guard source.line.count == line.count else { return }
    switch (allpassCoefficients, source.allpassCoefficients) {
    case (nil, nil):
      break
    case (let mine?, let theirs?) where mine == theirs:
      if var section = allpass, let old = source.allpass {
        section.takeState(from: old)
        allpass = section
      }
    default:
      return
    }
    for i in line.indices { line[i] = source.line[i] }
    readIndex = source.readIndex
  }
}
