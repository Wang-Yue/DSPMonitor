import Foundation
import Testing

@testable import DSPAudio

@Suite struct AudioStateTests {

  @Test func ProcessingParametersGettersSetters() {
    let params = ProcessingParameters()

    params.targetVolume = -10.0
    #expect(params.targetVolume == -10.0)

    params.currentVolume = -12.0
    #expect(params.currentVolume == -12.0)

    params.isMuted = true
    #expect(params.isMuted)
  }

  @Test func ChunkPeakDB() {
    var chunk = AudioChunk(frames: 1024, channels: 2)
    #expect(chunk.peakDB() < -900)  // silence

    chunk[1, 10] = -1.0  // 0 dB on channel 1
    #expect(abs(chunk.peakDB() - 0.0) <= 1e-3)

    // Only valid frames count.
    chunk.validFrames = 10
    #expect(chunk.peakDB() < -900)
  }

  // MARK: AudioChunk

  @Test func ChunkWaveformsRoundTrip() {
    let chunk = AudioChunk(waveforms: [[1, 2, 3], [4, 5]], validFrames: 2)
    #expect(chunk.frames == 3)
    #expect(chunk.channels == 2)
    #expect(chunk.validFrames == 2)
    #expect(chunk.waveforms == [[1, 2, 3], [4, 5, 0]])
  }

  @Test func ChunkChannelSpansCoverValidFrames() {
    var chunk = AudioChunk(frames: 8, channels: 2)
    chunk.validFrames = 4
    chunk.withMutableChannel(1) { samples in
      #expect(samples.count == 4)
      for i in 0..<samples.count { samples[i] = PrcFmt(i + 1) }
    }
    #expect(chunk.waveforms[0] == [0, 0, 0, 0, 0, 0, 0, 0])
    #expect(chunk.waveforms[1] == [1, 2, 3, 4, 0, 0, 0, 0])
    let sum = chunk.withChannel(1) { span in
      (0..<span.count).reduce(0.0) { $0 + span[$1] }
    }
    #expect(sum == 10)
  }

  @Test func ChunkCopyChannel() {
    let source = AudioChunk(waveforms: [[1, 2, 3, 4], [5, 6, 7, 8]], validFrames: 3)
    var destination = AudioChunk(frames: 4, channels: 1)
    destination.copyChannel(from: source, 1, to: 0)
    #expect(destination.validFrames == 3)
    #expect(destination.waveforms[0] == [5, 6, 7, 0])
  }

  @Test func ChunkValidFramesIsClamped() {
    var chunk = AudioChunk(frames: 4, channels: 1)
    chunk.validFrames = 10
    #expect(chunk.validFrames == 4)
    chunk.validFrames = -1
    #expect(chunk.validFrames == 0)
  }

  // MARK: SampleRing

  @Test func RingRoundsCapacityUpToPowerOfTwo() {
    let ring = SampleRing(channels: 2, minimumFrames: 1000)
    #expect(ring.capacity == 1024)
    #expect(ring.availableToRead == 0)
    #expect(ring.availableToWrite == 1024)
  }

  @Test func RingPreservesChannelsAndOrder() {
    let ring = SampleRing(channels: 2, minimumFrames: 8)
    let chunk = AudioChunk(waveforms: [[1, 2, 3], [-1, -2, -3]])
    #expect(ring.write(chunk) == 0)
    #expect(ring.availableToRead == 3)
    #expect(ring.peek(frameOffset: 0, channel: 0) == 1)
    #expect(ring.peek(frameOffset: 2, channel: 1) == -3)
    ring.consume(2)
    #expect(ring.availableToRead == 1)
    #expect(ring.peek(frameOffset: 0, channel: 0) == 3)
  }

  @Test func RingReadInterleavesAcrossWrap() {
    let ring = SampleRing(channels: 2, minimumFrames: 4)
    ring.write(AudioChunk(waveforms: [[0, 0, 0], [0, 0, 0]]))
    ring.consume(3)  // the next write wraps around the end of the ring
    ring.write(AudioChunk(waveforms: [[1, 2, 3], [-1, -2, -3]]))
    var out = [Float](repeating: 9, count: 6)
    var span = out.mutableSpan
    for lane in 0..<2 {
      ring.read(channel: lane, frames: 3, into: &span, stride: 2, lane: lane)
    }
    #expect(out == [1, -1, 2, -2, 3, -3])
    #expect(ring.availableToRead == 3)  // read does not consume
  }

