// Test-only convenience APIs.
//
// The library exposes a span-based, allocation-free process API; these
// test-only adapters keep array-based assertions convenient.

@testable import DSPAudio
@testable import DSPFilters
@testable import DSPMixer

extension Filter {
  /// Process an array in place. Convenience for tests only.
  mutating func process(waveform: inout [PrcFmt]) {
    var span = waveform.mutableSpan
    process(&span)
  }
}

extension AudioMixer {
  func process(chunk: AudioChunk) -> AudioChunk {
    let validFrames = chunk.validFrames
    var output = AudioChunk(
      waveforms: (0..<channelsOut).map { _ in [PrcFmt](repeating: 0, count: validFrames) },
      validFrames: 0)
    try! process(input: chunk, into: &output)
    return output
  }
}
