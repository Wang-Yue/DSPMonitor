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

  /// Ask the device for IO buffers of the configured chunk size. Core Audio
  /// sets the buffer size per process, so the device normally grants it and
  /// the chunks stay fixed. If it grants another size, follow the cycles it
  /// runs instead of gathering chunks that don't line up with them.
  public func chunking(deviceName: String?, configured: Int?) -> Chunking {
    let requested = configured ?? DeviceSettings.defaultChunkSize
    guard let device = CoreAudioDevice.deviceID(forName: deviceName, scope: .output) else {
      return .fixed(requested)
    }
    CoreAudioDevice.setBufferFrameSize(device, requested, scope: .output)
    let granted = CoreAudioDevice.bufferFrameSize(device, scope: .output)
    let chunking = Chunking.requested(requested, granted: granted)
    if case .cycles(let frames, _) = chunking {
      logger.warning(
        "Device runs \(frames)-frame buffers instead of \(requested); processing each cycle as it comes")
    }
    return chunking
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
