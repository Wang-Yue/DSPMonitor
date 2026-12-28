// Hot-path allocation hygiene tests. Each test exercises a component's
// per-chunk inner loop under `AllocationCounter` and asserts the body is
// allocation-free in steady state.
//
// The `< 10` bound is enforced only in release builds. In debug, Swift
// doesn't inline generic and `@inlinable` helpers, so closure contexts and
// extra ARC traffic produce allocations that disappear under `-c release`.
// The debug path still prints the count; only release fails on regression.
//
// The logger is deliberately not covered: it formats on the calling thread
// and is never used on an IO thread.

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif
import Foundation
import Synchronization
import Testing

@testable import DSPAudio
@testable import DSPBackend
@testable import DSPConfig
@testable import DSPEngine
@testable import DSPFFT
@testable import DSPFilters
@testable import DSPLogging
@testable import DSPMixer
@testable import DSPPipeline

private let stereo = StreamFormat(sampleRate: 48000, channels: 2)

// MARK: - Allocation counter
//
// Per-thread heap allocation counter, used by the tests below to assert
// hot-path code is allocation-free.
//
// Hooks `malloc_logger`, the same global function pointer Instruments'
// Allocations track uses to observe every malloc / free / realloc in the
// process. The hook is documented in Apple's open-source libmalloc and
// has been stable for many macOS releases, but the symbol is technically
// private — we look it up via `dlsym` so the helper fails closed
// (returning `nil` from `count`) on a future OS that no longer exposes
// it, rather than crashing the test suite.
//
// The callback fires on whichever thread invoked the underlying malloc,
// so we filter by `pthread_self()` to count only allocations performed
// on the thread that called `count(...)`. This keeps the measurement
// meaningful when other threads (background Dispatch queues, Swift
// runtime workers) happen to allocate during the same window.
//
// Why allocation count and not wall-clock variance: variance-based
// proxies are flaky under scheduler load. Counting alloc events is a
// direct measurement and it catches transient `Array` CoW patterns
// (alloc-then-free inside the same call) that a `blocks_in_use`
// snapshot would miss.

private enum AllocationCounter {
  /// Matches the libmalloc signature: `void (*)(uint32_t type,
  /// uintptr_t arg1, uintptr_t arg2, uintptr_t arg3, uintptr_t result,
  /// uint32_t num_hot_frames_to_skip)`.
  fileprivate typealias MallocLogger =
    @convention(c) (
      UInt32, UInt, UInt, UInt, UInt, UInt32
    ) -> Void

  /// `MALLOC_LOG_TYPE_ALLOCATE` from libmalloc's private header. Set on
  /// `malloc` / `calloc` events and on the alloc half of `realloc`
  /// (which is reported as `ALLOCATE | DEALLOCATE = 6`).
  private static let allocBit: UInt32 = 2

  /// `&malloc_logger`, found via `dlsym`. `nil` means the hook isn't
  /// exposed by the loaded libmalloc — `count(_:)` returns `nil` so
  /// callers can skip the assertion gracefully.
  ///
  /// `nonisolated(unsafe)` because the value is constant after init —
  /// the dlsym lookup runs once and the pointer never changes — and
  /// the pointee is accessed under our own synchronisation discipline
  /// (only one `count(_:)` may be active at a time).
  nonisolated(unsafe) private static let loggerVar: UnsafeMutablePointer<MallocLogger?>? = {
    guard let handle = dlopen(nil, RTLD_LAZY),
      let sym = dlsym(handle, "malloc_logger")
    else { return nil }
    return sym.assumingMemoryBound(to: MallocLogger?.self)
  }()

  private static let counter = Atomic<UInt64>(0)
  /// Bit-pattern of `pthread_self()` for the thread currently being
  /// measured, or 0 when no measurement is active. Stored as an
  /// `Atomic<UInt>` so the malloc callback (which can fire from any
  /// thread) sees a consistent value.
  private static let watchedThreadBits = Atomic<UInt>(0)

  private static func currentThreadBits() -> UInt {
    #if canImport(Darwin)
      return UInt(bitPattern: Int(bitPattern: pthread_self()))
    #else
      return UInt(pthread_self())
    #endif
  }

  private static let mallocLogger: MallocLogger = { type, _, _, _, result, _ in
    guard type & allocBit != 0, result != 0 else { return }
    let watched = watchedThreadBits.load(ordering: .acquiring)
    guard watched != 0 else { return }
    if currentThreadBits() == watched {
      counter.wrappingAdd(1, ordering: .relaxed)
    }
  }

