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

  /// Process every cycle as it comes: the stream plays each cycle's
  /// output in the same IO call, so a chunk that waited for more input
  /// would add latency. The pipeline is built for the configured chunk
  /// size, which the stream asks the device for. Core Audio sets the buffer
  /// size per process, so it is normally granted; if not, the pipeline is
  /// built for the size the device runs.
  public func chunking(deviceName: String?, configured: Int?) -> Chunking {
    let requested = configured ?? DeviceSettings.defaultChunkSize
    var frames = requested
    if let device = CoreAudioDevice.deviceID(forName: deviceName, scope: .output) {
      CoreAudioDevice.setBufferFrameSize(device, requested, scope: .output)
      if let granted = CoreAudioDevice.bufferFrameSize(device, scope: .output), granted != requested {
        logger.warning("Device runs \(granted)-frame buffers instead of \(requested)")
        frames = granted
      }
    }
    return .cycles(frames: frames, maxFrames: max(requested, frames))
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
