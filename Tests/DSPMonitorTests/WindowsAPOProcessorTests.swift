#if os(Windows)
import DSPPipeline
import Foundation
import Testing

@testable import DSPConfig
@testable import DSPWindowsAPOCore

@Suite struct WindowsAPOProcessorTests {
  @Test func processesInterleavedBlocksOfDifferentLengths() throws {
    let config = """
      {
        "devices": {
          "samplerate": 48000,
          "chunksize": 8,
          "capture": { "type": "WindowsAPO", "channels": 2 },
          "playback": { "type": "WindowsAPO", "channels": 2 }
        }
      }
      """
    let processor = try WindowsAPOProcessor(
      configJSON: config, sampleRate: 48000, channels: 2, maxFrames: 8)

    for samples: [Float] in [[0.25, -0.5, 0.75, -1.0], [1, 0, 0, 1, -0.25, 0.5]] {
      var output = [Float](repeating: 0, count: samples.count)
      try samples.withUnsafeBufferPointer { source in
        try output.withUnsafeMutableBufferPointer { destination in
          try processor.process(
            input: source, output: destination, frames: samples.count / 2)
        }
      }
      #expect(output == samples)
    }
  }

  @Test func rejectsBuffersShorterThanTheRequestedFrames() throws {
    let config = """
      {
        "devices": {
          "samplerate": 48000,
          "chunksize": 8,
          "capture": { "type": "WindowsAPO", "channels": 2 },
          "playback": { "type": "WindowsAPO", "channels": 2 }
        }
      }
      """
    let processor = try WindowsAPOProcessor(
      configJSON: config, sampleRate: 48000, channels: 2, maxFrames: 8)
    let source: [Float] = [1]
    var destination: [Float] = [0]
    do {
      try source.withUnsafeBufferPointer { input in
        try destination.withUnsafeMutableBufferPointer { output in
          try processor.process(input: input, output: output, frames: 1)
        }
      }
      Issue.record("Expected an undersized buffer to be rejected")
    } catch WindowsAPOProcessorError.bufferSizeMismatch {
      #expect(true)
    }
  }

  @Test func supportsInPlaceProcessing() throws {
    let config = """
      {
        "devices": {
          "samplerate": 48000,
          "chunksize": 8,
          "capture": { "type": "WindowsAPO", "channels": 2 },
          "playback": { "type": "WindowsAPO", "channels": 2 }
        }
      }
      """
    let processor = try WindowsAPOProcessor(
      configJSON: config, sampleRate: 48000, channels: 2, maxFrames: 8)
    var samples: [Float] = [0.25, -0.5, 0.75, -1.0]
    try samples.withUnsafeMutableBufferPointer { buffer in
      let input = UnsafeBufferPointer(start: buffer.baseAddress, count: buffer.count)
      try processor.process(input: input, output: buffer, frames: 2)
    }
    #expect(samples == [0.25, -0.5, 0.75, -1.0])
  }

  @Test func rejectsWindowsAPOConfiguredOnOnlyOneSide() throws {
    let config = """
      {
        "devices": {
          "samplerate": 48000,
          "chunksize": 8,
          "capture": { "type": "WindowsAPO", "channels": 2 },
          "playback": { "type": "PipeWire", "channels": 2 }
        }
      }
      """
    do {
      _ = try ConfigLoader.parse(json: config)
      Issue.record("Expected mixed Windows APO backends to be rejected")
    } catch is ConfigError {
      #expect(true)
    }
  }
}
#endif