  /// Run `body` and return the number of heap allocation events
  /// observed on the calling thread during its execution. Returns `nil`
  /// when the platform's `malloc_logger` hook isn't reachable.
  ///
  /// Only one `count(_:)` invocation can be active in the process at a
  /// time; nesting is not supported (the inner call would overwrite
  /// the outer call's hook).
  static func count<R>(_ body: () throws -> R) rethrows -> (allocations: UInt64?, result: R) {
    guard let loggerVar = loggerVar else {
      let r = try body()
      return (nil, r)
    }
    let myBits = currentThreadBits()
    let prev = loggerVar.pointee
    counter.store(0, ordering: .relaxed)
    watchedThreadBits.store(myBits, ordering: .releasing)
    loggerVar.pointee = mallocLogger
    defer {
      loggerVar.pointee = prev
      watchedThreadBits.store(0, ordering: .releasing)
    }
    let r = try body()
    return (counter.load(ordering: .relaxed), r)
  }
}

// MARK: - Tests

#if canImport(Darwin)
  private let hasMallocLogger = true
#else
  private let hasMallocLogger = false
#endif

@Suite(.serialized, .enabled(if: hasMallocLogger, "malloc_logger is macOS-only"))
struct HotPathAllocationTests {

  // MARK: - Filters

  @Test func Biquad_AllocationFree() {
    // Lowpass-ish coefficients. The hot path is the same regardless of
    // values; we just need a stable, non-zero filter so the inner loop
    // exercises the multiply-adds.
    let coeffs = BiquadCoefficients(b0: 0.25, b1: 0.5, b2: 0.25, a1: -0.5, a2: 0.1)
    var filter = BiquadFilter(coefficients: coeffs)
    var wave = sine(frames: 1024, freqHz: 1000, sampleRate: 44100)

    assertAllocationFree(label: "Biquad") { _ in
      var span = wave.mutableSpan
      filter.process(&span)
    }
  }

  @Test func BiquadCascade_AllocationFree() {
    // Through `AnyFilter`, the way the pipeline runs it, so the enum
    // payload extraction is covered too.
    let coeffs = BiquadCoefficients(b0: 0.25, b1: 0.5, b2: 0.25, a1: -0.5, a2: 0.1)
    var filters = AnyFilter.merged(
      Array(repeating: .biquads(BiquadCascade(BiquadFilter(coefficients: coeffs))), count: 4))
    var wave = sine(frames: 1024, freqHz: 1000, sampleRate: 44100)

    assertAllocationFree(label: "BiquadCascade") { _ in
      var span = wave.mutableSpan
      filters[0].process(&span)
    }
  }

  @Test func Gain_AllocationFree() {
    var fp = GainParameters()
    fp.gain = -6.0
    fp.scale = .dB
    var filter = GainFilter(parameters: fp)
    var wave = sine(frames: 1024, freqHz: 1000, sampleRate: 44100)

    assertAllocationFree(label: "Gain") { _ in
      var span = wave.mutableSpan
      filter.process(&span)
    }
  }

  @Test func Volume_AllocationFree() {
    let params = ProcessingParameters()
    params.targetVolume = -6.0
    params.isMuted = false
    var filter = VolumeFilter(processingParameters: params)
    var wave = sine(frames: 1024, freqHz: 1000, sampleRate: 44100)

    assertAllocationFree(label: "Volume") { _ in
      var span = wave.mutableSpan
      filter.process(&span)
    }
  }

  @Test func FaderVolume_AllocationFree() throws {
    let params = ProcessingParameters()
    var filter = try FilterFactory.create(
      config: .volume(VolumeParameters(rampTime: 5, fader: .aux2)), sampleRate: 44100)
    filter.attach(params)
    var wave = sine(frames: 1024, freqHz: 1000, sampleRate: 44100)

    assertAllocationFree(label: "FaderVolume") { i in
      // Retarget every iteration so the ramp runs on the hot path too.
      params.fader(.aux2).targetVolume = -6.0 - Double(i % 2)
      params.fader(.aux2).isMuted = i % 3 == 0
      var span = wave.mutableSpan
      filter.process(&span)
    }
  }

