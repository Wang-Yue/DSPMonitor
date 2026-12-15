// Public actor exposed to the DSPMonitor app: a thin facade over
// `SwiftDSPEngine` that keeps the app's API surface small and stable.
// Log level and log delivery are configured directly on `Logger`.

import DSPBackend
import DSPConfig
import DSPEngine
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

  public func getAvailableDevices(backend: String, input: Bool) async -> [AudioDevice] {
    await engine.getAvailableDevices(backend: backend, input: input)
  }

  public func getDeviceCapabilities(
    backend: String,
    device: String,
    isCapture: Bool
  ) async -> AudioDeviceDescriptor? {
    await engine.getDeviceCapabilities(
      backend: backend, device: device, isCapture: isCapture)
  }
}
