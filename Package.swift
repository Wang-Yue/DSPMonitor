// swift-tools-version:6.2
import PackageDescription

/// All targets opt in to strict memory safety: every use of an unsafe
/// construct must be acknowledged with `unsafe`.
let libSettings: [SwiftSetting] = [.strictMemorySafety()]

/// The real FFT uses vDSP on Apple systems and FFTW elsewhere. The `FFTW`
/// trait also selects FFTW on Apple systems for backend testing.
#if canImport(Darwin)
  let fftw: Target.Dependency = .target(name: "CFFTW", condition: .when(traits: ["FFTW"]))
  let products: [Product] = [
    .executable(name: "DSPMonitor", targets: ["DSPMonitor"]),
    .library(name: "DSPLib", targets: ["DSPLib"]),
  ]
  let libraryTargets: [Target] = [
    .target(
      name: "DSPLib",
      dependencies: [
        "DSPConfig", "DSPAudio", "DSPBackend", "DSPCoreAudio",
        "DSPEngine", "DSPFFT", "DSPFilters", "DSPLogging", "DSPMixer", "DSPPipeline",
      ],
      path: "Sources/DSPLib",
      swiftSettings: libSettings
    )
  ]
  let platformTargets: [Target] = [
    .target(
      name: "DSPCoreAudio",
      dependencies: ["DSPBackend", "DSPConfig", "DSPAudio", "DSPLogging"],
      path: "Sources/Lib/CoreAudioBackend",
      swiftSettings: libSettings,
      linkerSettings: [
        .linkedFramework("AudioToolbox"),
        .linkedFramework("CoreAudio"),
      ]
    ),
    .executableTarget(
      name: "DSPMonitor",
      dependencies: [
        "DSPLib",
        "DSPConfig", "DSPAudio", "DSPBackend", "DSPCoreAudio", "DSPEngine", "DSPFFT", "DSPFilters",
        "DSPLogging", "DSPMixer", "DSPPipeline",
      ],
      path: "Sources/DSPMonitor",
      swiftSettings: libSettings
    ),
  ]
  let testDependencies: [Target.Dependency] = ["DSPLib", "DSPMonitor"]
  let testExcludes: [String] = []
#elseif os(Windows)
  let fftw: Target.Dependency = "CFFTW"
  let products: [Product] = [
    .library(name: "DSPMonitorAPO", type: .dynamic, targets: ["DSPMonitorAPO"])
  ]
  let libraryTargets: [Target] = []
  let platformTargets: [Target] = [
    // The COM ABI (object layout, vtables, reference counts, DLL exports).
    .target(
      name: "CDSPMonitorAPO",
      path: "Sources/CDSPMonitorAPO",
      linkerSettings: [.linkedLibrary("ole32")]
    ),
    .target(
      name: "DSPMonitorAPO",
      dependencies: ["CDSPMonitorAPO", "DSPWindowsAPO", "DSPConfig", "DSPLogging"],
      path: "Sources/DSPMonitorAPO",
      swiftSettings: libSettings
    ),
  ]
  let testDependencies: [Target.Dependency] = [
    "DSPConfig", "DSPAudio", "DSPBackend", "DSPEngine",
    "DSPFFT", "DSPFilters", "DSPLogging", "DSPMixer", "DSPPipeline",
  ]
  let testExcludes: [String] = [
    "EQAdvancedBandTests.swift",
    "HotPathAllocationTests.swift",
    "PipelineStageBuildTests.swift",
    "RoomCorrection",
  ]