  @Test func Delay_AllocationFree() throws {
    // Subsample delay: the ring buffer and the all-pass both run.
    var filter = try FilterFactory.create(
      config: .delay(DelayParameters(delay: 1.234, delayUnit: .ms, subsample: true)),
      sampleRate: 44100)
    var wave = sine(frames: 1024, freqHz: 1000, sampleRate: 44100)

    assertAllocationFree(label: "Delay") { _ in
      var span = wave.mutableSpan
      filter.process(&span)
    }
  }

  @Test func Convolution_AllocationFree() throws {
    // Three segments, so the history ring and the multiply-accumulate run.
    let taps = (0..<2500).map { i in exp(-Double(i) / 300) * (i % 2 == 0 ? 1 : -0.5) }
    var filter = try FilterFactory.create(
      config: .conv(ConvParameters(type: .values, values: taps)), sampleRate: 44100,
      chunkSize: 1024)
    var wave = sine(frames: 1024, freqHz: 1000, sampleRate: 44100)

    assertAllocationFree(label: "Convolution") { _ in
      var span = wave.mutableSpan
      filter.process(&span)
    }
  }

  @Test func ConvolutionShortCalls_AllocationFree() throws {
    // Calls shorter than the segment, and ones across block boundaries.
    let taps = (0..<2500).map { i in exp(-Double(i) / 300) * (i % 2 == 0 ? 1 : -0.5) }
    var filter = try FilterFactory.create(
      config: .conv(ConvParameters(type: .values, values: taps)), sampleRate: 44100,
      chunkSize: 1024)
    var wave = sine(frames: 700, freqHz: 1000, sampleRate: 44100)

    assertAllocationFree(label: "Convolution, short calls") { _ in
      var span = wave.mutableSpan
      filter.process(&span)
    }
  }

  @Test func RealFFT_AllocationFree() throws {
    var fft = try RealFFT<Double>(length: 2048)
    let wave = sine(frames: 2048, freqHz: 1000, sampleRate: 44100)
    var real = [Sample](repeating: 0, count: fft.spectrumLength)
    var imag = real
    var back = wave

    assertAllocationFree(label: "RealFFT") { _ in
      var r = real.mutableSpan
      var i = imag.mutableSpan
      fft.forward(wave.span, real: &r, imag: &i)
      var out = back.mutableSpan
      fft.inverse(real: real.span, imag: imag.span, into: &out)
    }
  }

  @Test func RealFFTFloat_AllocationFree() throws {
    var fft = try RealFFT<Float>(length: 2048)
    let wave = sine(frames: 2048, freqHz: 1000, sampleRate: 44100).map { Float($0) }
    var real = [Float](repeating: 0, count: fft.spectrumLength)
    var imag = real
    var back = wave

    assertAllocationFree(label: "RealFFT<Float>") { _ in
      var r = real.mutableSpan
      var i = imag.mutableSpan
      fft.forward(wave.span, real: &r, imag: &i)
      var out = back.mutableSpan
      fft.inverse(real: real.span, imag: imag.span, into: &out)
    }
  }

  @Test func Loudness_AllocationFree() {
    var fp = LoudnessParameters()
    fp.referenceLevel = -25.0
    fp.highBoost = 10.0
    fp.lowBoost = 10.0
    fp.attenuateMid = false
    var filter = LoudnessFilter(parameters: fp, sampleRate: 44100)
    // Loudness needs `processingParameters`, otherwise it is a no-op and
    // the test doesn't exercise the inner biquads.
    let params = ProcessingParameters()
    params.currentVolume = -45.0  // 20 dB below reference → full boost
    filter.processingParameters = params
    var wave = sine(frames: 1024, freqHz: 1000, sampleRate: 44100)

    assertAllocationFree(label: "Loudness") { i in
      // Move the volume every iteration so the shelf coefficients are
      // recomputed on the hot path too.
      params.currentVolume = -45.0 + Double(i % 2)
      var span = wave.mutableSpan
      filter.process(&span)
    }
  }

  // MARK: - Mixer

