// swift-tools-version:6.2
import PackageDescription

/// All targets opt in to strict memory safety: every use of an unsafe
/// construct must be acknowledged with `unsafe`.
let libSettings: [SwiftSetting] = [.strictMemorySafety()]

/// The platform-independent library modules, one per folder in Sources/.
let coreModules: [Target.Dependency] = [
  "DSPAudio", "DSPBackend", "DSPConfig", "DSPEngine", "DSPFFT", "DSPFilters",
  "DSPLogging", "DSPMixer", "DSPPipeline", "DSPRoomCorrection", "DSPShared",
]

/// DSPLib is the public face of the library: the engine API, re-exporting
/// the modules and this platform's audio backend.
func dspLib(backend: Target.Dependency) -> Target {
  .target(name: "DSPLib", dependencies: coreModules + [backend], swiftSettings: libSettings)
}

/// The real FFT uses vDSP on Apple systems and FFTW elsewhere. The `FFTW`
/// trait also selects FFTW on Apple systems for backend testing.
#if canImport(Darwin)
  let fftw: Target.Dependency = .target(name: "CFFTW", condition: .when(traits: ["FFTW"]))
  let products: [Product] = [
    .executable(name: "DSPMonitor", targets: ["DSPMonitor"]),
    .library(name: "DSPLib", targets: ["DSPLib"]),
  ]
  let platformTargets: [Target] = [
    dspLib(backend: "DSPCoreAudio"),
    .target(
      name: "DSPCoreAudio",
      dependencies: ["DSPBackend", "DSPConfig", "DSPAudio", "DSPLogging"],
      swiftSettings: libSettings,
      linkerSettings: [
        .linkedFramework("AudioToolbox"),
        .linkedFramework("CoreAudio"),
      ]
    ),
    .executableTarget(name: "DSPMonitor", dependencies: ["DSPLib"], swiftSettings: libSettings),
  ]
  let testDependencies: [Target.Dependency] = ["DSPLib", "DSPMonitor", "DSPRoomCorrection"]
  let testExcludes: [String] = []
#elseif os(Windows)
  let fftw: Target.Dependency = "CFFTW"
  let products: [Product] = [
    .library(name: "DSPMonitorAPO", type: .dynamic, targets: ["DSPMonitorAPO"])
  ]
  let platformTargets: [Target] = [
    // The COM ABI (object layout, vtables, reference counts, DLL exports).
    .target(name: "CDSPMonitorAPO", linkerSettings: [.linkedLibrary("ole32")]),
    .target(
      name: "DSPMonitorAPO",
      dependencies: [
        "CDSPMonitorAPO", "DSPWindowsAPO", "DSPConfig", "DSPPipeline", "DSPLogging", "DSPShared",
      ],
      swiftSettings: libSettings
    ),
  ]
  let testDependencies: [Target.Dependency] = coreModules
  let testExcludes: [String] = [
    // These test the macOS app's models.
    "EQAdvancedBandTests.swift",
    "PipelineStageBuildTests.swift",
    // Counts allocations with malloc hooks that Windows does not have.
    "HotPathAllocationTests.swift",
  ]
#else
  let fftw: Target.Dependency = "CFFTW"
  let products: [Product] = [
    .executable(name: "dspmonitor", targets: ["DSPMonitorDaemon"]),
    .library(name: "DSPLib", targets: ["DSPLib"]),
  ]
  let platformTargets: [Target] = [
    dspLib(backend: "DSPPipeWire"),
    .systemLibrary(
      name: "CPipeWire",
      pkgConfig: "libpipewire-0.3",
      providers: [.apt(["libpipewire-0.3-dev"])]
    ),
    .target(
      name: "DSPPipeWire",
      dependencies: ["CPipeWire", "DSPBackend", "DSPConfig", "DSPAudio", "DSPLogging"],
      swiftSettings: libSettings
    ),
    .executableTarget(name: "DSPMonitorDaemon", dependencies: ["DSPLib"], swiftSettings: libSettings),
  ]
  let testDependencies: [Target.Dependency] = ["DSPLib", "DSPRoomCorrection"]
  let testExcludes: [String] = [
    // These test the macOS app's models.
    "EQAdvancedBandTests.swift",
    "PipelineStageBuildTests.swift",
  ]
#endif

#if os(Windows)
  let cfftwTarget: Target = .systemLibrary(name: "CFFTW")
#else
  let cfftwTarget: Target = .systemLibrary(
    name: "CFFTW",
    pkgConfig: "fftw3",
    providers: [.brew(["fftw"]), .apt(["libfftw3-dev"])]
  )
#endif

let package = Package(
  name: "DSPMonitor",
  platforms: [.macOS(.v26)],
  products: products,
  traits: [
    .trait(name: "FFTW", description: "Use FFTW instead of vDSP for the real FFT.")
  ],
  targets: [
    cfftwTarget,
    .target(name: "DSPFFT", dependencies: [fftw], swiftSettings: libSettings),
    .target(name: "DSPConfig", swiftSettings: libSettings),
    .target(name: "DSPAudio", dependencies: ["DSPConfig"], swiftSettings: libSettings),
    .target(name: "DSPLogging", dependencies: ["DSPConfig"], swiftSettings: libSettings),
    .target(name: "DSPMixer", dependencies: ["DSPConfig", "DSPAudio"], swiftSettings: libSettings),
    .target(
      name: "DSPFilters",
      dependencies: ["DSPConfig", "DSPAudio", "DSPFFT"],
      swiftSettings: libSettings
    ),
    .target(
      name: "DSPPipeline",
      dependencies: ["DSPConfig", "DSPAudio", "DSPFilters", "DSPMixer", "DSPLogging"],
      swiftSettings: libSettings
    ),
    .target(name: "DSPBackend", dependencies: ["DSPConfig", "DSPAudio"], swiftSettings: libSettings),
    // The shared memory block through which a control app sets faders and
    // watches status and telemetry. The C layout is shared with the GUI.
    .target(name: "CDSPShared", linkerSettings: [.linkedLibrary("advapi32", .when(platforms: [.windows]))]),
    .target(
      name: "DSPShared",
      dependencies: ["CDSPShared", "DSPConfig", "DSPAudio"],
      swiftSettings: libSettings
    ),
    .target(
      name: "DSPEngine",
      dependencies: [
        "DSPConfig", "DSPAudio", "DSPFFT", "DSPPipeline", "DSPBackend", "DSPLogging", "DSPShared",
      ],
      swiftSettings: libSettings
    ),
    // Measurement math for room correction: sweeps, deconvolution, FIR
    // design and PEQ fitting.
    .target(
      name: "DSPRoomCorrection",
      dependencies: ["DSPConfig", "DSPFFT", "DSPFilters"],
      swiftSettings: libSettings
    ),
    // The Windows APO's processing, kept free of COM so it is tested on
    // every platform.
    .target(
      name: "DSPWindowsAPO",
      dependencies: ["DSPConfig", "DSPAudio", "DSPPipeline", "DSPShared"],
      swiftSettings: libSettings
    ),

    // Filter and pipeline timings against the reference Rust harness; kept
    // out of the tests so they stay fast. Run with `make bench`.
    .executableTarget(
      name: "DSPBenchmark",
      dependencies: ["DSPAudio", "DSPConfig", "DSPFilters", "DSPPipeline"],
      path: "Benchmarks/DSPBenchmark",
      swiftSettings: libSettings
    ),

    .testTarget(
      name: "DSPMonitorTests",
      dependencies: testDependencies + ["DSPWindowsAPO"],
      exclude: testExcludes
    ),
  ] + platformTargets
)
