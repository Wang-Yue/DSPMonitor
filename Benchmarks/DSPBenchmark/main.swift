import DSPAudio
import DSPConfig
import DSPFilters
import DSPPipeline
// Swift filters and pipelines timed against the reference Rust harness.
// Run with `make bench`, which builds the harness and this in release mode.

import Foundation

guard let rust = RustBenchmark() else { exit(1) }
let benchmarks = Benchmarks()
try benchmarks.filterBenchmarks(rust: rust)
try benchmarks.pipelineBenchmarks(rust: rust)

struct Benchmarks {
  private static let sampleRate = 48_000
  private static let chunkSizes = [128, 512, 1024, 2048, 4096]
  private static let tapSizes = [1_024, 4_096, 16_384, 65_536, 262_144]
  private static let biquadParameters = BiquadParameters(
    type: .free,
    a1: -0.1462978543780541,
    a2: 0.005350765548905586,
    b0: 0.21476322779271284,
    b1: 0.4295264555854257,
    b2: 0.21476322779271284
  )

  private static let preFrequencies = [
    120.0, 220.0, 350.0, 500.0, 700.0, 900.0, 1_200.0, 1_600.0,
    1_800.0, 2_200.0, 2_800.0, 3_200.0, 3_800.0, 4_500.0, 6_200.0, 8_000.0,
  ]
  private static let preQs = [
    0.70, 0.75, 0.80, 0.90, 1.00, 1.10, 0.95, 1.05,
    1.10, 0.90, 0.95, 1.00, 0.85, 0.80, 0.75, 0.70,
  ]
  private static let postFrequencies = [
    140.0, 260.0, 400.0, 560.0, 760.0, 980.0, 1_300.0, 1_700.0,
    2_100.0, 2_500.0, 3_000.0, 3_600.0, 4_200.0, 5_200.0, 6_800.0, 9_200.0,
  ]
  private static let postQs = [
    0.72, 0.78, 0.83, 0.92, 1.02, 1.08, 0.98, 1.06,
    1.00, 0.94, 0.92, 0.88, 0.84, 0.80, 0.76, 0.72,
  ]

  func filterBenchmarks(rust: RustBenchmark) throws {
    print("\nFilter benchmark (ns/frame; Swift vs reference Rust)")
    print("Filter       Taps   Chunk       Swift          Rust   Rust/Swift")

    for chunkSize in Self.chunkSizes {
      try measureFilter(
        label: "Biquad",
        taps: nil,
        chunkSize: chunkSize,
        rust: rust,
        rustArguments: [
          "biquad", "\(Self.sampleRate)", "\(chunkSize)",
          "\(iterations(chunkSize, targetFrames: 131_072))",
        ]
      ) {
        try FilterFactory.create(
          config: .biquad(Self.biquadParameters),
          sampleRate: Self.sampleRate,
          chunkSize: chunkSize
        )
      }

      for taps in Self.tapSizes {
        try measureFilter(
          label: "Conv",
          taps: taps,
          chunkSize: chunkSize,
          rust: rust,
          rustArguments: [
            "conv", "\(taps)", "\(chunkSize)", "\(iterations(chunkSize, targetFrames: 131_072))",
          ]
        ) {
          try FilterFactory.create(
            config: .conv(
              ConvParameters(type: .values, values: [Double](repeating: 0, count: taps))),
            sampleRate: Self.sampleRate,
            chunkSize: chunkSize
          )
        }
      }
    }
  }

  func pipelineBenchmarks(rust: RustBenchmark) throws {
    print("\nPipeline benchmark (ms/chunk; Swift vs reference Rust, single-threaded)")
    print("Pipeline     Taps   Chunk       Swift          Rust   Rust/Swift")

    for chunkSize in Self.chunkSizes {
      try measurePipeline(
        taps: nil,
        chunkSize: chunkSize,
        rust: rust,
        rustArguments: [
          "pipeline_biquad", "single", "\(chunkSize)",
          "\(iterations(chunkSize, targetFrames: 262_144))",
        ]
      )

      for taps in Self.tapSizes {
        try measurePipeline(
          taps: taps,
          chunkSize: chunkSize,
          rust: rust,
          rustArguments: [
            "pipeline_biquad_conv", "single", "\(chunkSize)",
            "\(iterations(chunkSize, targetFrames: 32_768))", "\(taps)",
          ]
        )
      }
    }
  }