  @Test func Mixer_2to4_AllocationFree() {
    let config = MixerConfig(
      channelsIn: 2, channelsOut: 4,
      mapping: [
        MixerMapping(dest: 0, sources: [MixerSource(channel: 0, gain: 0.0)]),
        MixerMapping(dest: 1, sources: [MixerSource(channel: 1, gain: 0.0)]),
        MixerMapping(
          dest: 2,
          sources: [
            MixerSource(channel: 0, gain: -3.0), MixerSource(channel: 1, gain: -3.0),
          ]),
        MixerMapping(dest: 3, sources: [MixerSource(channel: 1, gain: -6.0)]),
      ])
    let mixer = AudioMixer(config: config, chunkSize: 1024)

    let inputs = makeRandomChunks(count: 32, channels: 2, frames: 1024)
    var output = AudioChunk(
      waveforms: Array(repeating: [Double](repeating: 0, count: 1024), count: 4),
      validFrames: 0)

    let inputCount = inputs.count
    assertAllocationFree(label: "Mixer 2→4") { i in
      try! mixer.process(input: inputs[i % inputCount], into: &output)
    }
  }

  // MARK: - Pipeline

  @Test func Pipeline_AllocationFree() throws {
    var config = DSPConfiguration(
      device: DeviceSettings(chunksize: 1024))
    var loudness = LoudnessParameters()
    loudness.referenceLevel = -25
    var gain = GainParameters()
    gain.gain = -3
    config.filters = [
      "lp": .biquad(BiquadParameters(type: .lowpass, freq: 5000, q: 0.7)),
      "loud": .loudness(loudness),
      "gain": .gain(gain),
    ]
    config.mixers = [
      "up": MixerConfig(
        channelsIn: 2, channelsOut: 4,
        mapping: [
          MixerMapping(dest: 0, sources: [MixerSource(channel: 0, gain: 0)]),
          MixerMapping(dest: 1, sources: [MixerSource(channel: 1, gain: 0)]),
          MixerMapping(
            dest: 2,
            sources: [MixerSource(channel: 0, gain: -3), MixerSource(channel: 1, gain: -3)]),
          MixerMapping(dest: 3, sources: [MixerSource(channel: 1, gain: -6)]),
        ])
    ]
    config.pipeline = [
      PipelineStep(type: .filter, names: ["lp", "loud"]),
      PipelineStep(type: .mixer, name: "up"),
      PipelineStep(type: .filter, channels: [2, 3], names: ["gain"]),
    ]
    let params = ProcessingParameters()
    params.targetVolume = -30
    var pipeline = try Pipeline(config: config, format: stereo, processingParams: params)
    let inputs = makeRandomChunks(count: 32, channels: 2, frames: 1024)
    var output = AudioChunk(frames: 1024, channels: 4)

    let inputCount = inputs.count
    assertAllocationFree(label: "Pipeline") { i in
      params.targetVolume = -30 + Double(i % 3)
      try! pipeline.process(input: inputs[i % inputCount], into: &output)
    }
  }

  @Test func PipelineAdoptState_AllocationFree() throws {
    // The IO thread runs `adoptState` when it swaps in a rebuilt pipeline.
    var config = DSPConfiguration(
      device: DeviceSettings(chunksize: 1024))
    var loudness = LoudnessParameters()
    loudness.referenceLevel = -25
    config.filters = [
      "lp": .biquad(BiquadParameters(type: .lowpass, freq: 5000, q: 0.7)),
      "peq": .biquad(BiquadParameters(type: .peaking, freq: 1000, gain: 3, q: 1)),
      "loud": .loudness(loudness),
    ]
    config.pipeline = [PipelineStep(type: .filter, names: ["lp", "peq", "loud"])]
    let params = ProcessingParameters()
    var registry = FilterSlotRegistry()
    let old = try Pipeline(
      config: config, format: stereo, processingParams: params, registry: &registry)
    config.filters?["peq"] = .biquad(BiquadParameters(type: .peaking, freq: 1000, gain: 4, q: 1))
    var next = try Pipeline(
      config: config, format: stereo, processingParams: params, registry: &registry)

    assertAllocationFree(label: "Pipeline.adoptState") { _ in
      next.adoptState(from: old)
    }
  }

  // MARK: - Telemetry and silence detection

