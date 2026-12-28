import DSPAudio
import DSPConfig

/// A `Delay` filter: a ring buffer of whole samples, plus, with
/// `subsample`, a Thiran all-pass section for the fractional part.
///
/// The line is allocated when the filter is built, so `process` never
/// allocates.
public struct DelayFilter: Filter {
  /// The last `line.count` input samples, oldest at `readIndex`.
  private var line: [Sample]
  private var readIndex = 0
  /// Fractional-delay all-pass, when `subsample` asked for one.
  private var allpass: BiquadFilter?
  private let allpassCoefficients: BiquadCoefficients?

  init(parameters: DelayParameters, sampleRate: Int) throws {
    try parameters.validate(sampleRate: sampleRate)
    let design = Self.design(
      samples: parameters.samples(sampleRate: sampleRate),
      subsample: parameters.subsample ?? false)
    line = [Sample](repeating: 0, count: design.wholeSamples)
    allpassCoefficients = design.allpass
    allpass = design.allpass.map { BiquadFilter(coefficients: $0) }
  }

  /// Whole samples of the delay line.
  public var wholeSamples: Int { line.count }

  /// Splits a delay into whole samples and, when fractional, a Thiran
  /// all-pass filter for the remaining subsample offset.
  ///
  /// - Parameters:
  ///   - samples: Target delay in samples. Non-finite or negative values
  ///     return `(0, nil)`.
  ///   - subsample: Whether to synthesize a Thiran all-pass for non-integer
  ///     delays. When `false`, returns the nearest integer delay with `nil`.
  /// - Returns: A tuple of `(wholeSamples, allpass)`. Exact integer delays
  ///   (within `1e-9` samples) and delays `< 0.1` samples omit the all-pass
  ///   (`allpass == nil`). Delays in `[0.1, 1.2)` use a 1st-order Thiran
  ///   section with `wholeSamples == 0`; delays `>= 1.2` use a 2nd-order
  ///   Thiran section with `wholeSamples = max(0, Int((samples - 2).rounded()))`
  ///   and `d = samples - Double(wholeSamples)`.
  static func design(samples: Double, subsample: Bool)
    -> (wholeSamples: Int, allpass: BiquadCoefficients?)
  {
    guard samples.isFinite, samples >= 0 else { return (0, nil) }

    let nearestInt = samples.rounded()
    let integerTolerance: Double = 1e-9
    if abs(samples - nearestInt) <= integerTolerance {
      return (Int(nearestInt), nil)
    }

    guard subsample else { return (Int(nearestInt), nil) }
    if samples < 0.1 { return (0, nil) }

    // 1st-order Thiran while there are no whole samples to spare. It runs a
    // little past 1.0 because the 2nd-order section has a pole that reaches
    // z = -1 as its delay falls to 1.0, so just above that it would ring
    // near Nyquist.
    if samples < 1.2 {
      let c = (1.0 - samples) / (1.0 + samples)
      return (0, BiquadCoefficients(b0: c, b1: 1.0, b2: 0.0, a1: c, a2: 0.0))
    }

    // 2nd-order Thiran; for delays >= 2.5 this centers d near [1.5, 2.5].
    let whole = max(0, Int((samples - 2.0).rounded()))
    let d = samples - Double(whole)
    let c1 = 2.0 * (2.0 - d) / (1.0 + d)
    let c2 = ((2.0 - d) * (1.0 - d)) / ((2.0 + d) * (1.0 + d))
    return (whole, BiquadCoefficients(b0: c2, b1: c1, b2: 1.0, a1: c1, a2: c2))
  }

  public mutating func process(_ samples: inout MutableSpan<Sample>) {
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
