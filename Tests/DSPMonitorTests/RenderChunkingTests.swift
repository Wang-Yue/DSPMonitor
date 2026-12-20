// The render engine either gathers full chunks or processes every IO cycle
// as it arrives.

import Testing

@testable import DSPAudio
@testable import DSPBackend
@testable import DSPConfig
@testable import DSPEngine
@testable import DSPPipeline

@Suite struct RenderChunkingTests {
  static let chunk = 64

  private func makeEngine(followsCycles: Bool) throws -> (RenderEngine, PlaybackQueue) {
    let pipeline = try Pipeline(
      config: DSPConfiguration(device: DeviceSettings(chunksize: Self.chunk)),
      format: StreamFormat(sampleRate: 48000, channels: 1),
      processingParams: ProcessingParameters())
    let output = PlaybackQueue(channels: 1, chunkSize: 1024)
    let engine = RenderEngine(
      pipeline: pipeline, output: output,
      silence: SilenceDetector(thresholdDb: -200, timeoutSeconds: 0, samplerate: 48000),
      followsCycles: followsCycles)
    return (engine, output)
  }

  /// Render one cycle of `frames` frames of a ramp.
  private func render(_ engine: RenderEngine, frames: Int) {
    let samples = (0..<frames).map { Float($0) / Float(frames) }
    samples.withUnsafeBytes { bytes in
      let input = unsafe InputBuffers(frames: frames, context: bytes.baseAddress!) {
        context, _, channel, body in
        guard channel == 0 else { return false }
        let span = unsafe Span(
          _unsafeStart: context.assumingMemoryBound(to: Float.self), count: frames)
        body(span, 1, 0)
        return true
      }
      engine.render(input)
    }
  }

  @Test func fixedChunksWaitForAFullChunk() throws {
    let (engine, output) = try makeEngine(followsCycles: false)
    render(engine, frames: 40)
    #expect(output.ring.availableToRead == 0)
    render(engine, frames: 40)
    #expect(output.ring.availableToRead == Self.chunk)
  }

  @Test func followedCyclesAreQueuedAtOnce() throws {
    let (engine, output) = try makeEngine(followsCycles: true)
    render(engine, frames: 40)
    #expect(output.ring.availableToRead == 40)
    #expect(engine.cycleFrames == 40)
    // Longer than the chunk: processed in pieces, all of it this cycle.
    render(engine, frames: 150)
    #expect(output.ring.availableToRead == 190)
    #expect(engine.cycleFrames == 150)
  }
}
