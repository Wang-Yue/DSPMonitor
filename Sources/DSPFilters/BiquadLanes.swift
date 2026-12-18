import DSPAudio

// Biquad cascades on several channels at once, one channel per SIMD lane.
//
// A single cascade is bound by each section's feedback (y -> s1 -> y, two
// fused multiply-adds per sample), not by arithmetic. Two things hide that
// latency, and this kernel uses both:
//
// - Lanes: channels running the same cascade position are independent, so
//   one vector instruction advances each channel's section at once.
// - Skew: in each iteration section k works on sample n - k, the output
//   section k - 1 produced in the previous iteration. The sections of a pass
//   then have no dependency on each other within an iteration, and their
//   feedback chains overlap. Without the skew, all sections work on sample n
//   and the CPU has to find that overlap itself, many iterations ahead. Wide
//   cores like Apple's manage it; x86 cores run out of scheduler entries.
//
// Every section still sees its own samples in order and does exactly the
// arithmetic of `BiquadFilter.tick`, so the output is bit-identical to
// running each channel's cascade on its own.

extension BiquadCascade {
  /// Most channels `process(lanes:...)` runs together.
  public static let maxLanes = 4

  /// Runs `count` cascades (2 or 4) together: `cascades[k]` filters the
  /// channel starting at `starts[k]` in `samples`, over `frames` samples.
  ///
  /// All the cascades must have the same number of sections, and the
  /// channels must not overlap.
  public static func process(
    lanes cascades: inout InlineArray<4, BiquadCascade>,
    count: Int,
    starts: InlineArray<4, Int>,
    frames: Int,
    samples: inout MutableSpan<PrcFmt>
  ) {
    precondition(count == 2 || count == 4, "Lane kernel runs 2 or 4 channels")
    let sections = cascades[0].count
    for lane in 0..<count {
      precondition(cascades[lane].count == sections, "Lane cascades differ in length")
      precondition(
        starts[lane] >= 0 && starts[lane] + frames <= samples.count, "Lane channel out of range")
      for other in 0..<lane {
        precondition(
          starts[lane] >= starts[other] + frames || starts[other] >= starts[lane] + frames,
          "Lane channels overlap")
      }
    }
    samples.withUnsafeMutableBufferPointer { buffer in
      guard let base = buffer.baseAddress else { return }
      if count == 2 {
        unsafe runPasses(SIMD2<PrcFmt>.self, &cascades, sections, base, starts, frames)
      } else {
        unsafe runPasses(SIMD4<PrcFmt>.self, &cascades, sections, base, starts, frames)
      }
    }
  }

  /// Splits the cascade into passes of at most four skewed sections, as
  /// even as possible (8 runs as 4 + 4, 7 as 4 + 3, 6 as 3 + 3).
  ///
  /// Four is where the registers run out: each skewed section keeps two
  /// state vectors and a pending output live, and x86-64 has 16 vector
  /// registers. Measured on Haswell with four lanes: 1.10, 0.64 and 0.47 ns
  /// per section and channel at depths 1, 2 and 4.
  private static func runPasses<Lanes: SIMD>(
    _: Lanes.Type, _ cascades: inout InlineArray<4, BiquadCascade>, _ sections: Int,
    _ base: UnsafeMutablePointer<PrcFmt>, _ starts: InlineArray<4, Int>, _ frames: Int
  ) where Lanes.Scalar == PrcFmt {
    let passes = (sections + 3) / 4
    var first = 0
    for pass in 0..<passes {
      let remaining = passes - pass
      let size = (sections - first + remaining - 1) / remaining
      switch size {
      case 1:
        unsafe run(LastStage<Lanes>.self, &cascades, first, base, starts, frames)
      case 2:
        unsafe run(LinkStage<LastStage<Lanes>>.self, &cascades, first, base, starts, frames)
      case 3:
        unsafe run(
          LinkStage<LinkStage<LastStage<Lanes>>>.self, &cascades, first, base, starts, frames)
      default:
        unsafe run(
          LinkStage<LinkStage<LinkStage<LastStage<Lanes>>>>.self, &cascades, first, base, starts,
          frames)
      }
      first += size
    }
  }

