// Drive `RenderEngine.render` with one mono IO cycle, as a backend would.

@testable import DSPBackend
@testable import DSPEngine

/// Render one mono cycle of `samples` into a silent output of
/// `outputFrames` frames (default: as many as the input), and return what
/// the engine played.
func renderCycle(_ engine: RenderEngine, _ samples: [Float], outputFrames: Int? = nil) -> [Float] {
  let frames = samples.count
  var played = [Float](repeating: 0, count: outputFrames ?? frames)
  let outFrames = played.count
  samples.withUnsafeBytes { inBytes in
    played.withUnsafeMutableBytes { outBytes in
      let input = unsafe InputBuffers(frames: frames, context: inBytes.baseAddress!) {
        context, _, channel, body in
        guard channel == 0 else { return false }
        let span = unsafe Span(_unsafeStart: context.assumingMemoryBound(to: Float.self), count: frames)
        body(span, 1, 0)
        return true
      }
      let output = unsafe OutputBuffers(frames: outFrames, context: outBytes.baseAddress!) {
        context, channel, body in
        guard channel == 0 else { return false }
        var span = unsafe MutableSpan(
          _unsafeStart: context.assumingMemoryBound(to: Float.self), count: outFrames)
        body(&span, 1, 0)
        return true
      }
      engine.render(input, output)
    }
  }
  return played
}