  @Test func RingWrapsAround() {
    let ring = SampleRing(channels: 1, minimumFrames: 4)
    for round in 0..<10 {
      let base = PrcFmt(round * 3)
      ring.write(AudioChunk(waveforms: [[base, base + 1, base + 2]]))
      #expect(ring.availableToRead == 3)
      for i in 0..<3 {
        #expect(ring.peek(frameOffset: i, channel: 0) == Float(base) + Float(i))
      }
      ring.consume(3)
    }
  }

  @Test func RingDropsWhatDoesNotFit() {
    let ring = SampleRing(channels: 1, minimumFrames: 4)
    #expect(ring.write(AudioChunk(waveforms: [[1, 2, 3]])) == 0)
    #expect(ring.write(AudioChunk(waveforms: [[4, 5, 6]])) == 2)
    #expect(ring.availableToRead == 4)
    #expect(ring.peek(frameOffset: 3, channel: 0) == 4)
    ring.drain()
    #expect(ring.availableToRead == 0)
  }

  @Test func RingZeroFillsMissingChannels() {
    let ring = SampleRing(channels: 3, minimumFrames: 4)
    ring.write(AudioChunk(waveforms: [[1, 1]]))
    #expect(ring.peek(frameOffset: 1, channel: 0) == 1)
    #expect(ring.peek(frameOffset: 1, channel: 2) == 0)
  }

  @Test func RingStageAndCommit() {
    let ring = SampleRing(channels: 1, minimumFrames: 4)
    ring.stage(7, frameOffset: 0, channel: 0)
    ring.stage(8, frameOffset: 1, channel: 0)
    #expect(ring.availableToRead == 0)
    ring.commit(2)
    #expect(ring.availableToRead == 2)
    #expect(ring.peek(frameOffset: 1, channel: 0) == 8)
  }

  @Test func RingConcurrentProducerConsumer() async {
    let ring = SampleRing(channels: 1, minimumFrames: 256)
    let total = 100_000
    let producer = Task.detached {
      var next = 0
      while next < total {
        let count = min(ring.availableToWrite, total - next)
        for i in 0..<count { ring.stage(Float(next + i), frameOffset: i, channel: 0) }
        ring.commit(count)
        next += count
        if count == 0 { await Task.yield() }
      }
    }
    let consumer = Task.detached { () -> Bool in
      var expected = 0
      while expected < total {
        let count = ring.availableToRead
        for i in 0..<count where ring.peek(frameOffset: i, channel: 0) != Float(expected + i) {
          return false
        }
        ring.consume(count)
        expected += count
        if count == 0 { await Task.yield() }
      }
      return true
    }
    await producer.value
    #expect(await consumer.value)
  }

  @Test func DSPOpsScalarMultiply() {
    var buffer: [PrcFmt] = [1.0, 2.0, 3.0]
    var span = buffer.mutableSpan
    DSPOps.scalarMultiply(&span, by: 2.0)
    #expect(buffer == [2.0, 4.0, 6.0])
  }

  @Test func DSPOpsAdd() {
    let a: [PrcFmt] = [1.0, 2.0, 3.0]
    var b: [PrcFmt] = [4.0, 5.0, 6.0]
    var span = b.mutableSpan
    DSPOps.add(a.span, to: &span)
    #expect(b == [5.0, 7.0, 9.0])
  }

  @Test func DSPOpsMultiplyAdd() {
    let a: [PrcFmt] = [1.0, 2.0, 3.0]
    var acc: [PrcFmt] = [4.0, 5.0, 6.0]
    var span = acc.mutableSpan
    DSPOps.multiplyAdd(a.span, 2.0, to: &span)  // acc += a * 2
    #expect(acc == [6.0, 9.0, 12.0])
  }

  @Test func DSPOpsPeakAbsolute() {
    #expect(DSPOps.peakAbsolute([PrcFmt]().span) == 0)
    #expect(DSPOps.peakAbsolute(([1.0, -2.0, 3.0] as [PrcFmt]).span) == 3.0)
    // Negative peak, odd length (exercises the non-vector tail).
    let wave: [PrcFmt] = (0..<37).map { $0 == 21 ? -4.5 : PrcFmt($0 % 5) * 0.1 }
    #expect(DSPOps.peakAbsolute(wave.span) == 4.5)
    #expect(DSPOps.peakAbsolute(([1e-310, -0.0] as [PrcFmt]).span) == 1e-310)
  }
}
