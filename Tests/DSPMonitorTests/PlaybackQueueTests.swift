// The engine-owned output queue: priming, underrun counting and pausing.

import Testing

@testable import DSPAudio
@testable import DSPBackend

private func chunk(frames: Int, channels: Int = 2, value: PrcFmt = 0.25) -> AudioChunk {
  var chunk = AudioChunk(frames: frames, channels: channels)
  for ch in 0..<channels { for t in 0..<frames { chunk[ch, t] = value } }
  return chunk
}

@Suite struct PlaybackQueueTests {
  @Test func fillingUpIsNotAnUnderrun() {
    let queue = PlaybackQueue(channels: 2, chunkSize: 256)
    #expect(!queue.beginCycle(frames: 128))
    #expect(!queue.beginCycle(frames: 128))
    #expect(queue.takeUnderruns() == 0)
  }

  @Test func countsUnderrunsOnceAudioHasFlowed() {
    let queue = PlaybackQueue(channels: 2, chunkSize: 256)
    _ = queue.ring.write(chunk(frames: 256))
    #expect(queue.beginCycle(frames: 256))
    queue.ring.consume(256)
    #expect(!queue.beginCycle(frames: 256))
    #expect(!queue.beginCycle(frames: 256))
    #expect(queue.takeUnderruns() == 2)
    #expect(queue.takeUnderruns() == 0)
  }

  @Test func partialCyclesAreNotPlayed() {
    let queue = PlaybackQueue(channels: 2, chunkSize: 256)
    _ = queue.ring.write(chunk(frames: 100))
    #expect(!queue.beginCycle(frames: 128))
    #expect(queue.ring.availableToRead == 100)
  }

  @Test func pausingDropsQueuedAudio() {
    let queue = PlaybackQueue(channels: 2, chunkSize: 256)
    _ = queue.ring.write(chunk(frames: 512))
    queue.isPaused = true
    #expect(!queue.beginCycle(frames: 128))
    #expect(queue.ring.availableToRead == 0)
    #expect(queue.takeUnderruns() == 0)

    queue.isPaused = false
    _ = queue.ring.write(chunk(frames: 128))
    #expect(queue.beginCycle(frames: 128))
  }

  @Test func holdsSeveralChunks() {
    let queue = PlaybackQueue(channels: 2, chunkSize: 256)
    #expect(queue.ring.availableToWrite >= 256 * 8)
  }
}