  private func measureFilter(
    label: String,
    taps: Int?,
    chunkSize: Int,
    rust: RustBenchmark,
    rustArguments: [String],
    makeFilter: () throws -> AnyFilter
  ) throws {
    var filter = try makeFilter()
    var samples = [Double](repeating: 0, count: chunkSize)
    for _ in 0..<100 {
      var span = samples.mutableSpan
      filter.process(&span)
    }

    let iters = iterations(chunkSize, targetFrames: 131_072)
    let start = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<iters {
      var span = samples.mutableSpan
      filter.process(&span)
    }
    let elapsed = DispatchTime.now().uptimeNanoseconds - start
    let swiftNsPerFrame = Double(elapsed) / Double(chunkSize * iters)
    let rustNsPerFrame = try rust.run(rustArguments)
    try check(swiftNsPerFrame, "Swift \(label)")
    let tapLabel = taps.map(String.init) ?? "-"
    print(
      "\(label.padding(toLength: 12, withPad: " ", startingAt: 0)) \(tapLabel.padding(toLength: 6, withPad: " ", startingAt: 0)) \(chunkSize) \(format(swiftNsPerFrame, decimals: 2)) \(format(rustNsPerFrame, decimals: 2)) \(format(rustNsPerFrame / swiftNsPerFrame, decimals: 2))x"
    )
  }

  private func measurePipeline(
    taps: Int?,
    chunkSize: Int,
    rust: RustBenchmark,
    rustArguments: [String]
  ) throws {
    let config = pipelineConfig(chunkSize: chunkSize, taps: taps)
    var pipeline = try Pipeline(
      config: config, format: StreamFormat(sampleRate: Self.sampleRate, channels: 4),
      processingParams: ProcessingParameters())
    let input = makeInputChunk(frames: chunkSize, channels: 4)
    var output = AudioChunk(frames: chunkSize, channels: 2)
    let warmup = taps == nil ? 50 : 20
    for _ in 0..<warmup {
      try pipeline.process(input: input, into: &output)
    }

    let targetFrames = taps == nil ? 262_144 : 32_768
    let iters = iterations(chunkSize, targetFrames: targetFrames)
    let start = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<iters {
      try pipeline.process(input: input, into: &output)
    }
    let elapsed = DispatchTime.now().uptimeNanoseconds - start
    let swiftMsPerChunk = Double(elapsed) / Double(iters) / 1_000_000
    let rustMsPerChunk = try rust.run(rustArguments)
    try check(swiftMsPerChunk, "Swift pipeline")
    let label = taps == nil ? "Biquad" : "Biquad+Conv"
    let tapLabel = taps.map(String.init) ?? "-"
    print(
      "\(label.padding(toLength: 12, withPad: " ", startingAt: 0)) \(tapLabel.padding(toLength: 6, withPad: " ", startingAt: 0)) \(chunkSize) \(format(swiftMsPerChunk, decimals: 3)) \(format(rustMsPerChunk, decimals: 3)) \(format(rustMsPerChunk / swiftMsPerChunk, decimals: 2))x"
    )
  }