  /// One skewed pass: sections `first ..< first + depth` over all frames.
  ///
  /// Iteration i feeds sample i to the first section, and section k of the
  /// pass works on sample i - k. Section k is idle while i - k is outside
  /// the chunk, which happens in the first and last `depth - 1` iterations
  /// (the ramp and the drain); those run the masked step.
  private static func run<Stage: LaneStage>(
    _: Stage.Type, _ cascades: inout InlineArray<4, BiquadCascade>, _ first: Int,
    _ base: UnsafeMutablePointer<PrcFmt>, _ starts: InlineArray<4, Int>, _ n: Int
  ) {
    typealias Lanes = Stage.Lanes
    let width = Lanes.scalarCount
    var stage = Stage(first: first) { LaneSection(cascades, section: $0) }
    let last = Stage.depth - 1

    @inline(__always) func load(_ i: Int) -> Lanes {
      var x = Lanes()
      for lane in 0..<width { x[lane] = unsafe base[starts[lane] + i] }
      return x
    }
    @inline(__always) func store(_ y: Lanes, _ i: Int) {
      for lane in 0..<width { unsafe base[starts[lane] + i] = y[lane] }
    }
    @inline(__always) func masked(_ i: Int) {
      let x = i < n ? load(i) : Lanes()
      let lo = max(0, i - n + 1)
      let hi = min(last, i)
      let y = stage.step(x, level: 0, lo: lo, hi: hi)
      if hi == last { store(y, i - last) }
    }

    for i in 0..<min(last, n + last) { masked(i) }
    if n > last {
      for i in last..<n { store(stage.step(load(i)), i - last) }
    }
    for i in max(last, n)..<(n + last) { masked(i) }

    stage.save(first: first) { $1.store(into: &cascades, section: $0) }
  }
}

/// One cascade position across the lanes: lane k holds that section of
/// channel k's cascade.
struct LaneSection<Lanes: SIMD> where Lanes.Scalar == PrcFmt {
  var b0 = Lanes(), b1 = Lanes(), b2 = Lanes(), na1 = Lanes(), na2 = Lanes()
  var s1 = Lanes(), s2 = Lanes()

  init(_ cascades: borrowing InlineArray<4, BiquadCascade>, section: Int) {
    for lane in 0..<Lanes.scalarCount {
      let filter = cascades[lane][section: section]
      let c = filter.coefficients
      b0[lane] = c.b0
      b1[lane] = c.b1
      b2[lane] = c.b2
      na1[lane] = -c.a1
      na2[lane] = -c.a2
      (s1[lane], s2[lane]) = filter.delayLine
    }
  }

  func store(into cascades: inout InlineArray<4, BiquadCascade>, section: Int) {
    for lane in 0..<Lanes.scalarCount {
      cascades[lane][section: section].delayLine = (s1[lane], s2[lane])
      cascades[lane][section: section].flushSubnormals()
    }
  }

  /// `BiquadFilter.tick`, lane by lane.
  @inline(__always)
  mutating func tick(_ x: Lanes) -> Lanes {
    let y = s1.addingProduct(b0, x)
    s1 = s2.addingProduct(b1, x).addingProduct(na1, y)
    s2 = (b2 * x).addingProduct(na2, y)
    return y
  }
}

/// A skewed pass of sections, built as a type-level list so each depth
/// compiles to straight-line code with the state in registers.
protocol LaneStage {
  associatedtype Lanes: SIMD where Lanes.Scalar == PrcFmt
  static var depth: Int { get }
  init(first: Int, _ load: (Int) -> LaneSection<Lanes>)
  func save(first: Int, _ body: (Int, LaneSection<Lanes>) -> Void)
  /// Feed `x` to the first section, and return the last one's output.
  mutating func step(_ x: Lanes) -> Lanes
  /// `step`, but only sections `lo ... hi` of the pass run; `level` is
  /// this stage's position in it.
  mutating func step(_ x: Lanes, level: Int, lo: Int, hi: Int) -> Lanes
}

/// The last section of a pass.
struct LastStage<Lanes: SIMD>: LaneStage where Lanes.Scalar == PrcFmt {
  var section: LaneSection<Lanes>

  static var depth: Int { 1 }

  init(first: Int, _ load: (Int) -> LaneSection<Lanes>) {
    section = load(first)
  }

  func save(first: Int, _ body: (Int, LaneSection<Lanes>) -> Void) {
    body(first, section)
  }

  @inline(__always)
  mutating func step(_ x: Lanes) -> Lanes { section.tick(x) }

  @inline(__always)
  mutating func step(_ x: Lanes, level: Int, lo: Int, hi: Int) -> Lanes {
    lo <= level && level <= hi ? section.tick(x) : x
  }
}

/// A section followed by the rest of the pass. `pending` is this section's
/// output from the previous iteration, which the rest works on now.
struct LinkStage<Rest: LaneStage>: LaneStage {
  typealias Lanes = Rest.Lanes
  var section: LaneSection<Lanes>
  var pending = Lanes()
  var rest: Rest

  static var depth: Int { Rest.depth + 1 }

  init(first: Int, _ load: (Int) -> LaneSection<Lanes>) {
    section = load(first)
    rest = Rest(first: first + 1, load)
  }

  func save(first: Int, _ body: (Int, LaneSection<Lanes>) -> Void) {
    body(first, section)
    rest.save(first: first + 1, body)
  }

  @inline(__always)
  mutating func step(_ x: Lanes) -> Lanes {
    let out = rest.step(pending)
    pending = section.tick(x)
    return out
  }

  @inline(__always)
  mutating func step(_ x: Lanes, level: Int, lo: Int, hi: Int) -> Lanes {
    let out = rest.step(pending, level: level + 1, lo: lo, hi: hi)
    if lo <= level && level <= hi { pending = section.tick(x) }
    return out
  }
}
