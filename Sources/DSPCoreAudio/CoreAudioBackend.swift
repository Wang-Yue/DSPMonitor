// CoreAudio implementation of `AudioBackend`.

import DSPBackend
import DSPConfig
import DSPLogging

private let logger = Logger(label: "dsp.backend")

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

  /// The configured chunk size, which the stream asks the device for as
  /// its buffer size, so each IO call is processed in one piece. Core Audio sets the buffer
  /// size per process, so it is normally granted; if not, the pipeline is
  /// built for the size the device runs.
  public func chunkSize(deviceName: String?, configured: Int?) -> Int {
    let requested = configured ?? DeviceSettings.defaultChunkSize
    var frames = requested
    if let device = CoreAudioDevice.deviceID(forName: deviceName, scope: .output) {
      CoreAudioDevice.setBufferFrameSize(device, requested, scope: .output)
      if let granted = CoreAudioDevice.bufferFrameSize(device, scope: .output), granted != requested {
        logger.warning("Device runs \(granted)-frame buffers instead of \(requested)")
        frames = granted
      }
    }
    return frames
  }

  public func openStream(
    deviceName: String?,
    format: StreamFormat,
    chunkSize: Int,
    onEvent: @escaping @Sendable () -> Void,
    onCycle: @escaping @Sendable (borrowing InputBuffers, borrowing OutputBuffers) -> Void
  ) throws(BackendError) -> any AudioStream {
    try CoreAudioStream(
      deviceName: deviceName, format: format, chunkSize: chunkSize,
      onEvent: onEvent, onCycle: onCycle)
  }

  public func makeDeviceListWatcher(
    _ handler: @escaping @Sendable () -> Void
  ) -> any AudioDeviceListWatcher {
    DeviceListWatcher(handler)
  }
}