  private func pipelineConfig(chunkSize: Int, taps: Int?) -> DSPConfiguration {
    var filters: [String: FilterConfig] = [:]
    var preNames: [String] = []
    var postNames: [String] = []

    for index in Self.preFrequencies.indices {
      let name = "pre_bq_\(index + 1)"
      filters[name] = .biquad(
        BiquadParameters(
          type: .peaking, freq: Self.preFrequencies[index], gain: 1.5, q: Self.preQs[index]))
      preNames.append(name)
    }
    for index in Self.postFrequencies.indices {
      let name = "post_bq_\(index + 1)"
      filters[name] = .biquad(
        BiquadParameters(
          type: .peaking, freq: Self.postFrequencies[index], gain: 1.5, q: Self.postQs[index]))
      postNames.append(name)
    }

    if let taps {
      let values = convolutionCoefficients(taps)
      for index in 1...2 {
        let preName = "pre_conv_\(index)"
        let postName = "post_conv_\(index)"
        filters[preName] = .conv(ConvParameters(type: .values, values: values))
        filters[postName] = .conv(ConvParameters(type: .values, values: values))
        preNames.append(preName)
        postNames.append(postName)
      }
    }

    let mixer = MixerConfig(
      channelsIn: 4,
      channelsOut: 2,
      mapping: [
        MixerMapping(
          dest: 0,
          sources: [
            MixerSource(channel: 0, gain: 0, scale: .dB),
            MixerSource(channel: 2, gain: -6, scale: .dB),
          ]),
        MixerMapping(
          dest: 1,
          sources: [
            MixerSource(channel: 1, gain: 0, scale: .dB),
            MixerSource(channel: 3, gain: -6, scale: .dB),
          ]),
      ])
    var config = DSPConfiguration(
      device: DeviceSettings(chunksize: chunkSize))
    config.filters = filters
    config.mixers = ["mix_4_to_2": mixer]
    config.pipeline = [
      PipelineStep(type: .filter, names: preNames),
      PipelineStep(type: .mixer, name: "mix_4_to_2"),
      PipelineStep(type: .filter, names: postNames),
    ]
    return config
  }

  private func makeInputChunk(frames: Int, channels: Int) -> AudioChunk {
    var chunk = AudioChunk(frames: frames, channels: channels)
    for channel in 0..<channels {
      for frame in 0..<frames {
        chunk[channel, frame] =
          sin(2 * .pi * 1_000 * Double(frame) / Double(Self.sampleRate))
      }
    }
    return chunk
  }

  private func convolutionCoefficients(_ count: Int) -> [Double] {
    (0..<count).map { index in
      let x = Double(index) - Double(count - 1) * 0.5
      return x == 0 ? 1 : sin(.pi * x) / (.pi * x)
    }
  }

  private func check(_ timing: Double, _ what: String) throws {
    guard timing.isFinite, timing > 0 else {
      throw BenchmarkError("\(what) benchmark returned invalid timing: \(timing)")
    }
  }

  private func iterations(_ chunkSize: Int, targetFrames: Int) -> Int {
    max(20, targetFrames / chunkSize)
  }

  private func format(_ value: Double, decimals: Int) -> String {
    value.formatted(
      .number.precision(.fractionLength(decimals)).grouping(.never)
        .locale(Locale(identifier: "en_US_POSIX")))
  }
}

struct RustBenchmark {
  private let binary: String

  init?() {
    if let path = ProcessInfo.processInfo.environment["REFERENCE_FILTERS_BIN"] {
      binary = path
    } else {
      var path =
        URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Tests/RustHarnesses/target/release/reference_filters")
        .path
      #if os(Windows)
        path += ".exe"
      #endif
      binary = path
    }
    guard FileManager.default.isExecutableFile(atPath: binary) else {
      print(
        "Rust harness not found at \(binary). Build it with `cargo build --release --manifest-path Tests/RustHarnesses/Cargo.toml` or set REFERENCE_FILTERS_BIN."
      )
      return nil
    }
  }

  func run(_ arguments: [String]) throws -> Double {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: binary)
    process.arguments = ["bench"] + arguments
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr
    try process.run()
    let outputData = stdout.fileHandleForReading.readDataToEndOfFile()
    let errorData = stderr.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      let message = String(decoding: errorData, as: UTF8.self)
      throw BenchmarkError("Rust benchmark failed: \(message)")
    }
    let output = String(decoding: outputData, as: UTF8.self).trimmingCharacters(
      in: .whitespacesAndNewlines)
    guard let result = Double(output), result.isFinite, result > 0 else {
      throw BenchmarkError("Rust benchmark returned invalid timing: '\(output)'")
    }
    return result
  }
}

private struct BenchmarkError: Error, CustomStringConvertible {
  let description: String

  init(_ description: String) {
    self.description = description
  }
}
