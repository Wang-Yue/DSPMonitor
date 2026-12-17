// CoreAudio implementation of `AudioBackend`.

import DSPBackend
import DSPConfig

public struct CoreAudioBackend: AudioBackend {
  public let name = "coreaudio"

  public init() {}

  public func outputDeviceNames() -> [String] {
    AudioDevices.outputDeviceNames()
  }

  public func describeDevice(name: String) -> AudioDeviceDescriptor? {
    CoreAudioCapabilities.describe(deviceName: name, isCapture: false)
  }

  public func currentFormat(deviceName: String?) throws(BackendError) -> StreamFormat {
    guard let device = CoreAudioDevice.deviceID(forName: deviceName, scope: .output) else {
      throw .deviceNotFound("Output device '\(deviceName ?? "default")' not found")
    }
    guard let format = deviceFormat(of: device) else {
      throw .initializationFailed("Output device '\(deviceName ?? "default")' reports no usable format")
    }
    return format
  }

  public func setSampleRate(_ sampleRate: Int, deviceName: String?) throws(BackendError) {
    guard let device = CoreAudioDevice.deviceID(forName: deviceName, scope: .output) else {
      throw .deviceNotFound("Output device '\(deviceName ?? "default")' not found")
    }
    guard CoreAudioDevice.setNominalSampleRate(device, Double(sampleRate)) else {
      throw .initializationFailed("Output device cannot run at \(sampleRate) Hz")
    }
  }

  public func openStream(
    deviceName: String?,
    format: StreamFormat,
    chunkSize: Int,
    output: PlaybackQueue,
    onEvent: @escaping @Sendable () -> Void,
    onInput: @escaping @Sendable (borrowing InputBuffers) -> Void
  ) throws(BackendError) -> any AudioStream {
    try CoreAudioStream(
      deviceName: deviceName, format: format, chunkSize: chunkSize, output: output,
      onEvent: onEvent, onInput: onInput)
  }

  public func makeDeviceListWatcher(
    _ handler: @escaping @Sendable () -> Void
  ) -> any AudioDeviceListWatcher {
    DeviceListWatcher(handler)
  }
}