  @Test func RenderEngine_AllocationFree() throws {
    let pipeline = try Pipeline(
      config: DSPConfiguration(device: DeviceSettings(chunksize: 128)),
      format: StreamFormat(sampleRate: 48000, channels: 2), processingParams: ProcessingParameters())
    let engine = RenderEngine(
      pipeline: pipeline, silence: SilenceDetector(thresholdDb: -200, timeoutSeconds: 0, samplerate: 48000))
    let input = (0..<renderTestFrames * 2).map { Float(sin(Double($0) * 0.01)) * 0.5 }
    var output = [Float](repeating: 0, count: renderTestFrames * 2)
    input.withUnsafeBytes { inBytes in
      output.withUnsafeMutableBytes { outBytes in
        let inBase = inBytes.baseAddress!
        let outBase = outBytes.baseAddress!
        // A 256-frame cycle, processed in two 128-frame pieces.
        assertAllocationFree(label: "RenderEngine.render", warmup: 2) { _ in
          let cycleIn = unsafe InputBuffers(
            frames: renderTestFrames, context: inBase, reader: readRenderTestChannel)
          let cycleOut = unsafe OutputBuffers(
            frames: renderTestFrames, context: outBase, writer: writeRenderTestChannel)
          engine.render(cycleIn, cycleOut)
        }
      }
    }
    #expect(output == input)
  }

  @Test func Telemetry_AllocationFree() {
    let levels = SignalLevels(channels: 2)
    let history = HistoryRing(channels: 2, maxWriteFrames: 1024)
    let chunks = makeRandomChunks(count: 32, channels: 2, frames: 1024)
    let chunkCount = chunks.count
    assertAllocationFree(label: "Telemetry") { i in
      levels.update(chunks[i % chunkCount])
      history.write(chunks[i % chunkCount])
      if i % 4 == 0 {
        levels.clear()
        history.writeSilence(frames: 1024)
      }
    }
  }

  @Test func SilenceDetection_AllocationFree() {
    var detector = SilenceDetector(
      thresholdDb: -60, timeoutSeconds: 1, samplerate: 48000)
    let chunks = makeRandomChunks(count: 32, channels: 2, frames: 1024)
    let chunkCount = chunks.count
    assertAllocationFree(label: "Silence detection") { i in
      _ = detector.isSilent(afterPeakDb: chunks[i % chunkCount].peakDB(), frames: 1024)
    }
  }

  // MARK: - Helpers

  /// Standard hot-path harness: warm up, count allocations across the
  /// measurement window, print the result, and (in release) assert the
  /// count is below a small absolute bound.
  private func assertAllocationFree(
    label: String, warmup: Int = 0, iterations: Int = 30, body: (Int) -> Void
  ) {
    for i in 0..<warmup { body(i) }
    let (allocations, _) = AllocationCounter.count {
      for i in 0..<iterations { body(warmup + i) }
    }
    guard let n = allocations else {
      Issue.record("malloc_logger unavailable — \(label) skipped")
      return
    }
    print("[\(label)] allocations=\(n) over \(iterations) iterations")
    #if !DEBUG
      #expect(
        n < 10, "\(label) allocated \(n) times in steady state (expected ≈ 0)")
    #endif
  }

  private func makeRandomChunks(
    count: Int, channels: Int, frames: Int, scale: Double = 1.0
  ) -> [AudioChunk] {
    var rng = SystemRandomNumberGenerator()
    return (0..<count).map { _ in
      let waveforms = (0..<channels).map { _ -> [Double] in
        (0..<frames).map { _ in Double.random(in: -scale...scale, using: &rng) }
      }
      return AudioChunk(waveforms: waveforms, validFrames: frames)
    }
  }

  private func sine(frames: Int, freqHz: Double, sampleRate: Double) -> [Sample] {
    (0..<frames).map { sin(2.0 * .pi * freqHz * Double($0) / sampleRate) }
  }
}

// Interleaved stereo cycle buffers for `RenderEngine_AllocationFree`; plain
// functions, so building the buffer views allocates nothing.
private let renderTestFrames = 256

private func readRenderTestChannel(
  context: UnsafeRawPointer, channelOffset: Int, channel: Int,
  body: (_ interleaved: Span<Float>, _ stride: Int, _ lane: Int) -> Void
) -> Bool {
  guard channel < 2 else { return false }
  let span = unsafe Span(
    _unsafeStart: context.assumingMemoryBound(to: Float.self), count: renderTestFrames * 2)
  body(span, 2, channel)
  return true
}

private func writeRenderTestChannel(
  context: UnsafeMutableRawPointer, channel: Int,
  body: (_ interleaved: inout MutableSpan<Float>, _ stride: Int, _ lane: Int) -> Void
) -> Bool {
  guard channel < 2 else { return false }
  var span = unsafe MutableSpan(
    _unsafeStart: context.assumingMemoryBound(to: Float.self), count: renderTestFrames * 2)
  body(&span, 2, channel)
  return true
}