#else
  let fftw: Target.Dependency = "CFFTW"
  let products: [Product] = [
    .executable(name: "dspmonitor", targets: ["DSPMonitorDaemon"]),
    .library(name: "DSPLib", targets: ["DSPLib"]),
  ]
  let libraryTargets: [Target] = [
    .target(
      name: "DSPLib",
      dependencies: [
        "DSPConfig", "DSPAudio", "DSPBackend", "DSPPipeWire",
        "DSPEngine", "DSPFFT", "DSPFilters", "DSPLogging", "DSPMixer", "DSPPipeline",
      ],
      path: "Sources/DSPLib",
      swiftSettings: libSettings
    )
  ]
  let platformTargets: [Target] = [
    .systemLibrary(
      name: "CPipeWire",
      path: "Sources/CPipeWire",
      pkgConfig: "libpipewire-0.3",
      providers: [.apt(["libpipewire-0.3-dev"])]
    ),
    .target(
      name: "DSPPipeWire",
      dependencies: ["CPipeWire", "DSPBackend", "DSPConfig", "DSPAudio", "DSPLogging"],
      path: "Sources/Lib/PipeWireBackend",
      swiftSettings: libSettings
    ),
    .executableTarget(
      name: "DSPMonitorDaemon",
      dependencies: ["DSPLib", "DSPConfig", "DSPLogging", "DSPPipeWire"],
      path: "Sources/DSPMonitorDaemon",
      swiftSettings: libSettings
    ),
  ]
  let testDependencies: [Target.Dependency] = ["DSPLib"]
  let testExcludes: [String] = [
    "EQAdvancedBandTests.swift",
    "PipelineStageBuildTests.swift",
    "RoomCorrection",
  ]
#endif

#if os(Windows)
let cfftwTarget: Target = .systemLibrary(name: "CFFTW", path: "Sources/CFFTW")
#else
let cfftwTarget: Target = .systemLibrary(
  name: "CFFTW",
  path: "Sources/CFFTW",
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
  dependencies: [],
  targets: [
    // Core DSP Targets
    cfftwTarget,
    .target(
      name: "DSPFFT",
      dependencies: [fftw],
      path: "Sources/Lib/FFT",
      swiftSettings: libSettings
    ),
    .target(
      name: "DSPConfig",
      path: "Sources/Lib/Config",
      swiftSettings: libSettings
    ),
    .target(
      name: "DSPAudio",
      dependencies: ["DSPConfig"],
      path: "Sources/Lib/Audio",
      swiftSettings: libSettings
    ),
    .target(
      name: "DSPLogging",
      dependencies: ["DSPConfig"],
      path: "Sources/Lib/Logging",
      swiftSettings: libSettings
    ),
    .target(
      name: "DSPMixer",
      dependencies: ["DSPConfig", "DSPAudio"],
      path: "Sources/Lib/Mixer",
      swiftSettings: libSettings
    ),
    .target(
      name: "DSPFilters",
      dependencies: ["DSPConfig", "DSPAudio", "DSPFFT"],
      path: "Sources/Lib/Filters",
      swiftSettings: libSettings
    ),
    .target(
      name: "DSPPipeline",
      dependencies: ["DSPConfig", "DSPAudio", "DSPFilters", "DSPMixer", "DSPLogging"],
      path: "Sources/Lib/Pipeline",
      swiftSettings: libSettings
    ),
    .target(
      name: "DSPBackend",
      dependencies: ["DSPConfig", "DSPAudio"],
      path: "Sources/Lib/Backend",
      swiftSettings: libSettings
    ),
    .target(
      name: "DSPEngine",
      dependencies: [
        "DSPConfig", "DSPAudio", "DSPFFT", "DSPPipeline", "DSPBackend", "DSPLogging",
      ],
      path: "Sources/Lib/Engine",
      swiftSettings: libSettings
    ),

    // The Windows APO's processing, kept free of COM so it is tested on
    // every platform.
    .target(
      name: "DSPWindowsAPO",
      dependencies: ["DSPConfig", "DSPAudio", "DSPPipeline"],
      path: "Sources/Lib/WindowsAPO",
      swiftSettings: libSettings
    ),

    .testTarget(
      name: "DSPMonitorTests",
      dependencies: testDependencies + ["DSPWindowsAPO"],
      path: "Tests/DSPMonitorTests",
      exclude: testExcludes
    ),
  ] + libraryTargets + platformTargets
)
