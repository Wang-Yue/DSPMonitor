// The render engine processes every IO cycle as it arrives, in pieces no
// longer than the chunk, and plays it in the same call.

import Testing

@testable import DSPAudio
@testable import DSPBackend
@testable import DSPConfig
@testable import DSPEngine
@testable import DSPPipeline

@Suite struct RenderChunkingTests {
  static let chunk = 64

  private func makeEngine(silenceDb: Double = -200, silenceSeconds: Double = 0) throws -> RenderEngine {
    let pipeline = try Pipeline(
      config: DSPConfiguration(device: DeviceSettings(chunksize: Self.chunk)),
      format: StreamFormat(sampleRate: 48000, channels: 1),
      processingParams: ProcessingParameters())
    return RenderEngine(
      pipeline: pipeline,
      silence: SilenceDetector(thresholdDb: silenceDb, timeoutSeconds: silenceSeconds, samplerate: 48000))
  }

  private func ramp(_ frames: Int) -> [Float] { (0..<frames).map { Float($0 + 1) / Float(frames) } }

  @Test func eachCycleIsPlayedInTheSameCall() throws {
    let engine = try makeEngine()
    let short = ramp(40)
    #expect(renderCycle(engine, short) == short)
    #expect(engine.cycleFrames == 40)
    // Longer than the chunk: processed in pieces, all of it this cycle.
    let long = ramp(150)
    #expect(renderCycle(engine, long) == long)
    #expect(engine.cycleFrames == 150)
  }

  @Test func onlyTheOutputsFramesArePlayed() throws {
    let engine = try makeEngine()
    let input = ramp(100)
    #expect(renderCycle(engine, input, outputFrames: 70) == Array(input[0..<70]))
    var longer = input
    longer += [Float](repeating: 0, count: 20)
    #expect(renderCycle(engine, input, outputFrames: 120) == longer)
  }

  @Test func silenceLeavesTheOutputSilent() throws {
    // Anything below 0 dBFS is silence, and the timeout is immediate.
    let engine = try makeEngine(silenceDb: 0, silenceSeconds: 0.001)
    let quiet = [Float](repeating: 0.01, count: 48)
    for _ in 0..<4 { _ = renderCycle(engine, quiet) }
    #expect(engine.isPaused)
    #expect(renderCycle(engine, quiet) == [Float](repeating: 0, count: 48))
  }
}
