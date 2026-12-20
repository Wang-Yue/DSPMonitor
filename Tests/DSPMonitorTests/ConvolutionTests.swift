// Convolution filter: the output against a direct convolution, coefficient
// files, configuration, and state carried across pipeline rebuilds.

import Foundation
import Testing

@testable import DSPAudio
@testable import DSPConfig
@testable import DSPFFT
@testable import DSPFilters
@testable import DSPPipeline

private let stereo = StreamFormat(sampleRate: 48000, channels: 2)

private func noise(_ count: Int, seed: UInt64) -> [Double] {
  var state = seed
  return (0..<count).map { _ in
    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return Double(Int64(bitPattern: state >> 11) % 2_000_001) / 1_000_000 - 1
  }
}

private func directConvolution(_ x: [Double], _ h: [Double]) -> [Double] {
  (0..<x.count).map { n in
    var sum = 0.0
    for k in 0..<min(h.count, n + 1) { sum += h[k] * x[n - k] }
    return sum
  }
}

/// Run `signal` through `filter` in blocks of `chunk` samples.
private func run(_ filter: inout AnyFilter, _ signal: [Double], chunk: Int) -> [Double] {
  var out: [Double] = []
  for start in stride(from: 0, to: signal.count, by: chunk) {
    var block = Array(signal[start..<min(signal.count, start + chunk)])
    var span = block.mutableSpan
    filter.process(&span)
    out += block
  }
  return out
}

private func conv(_ taps: [Double], chunk: Int) throws -> AnyFilter {
  try FilterFactory.create(
    config: .conv(ConvParameters(type: .values, values: taps)), sampleRate: 48000,
    chunkSize: chunk)
}

private func maxError(_ a: [Double], _ b: [Double]) -> Double {
  zip(a, b).map { abs($0 - $1) }.max() ?? 0
}

private func temporaryFile(_ bytes: [UInt8], suffix: String) throws -> String {
  let url = FileManager.default.temporaryDirectory
    .appendingPathComponent("conv-\(UUID().uuidString).\(suffix)")
  try Data(bytes).write(to: url)
  return url.path
}

private func littleEndian<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
  withUnsafeBytes(of: value.littleEndian) { Array($0) }
}

/// A WAV file with `channels` interleaved channels of `frames`.
private func wav(format: UInt16, bits: Int, channels: Int, samples: [[UInt8]]) -> [UInt8] {
  let container = bits / 8
  let data = samples.flatMap { $0 }
  var fmt: [UInt8] = []
  fmt += littleEndian(format)
  fmt += littleEndian(UInt16(channels))
  fmt += littleEndian(UInt32(48000))
  fmt += littleEndian(UInt32(48000 * channels * container))
  fmt += littleEndian(UInt16(channels * container))
  fmt += littleEndian(UInt16(bits))
  var body: [UInt8] = Array("WAVE".utf8)
  // An unknown chunk first, odd-sized, to exercise skipping and padding.
  body += Array("LIST".utf8) + littleEndian(UInt32(3)) + [1, 2, 3, 0]
  body += Array("fmt ".utf8) + littleEndian(UInt32(fmt.count)) + fmt
  body += Array("data".utf8) + littleEndian(UInt32(data.count)) + data
  return Array("RIFF".utf8) + littleEndian(UInt32(body.count)) + body
}

@Suite struct ConvolutionTests {
  @Test(arguments: [
    (taps: 1, chunk: 64),
    (taps: 63, chunk: 64),
    (taps: 64, chunk: 64),
    (taps: 65, chunk: 64),
    (taps: 230, chunk: 64),
    (taps: 1000, chunk: 441),
    (taps: 2048, chunk: 512),
  ])
  func matchesADirectConvolution(taps: Int, chunk: Int) throws {
    let h = noise(taps, seed: 7)
    let x = noise(chunk * 9 + chunk / 2, seed: 11)
    var filter = try conv(h, chunk: chunk)
    let error = maxError(run(&filter, x, chunk: chunk), directConvolution(x, h))
    #expect(error < 1e-9, "taps \(taps), chunk \(chunk): error \(error)")
  }

