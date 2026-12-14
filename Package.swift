// swift-tools-version:6.2
import PackageDescription

/// All targets opt in to strict memory safety: every use of an unsafe
/// construct must be acknowledged with `unsafe`.
let libSettings: [SwiftSetting] = [.strictMemorySafety()]

let package = Package(
  name: "DSPMonitor",
  platforms: [.macOS(.v26)],
  products: [
    .executable(name: "DSPMonitor", targets: ["DSPMonitor"]),
    .library(name: "DSPLib", targets: ["DSPLib"]),
  ],
  dependencies: [],
  targets: [
    // Core DSP Targets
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
      dependencies: ["DSPConfig", "DSPAudio"],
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
      name: "DSPCoreAudio",
      dependencies: ["DSPBackend", "DSPConfig", "DSPAudio", "DSPLogging"],
      path: "Sources/Lib/CoreAudioBackend",
      swiftSettings: libSettings,
      linkerSettings: [
        .linkedFramework("AudioToolbox"),
        .linkedFramework("CoreAudio"),
      ]
    ),
    .target(
      name: "DSPEngine",
      dependencies: [
        "DSPConfig", "DSPAudio", "DSPPipeline", "DSPBackend", "DSPLogging",
      ],
      path: "Sources/Lib/Engine",
      swiftSettings: libSettings
    ),

    // App Library & Executable Targets
    .target(
      name: "DSPLib",
      dependencies: [
        "DSPConfig", "DSPAudio", "DSPBackend", "DSPCoreAudio", "DSPEngine", "DSPFilters",
        "DSPLogging", "DSPMixer", "DSPPipeline",
      ],
      path: "Sources/DSPLib",
      swiftSettings: libSettings
    ),
    .executableTarget(
      name: "DSPMonitor",
      dependencies: [
        "DSPLib",
        "DSPConfig", "DSPAudio", "DSPBackend", "DSPCoreAudio", "DSPEngine", "DSPFilters",
        "DSPLogging", "DSPMixer", "DSPPipeline",
      ],
      path: "Sources/DSPMonitor",
      swiftSettings: libSettings
    ),
    .testTarget(
      name: "DSPMonitorTests",
      dependencies: ["DSPLib", "DSPMonitor"],
      path: "Tests/DSPMonitorTests"
    ),
  ]
)
