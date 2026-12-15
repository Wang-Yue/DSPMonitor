// CoreAudio implementation of `AudioBackend`.

import DSPBackend
import DSPConfig

public struct CoreAudioBackend: AudioBackend {
  public let name = "coreaudio"

  public init() {}

  public func outputDeviceNames() -> [String] {
    AudioDevices.outputDeviceNames()
  }

  public func describeDevice(name: String, isCapture: Bool) -> AudioDeviceDescriptor? {
    CoreAudioCapabilities.describe(deviceName: name, isCapture: isCapture)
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
    try CaptureStream(
      deviceName: deviceName, channels: channels, sampleRate: sampleRate, chunkSize: chunkSize,
      onDeviceEvent: onDeviceEvent, onInput: onInput)
  }

  public func makePlaybackStream(
    deviceName: String?,
    channels: Int,
    sampleRate: Int,
    chunkSize: Int,
    onDeviceEvent: (@Sendable () -> Void)?
  ) throws(BackendError) -> any AudioPlaybackStream {
    try PlaybackStream(
      deviceName: deviceName, channels: channels, sampleRate: sampleRate, chunkSize: chunkSize,
      onDeviceEvent: onDeviceEvent)
  }

  public func makeDeviceListWatcher(
    _ handler: @escaping @Sendable () -> Void
  ) -> any AudioDeviceListWatcher {
    DeviceListWatcher(handler)
  }
}