  @Test func shortBlocksAreSplitByTheSegmentLength() throws {
    // A call longer than the segment is processed as several blocks.
    let h = noise(150, seed: 3)
    let x = noise(64 * 6, seed: 5)
    var filter = try conv(h, chunk: 64)
    #expect(maxError(run(&filter, x, chunk: 128), directConvolution(x, h)) < 1e-9)
  }

  @Test(arguments: [
    (taps: 1, chunk: 64),
    (taps: 150, chunk: 64),
    (taps: 1000, chunk: 256),
  ])
  func callsOfAnyLengthMatchADirectConvolution(taps: Int, chunk: Int) throws {
    // Calls shorter than the segment, ones that straddle block boundaries
    // and whole blocks, mixed: the output is the same as with whole blocks.
    let h = noise(taps, seed: 3)
    let x = noise(chunk * 12, seed: 5)
    var filter = try conv(h, chunk: chunk)
    let lengths = [chunk / 4, chunk, 1, chunk - 1, chunk + 7, chunk / 2, 2 * chunk, 3]
    var out: [Double] = []
    var start = 0
    var call = 0
    while start < x.count {
      let end = min(x.count, start + lengths[call % lengths.count])
      var block = Array(x[start..<end])
      var span = block.mutableSpan
      filter.process(&span)
      out += block
      start = end
      call += 1
    }
    let error = maxError(out, directConvolution(x, h))
    #expect(error < 1e-9, "taps \(taps), chunk \(chunk): error \(error)")
  }

  @Test func stateCarriesOverMidBlock() throws {
    // A rebuild while a block is partly filled continues it.
    let h = noise(300, seed: 8)
    let x = noise(64 * 10, seed: 9)
    let expected = directConvolution(x, h)
    var first = try conv(h, chunk: 64)
    var head = Array(x[0..<(64 * 4 + 20)])
    var span = head.mutableSpan
    first.process(&span)
    var second = try conv(h, chunk: 64)
    second.takeState(from: first, section: 0, sourceSection: 0)
    var rest = Array(x[(64 * 4 + 20)...])
    var restSpan = rest.mutableSpan
    second.process(&restSpan)
    #expect(maxError(head + rest, expected) < 1e-9)
  }

  @Test func dummyPassesTheSignalThrough() throws {
    let x = noise(1000, seed: 1)
    var filter = try FilterFactory.create(
      config: .conv(ConvParameters(type: .dummy, length: 300)), sampleRate: 48000,
      chunkSize: 100)
    #expect(maxError(run(&filter, x, chunk: 100), x) < 1e-12)
  }

  @Test func copiesRunConcurrently() async throws {
    // Copies start out sharing one FFT and its scratch buffers; each must
    // take its own before processing.
    let x = noise(20000, seed: 1)
    let h = noise(500, seed: 2)
    let expected = directConvolution(x, h)
    let filter = try conv(h, chunk: 64)
    let errors = await withTaskGroup(of: Double.self) { group in
      for _ in 0..<4 {
        group.addTask {
          var copy = filter
          return maxError(run(&copy, x, chunk: 64), expected)
        }
      }
      return await group.reduce(into: [Double]()) { $0.append($1) }
    }
    #expect(errors.allSatisfy { $0 < 1e-9 }, "\(errors)")
  }

  @Test func kernelUsesAGoodFFTLength() throws {
    let kernel = try ConvolutionKernel(taps: noise(1000, seed: 2), segmentLength: 441)
    #expect(kernel.segments == 3)
    #expect(kernel.fftLength >= 882)
    #expect(RealFFT<Double>.isSupported(length: kernel.fftLength))
  }

