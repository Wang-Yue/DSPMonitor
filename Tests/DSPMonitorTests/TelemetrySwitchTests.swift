// Telemetry is measured on the IO thread only when switched on.

import Testing

@testable import DSPAudio
@testable import DSPBackend
@testable import DSPConfig
@testable import DSPEngine
@testable import DSPPipeline

@Suite struct TelemetrySwitchTests {
  static let frames = 64

  private func makeEngine() throws -> RenderEngine {
    let pipeline = try Pipeline(
      config: DSPConfiguration(device: DeviceSettings(chunksize: Self.frames)),
      format: StreamFormat(sampleRate: 48000, channels: 1),
      processingParams: ProcessingParameters())
    return RenderEngine(
      pipeline: pipeline, output: PlaybackQueue(channels: 1, chunkSize: Self.frames),
      silence: SilenceDetector(
        thresholdDb: -200, timeoutSeconds: 0, samplerate: 48000, chunksize: Self.frames))
  }

  /// Render one chunk of a constant `value`.
  private func render(_ engine: RenderEngine, _ value: Float) {
    let samples = [Float](repeating: value, count: Self.frames)
    samples.withUnsafeBytes { bytes in
      let input = unsafe InputBuffers(frames: Self.frames, context: bytes.baseAddress!) {
        context, _, channel, body in
        guard channel == 0 else { return false }
        let span = unsafe Span(
          _unsafeStart: context.assumingMemoryBound(to: Float.self), count: Self.frames)
        body(span, 1, 0)
        return true
      }
      engine.render(input)
    }
  }

  @Test func offByDefault() throws {
    let engine = try makeEngine()
    render(engine, 0.5)
    #expect(engine.telemetry.captureHistory.framesWritten == 0)
    #expect(engine.telemetry.captureLevels.decibels().peak == [SignalLevels.silentDB])
  }

  @Test func publishesWhileOnAndClearsWhenSwitchedOff() throws {
    let engine = try makeEngine()
    engine.telemetry.enabled.store(true, ordering: .relaxed)
    render(engine, 0.5)
    #expect(engine.telemetry.captureHistory.framesWritten == Self.frames)
    #expect(engine.telemetry.playbackHistory.framesWritten == Self.frames)
    let peak = try #require(engine.telemetry.playbackLevels.decibels().peak.first)
    #expect(abs(peak - (-6.0206)) < 0.01)

    engine.telemetry.enabled.store(false, ordering: .relaxed)
    render(engine, 0.5)
    #expect(engine.telemetry.captureHistory.framesWritten == Self.frames)
    #expect(engine.telemetry.playbackLevels.decibels().peak == [SignalLevels.silentDB])
    #expect(engine.telemetry.captureLevels.decibels().peak == [SignalLevels.silentDB])
  }
}
