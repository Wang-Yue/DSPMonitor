// The engine API for apps and daemons: an actor over `SwiftDSPEngine`
// that keeps the API surface small and stable.
// Log level and log delivery are configured directly on `Logger`.

import DSPBackend
import DSPConfig
import DSPEngine
import DSPShared
import Foundation

#if canImport(DSPCoreAudio)
  import DSPCoreAudio
#elseif canImport(DSPPipeWire)
  import DSPPipeWire
#endif

private func makeDefaultBackend() -> any AudioBackend {
  #if canImport(DSPCoreAudio)
    return CoreAudioBackend()
  #elseif canImport(DSPPipeWire)
    return PipeWireBackend()
  #else
    #error("No supported audio backend available on this platform")
  #endif
}

// MARK: - The actor

public actor DSPEngine {
  private let engine = SwiftDSPEngine(backend: makeDefaultBackend())

  public init() {}

  // MARK: Lifecycle

  public func start(configJson: String) async throws {
    try await engine.setConfig(json: configJson)
  }

  public func stop() async {
    await engine.stop()
  }

  /// Let a control app set faders and watch the signal through `shared`
  /// (headless hosts; see `SharedState`).
  public func attach(_ shared: SharedState) async {
    await engine.attach(shared)
  }

  /// Chunk size of the configuration being run, if any.
  public func chunkSize() async -> Int? {
    await engine.chunkSize
  }

  /// Device named by the configuration being run (`nil`: the default).
  public func deviceName() async -> String? {
    await engine.deviceName
  }

  public func setVolume(_ db: Float) async {
    await engine.setVolume(db)
  }

  public func setMute(_ mute: Bool) async {
    await engine.setMute(mute)
  }

  public func setFaderVolume(_ fader: Fader, _ db: Float) async {
    await engine.setFaderVolume(fader, db)
  }

  public func setFaderMute(_ fader: Fader, _ mute: Bool) async {
    await engine.setFaderMute(fader, mute)
  }

  public func getStatus() async -> StateUpdate {
    await engine.getStatus()
  }

  // MARK: Telemetry

  /// Measure levels and keep sample history for `getVuLevels`,
  /// `getSpectrum` and `getSamples`. Off by default (it costs CPU on the
  /// audio thread); a UI that shows them turns it on.
  public func setTelemetryEnabled(_ enabled: Bool) async {
    await engine.setTelemetryEnabled(enabled)
  }

  public func getVuLevels() async -> VuLevels {
    await engine.getVuLevels()
  }

  public func getSpectrum(
    isCapture: Bool, channel: UInt32?, minFreq: Double, maxFreq: Double, nBins: UInt32
  ) async throws -> Spectrum {
    try await engine.getSpectrum(
      isCapture: isCapture, channel: channel, minFreq: minFreq, maxFreq: maxFreq, nBins: nBins)
  }

  public func getSamples(isCapture: Bool, nFrames: UInt32) async throws -> AudioSamples {
    try await engine.getSamples(isCapture: isCapture, nFrames: nFrames)
  }

  // MARK: Devices

  /// Output devices that can be processed.
  public func outputDevices() async -> [AudioDevice] {
    await engine.outputDevices()
  }

  /// Supported channel counts and sample rates of `name`.
  public func deviceCapabilities(name: String) async -> AudioDeviceDescriptor? {
    await engine.deviceCapabilities(name: name)
  }

  /// The format `name` (`nil` = default output) runs at now.
  public func deviceFormat(name: String?) async throws -> StreamFormat {
    try await engine.deviceFormat(name: name)
  }

  /// Switch the device's sample rate; a running engine follows.
  public func setDeviceSampleRate(_ sampleRate: Int, name: String?) async throws {
    try await engine.setDeviceSampleRate(sampleRate, name: name)
  }
}
