// PipeWire implementation of `AudioBackend`.

import DSPBackend
import DSPConfig

public struct PipeWireBackend: AudioBackend {
  public let name = "pipewire"

  public init() {}

  public func outputDeviceNames() -> [String] {
    PipeWireDeviceDiscovery.outputDeviceNames()
  }

  public func describeDevice(name: String, isCapture: Bool) -> AudioDeviceDescriptor? {
    PipeWireDeviceDiscovery.describeDevice(name: name, isCapture: isCapture)
  }

  public func makeCaptureStream(
    deviceName: String?,
    channels: Int,
    sampleRate: Int,
    autoSampleRate: Bool = false,
    chunkSize: Int,
    onDeviceEvent: (@Sendable () -> Void)?,
    onInput: @escaping @Sendable (borrowing InputBuffers) -> Void
  ) throws(BackendError) -> any AudioCaptureStream {
    try PipeWireCaptureStream(
      deviceName: deviceName, channels: channels, sampleRate: sampleRate,
      autoSampleRate: autoSampleRate, chunkSize: chunkSize, onDeviceEvent: onDeviceEvent,
      onInput: onInput)
  }

  public func makePlaybackStream(
    deviceName: String?,
    channels: Int,
    sampleRate: Int,
    chunkSize: Int,
    onDeviceEvent: (@Sendable () -> Void)?
  ) throws(BackendError) -> any AudioPlaybackStream {
    try PipeWirePlaybackStream(
      deviceName: deviceName, channels: channels, sampleRate: sampleRate, chunkSize: chunkSize,
      onDeviceEvent: onDeviceEvent)
  }

  public func makeDeviceListWatcher(
    _ handler: @escaping @Sendable () -> Void
  ) -> any AudioDeviceListWatcher {
    PipeWireDeviceListWatcher(handler)
  }
}