  @Test func cacheSharesKernels() throws {
    let cache = ConvolutionKernelCache()
    let p = ConvParameters(type: .values, values: [1, 0.5, 0.25])
    let a = try cache.kernel(p, segmentLength: 64)
    let b = try cache.kernel(p, segmentLength: 64)
    let c = try cache.kernel(p, segmentLength: 128)
    #expect(
      a.spectra.storage.withUnsafeBufferPointer { $0.baseAddress }
        == b.spectra.storage.withUnsafeBufferPointer { $0.baseAddress })
    #expect(c.segmentLength == 128)
  }

  @Test func rejectsInvalidParameters() {
    let invalid: [ConvParameters] = [
      ConvParameters(type: .values, values: []),
      ConvParameters(type: .values),
      ConvParameters(type: .values, values: [1, .nan]),
      ConvParameters(type: .wav),
      ConvParameters(type: .wav, filename: "x.wav", channel: -1),
      ConvParameters(type: .raw, filename: "x.raw", format: "S8"),
      ConvParameters(type: .raw, filename: "x.raw", skipBytesLines: -1),
      ConvParameters(type: .dummy),
      ConvParameters(type: .dummy, length: 0),
    ]
    for p in invalid {
      #expect(throws: ConfigError.self, "\(p)") { try p.validate() }
    }
    #expect(throws: ConfigError.self) {
      try ImpulseResponse.coefficients(
        ConvParameters(type: .wav, filename: "/nonexistent/ir.wav"))
    }
  }

  @Test func decodesFromJSON() throws {
    let json = #"""
      {"type": "Conv", "parameters": {"type": "Raw", "filename": "ir.txt",
       "format": "TEXT", "skip_bytes_lines": 2, "read_bytes_lines": 10}}
      """#
    let config = try JSONDecoder().decode(FilterConfig.self, from: Data(json.utf8))
    #expect(
      config
        == .conv(
          ConvParameters(
            type: .raw, filename: "ir.txt", format: "TEXT", skipBytesLines: 2,
            readBytesLines: 10)))
    let again = try JSONDecoder().decode(
      FilterConfig.self, from: JSONEncoder().encode(config))
    #expect(again == config)
  }

  // MARK: - Coefficient files

  @Test func readsTextFiles() throws {
    let path = try temporaryFile(Array("header\nskip\n0.5\n-0.25\n1e-3\n7\n".utf8), suffix: "txt")
    defer { try? FileManager.default.removeItem(atPath: path) }
    let all = try ImpulseResponse.coefficients(
      ConvParameters(type: .raw, filename: path, format: "TEXT", skipBytesLines: 2))
    #expect(all == [0.5, -0.25, 0.001, 7])
    let some = try ImpulseResponse.coefficients(
      ConvParameters(type: .raw, filename: path, skipBytesLines: 2, readBytesLines: 2))
    #expect(some == [0.5, -0.25])
    // The header isn't a number.
    #expect(throws: ConfigError.self) {
      try ImpulseResponse.coefficients(ConvParameters(type: .raw, filename: path))
    }
  }

  @Test func readsBinaryFiles() throws {
    let values = [0.5, -0.25, 1.0 / 3]
    let f64 = values.flatMap { littleEndian($0.bitPattern) }
    let path = try temporaryFile([0xAA, 0xBB] + f64, suffix: "raw")
    defer { try? FileManager.default.removeItem(atPath: path) }
    let read = try ImpulseResponse.coefficients(
      ConvParameters(type: .raw, filename: path, format: "F64_LE", skipBytesLines: 2))
    #expect(read == values)
    let firstTwo = try ImpulseResponse.coefficients(
      ConvParameters(
        type: .raw, filename: path, format: "F64_LE", skipBytesLines: 2, readBytesLines: 16))
    #expect(firstTwo == Array(values.prefix(2)))
  }

  @Test func decodesIntegerFormats() {
    #expect(ImpulseResponse.decode([0x00, 0x40], at: 0, format: .s16) == 0.5)
    #expect(ImpulseResponse.decode([0x00, 0x80], at: 0, format: .s16) == -1)
    #expect(ImpulseResponse.decode([0x00, 0x00, 0xC0], at: 0, format: .s24Packed) == -0.5)
    #expect(
      ImpulseResponse.decode([0x00, 0x00, 0x40, 0x00], at: 0, format: .s24RightJustified) == 0.5)
    #expect(
      ImpulseResponse.decode([0x00, 0x00, 0x00, 0x40], at: 0, format: .s24LeftJustified) == 0.5)
    #expect(ImpulseResponse.decode([0x00, 0x00, 0x00, 0xC0], at: 0, format: .s32) == -0.5)
    #expect(
      ImpulseResponse.decode(littleEndian(Float(0.75).bitPattern), at: 0, format: .f32) == 0.75)
  }

  @Test func readsAChannelOfAWavFile() throws {
    // Stereo 16-bit: left 0.5, -0.5; right 0.25, 0.
    let pcm = wav(
      format: 1, bits: 16, channels: 2,
      samples: [
        littleEndian(Int16(16384)), littleEndian(Int16(8192)),
        littleEndian(Int16(-16384)), littleEndian(Int16(0)),
      ])
    let path = try temporaryFile(pcm, suffix: "wav")
    defer { try? FileManager.default.removeItem(atPath: path) }
    #expect(
      try ImpulseResponse.coefficients(ConvParameters(type: .wav, filename: path)) == [0.5, -0.5])
    #expect(
      try ImpulseResponse.coefficients(ConvParameters(type: .wav, filename: path, channel: 1))
        == [0.25, 0])
    #expect(throws: ConfigError.self) {
      try ImpulseResponse.coefficients(ConvParameters(type: .wav, filename: path, channel: 2))
    }
  }

  @Test func readsAFloatWavFile() throws {
    let float = wav(
      format: 3, bits: 32, channels: 1,
      samples: [0.125, -1, 0.5].map { littleEndian(Float($0).bitPattern) })
    let path = try temporaryFile(float, suffix: "wav")
    defer { try? FileManager.default.removeItem(atPath: path) }
    #expect(
      try ImpulseResponse.coefficients(ConvParameters(type: .wav, filename: path))
        == [0.125, -1, 0.5])
  }

  @Test func rejectsFilesThatAreNotWav() throws {
    let path = try temporaryFile(Array("not a wav file at all".utf8), suffix: "wav")
    defer { try? FileManager.default.removeItem(atPath: path) }
    #expect(throws: ConfigError.self) {
      try ImpulseResponse.coefficients(ConvParameters(type: .wav, filename: path))
    }
  }

  // MARK: - Pipeline

  private func pipelineConfig(_ taps: [Double], chunk: Int) -> DSPConfiguration {
    var config = DSPConfiguration(
      device: DeviceSettings(chunksize: chunk))
    config.filters = ["fir": .conv(ConvParameters(type: .values, values: taps))]
    config.pipeline = [PipelineStep(type: .filter, names: ["fir"])]
    return config
  }

  private func process(_ pipeline: inout Pipeline, _ x: [Double], chunk: Int) throws -> [Double] {
    var input = AudioChunk(frames: chunk, channels: 2)
    var output = AudioChunk(frames: chunk, channels: 2)
    var out: [Double] = []
    for start in stride(from: 0, to: x.count, by: chunk) {
      for t in 0..<chunk {
        input[0, t] = x[start + t]
        input[1, t] = -x[start + t]
      }
      try pipeline.process(input: input, into: &output)
      for t in 0..<chunk {
        // Each channel has its own FFT plan, so rounding can differ.
        #expect(abs(output[1, t] + output[0, t]) < 1e-12)
        out.append(output[0, t])
      }
    }
    return out
  }

  @Test func runsInAPipelineAndKeepsStateAcrossRebuilds() throws {
    let chunk = 128
    let h = noise(500, seed: 9)
    let x = noise(chunk * 10, seed: 4)
    var registry = FilterSlotRegistry()
    let params = ProcessingParameters()
    var first = try Pipeline(
      config: pipelineConfig(h, chunk: chunk), format: stereo,
      processingParams: params, registry: &registry)
    let head = try process(&first, Array(x.prefix(chunk * 5)), chunk: chunk)

    // Same response: the rebuilt filter continues seamlessly.
    var second = try Pipeline(
      config: pipelineConfig(h, chunk: chunk), format: stereo,
      processingParams: params, registry: &registry)
    second.adoptState(from: first)
    let tail = try process(&second, Array(x.dropFirst(chunk * 5)), chunk: chunk)
    #expect(maxError(head + tail, directConvolution(x, h)) < 1e-9)
  }
}
