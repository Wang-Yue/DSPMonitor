import DSPAudio
import DSPConfig
import DSPPipeline
import Foundation

public enum WindowsAPOProcessorError: Error, CustomStringConvertible {
  case invalidAudioFormat
  case invalidConfiguration(String)
  case bufferSizeMismatch
  case processing(PipelineError)

  public var description: String {
    switch self {
    case .invalidAudioFormat:
      "Unsupported Windows APO audio format"
    case .invalidConfiguration(let message):
      "Invalid Windows APO configuration: \(message)"
    case .bufferSizeMismatch:
      "Windows APO audio buffer is too small"
    case .processing(let error):
      "Windows APO DSP processing failed: \(error)"
    }
  }
}

/// Preallocated adapter between Windows APO's interleaved Float32 buffers and
/// the shared planar Double-precision DSP pipeline.
public final class WindowsAPOProcessor {
  public let channels: Int
  public let maxFrames: Int

  private var pipeline: Pipeline
  private var input: AudioChunk
  private var output: AudioChunk

  public init(
    configJSON: String,
    sampleRate: Int,
    channels: Int,
    maxFrames: Int
  ) throws {
    guard sampleRate > 0, (1...64).contains(channels), (1...16_384).contains(maxFrames) else {
      throw WindowsAPOProcessorError.invalidAudioFormat
    }

    var config: DSPConfiguration
    do {
      config = try JSONDecoder().decode(DSPConfiguration.self, from: Data(configJSON.utf8))
    } catch {
      throw WindowsAPOProcessorError.invalidConfiguration("\(error)")
    }
    guard config.devices.capture.type == .windowsAPO,
      config.devices.playback.type == .windowsAPO
    else {
      throw WindowsAPOProcessorError.invalidConfiguration(
        "Both devices must use the WindowsAPO backend")
    }

    config.devices.samplerate = sampleRate
    config.devices.chunksize = maxFrames
    config.devices.capture.channels = channels
    config.devices.playback.channels = channels
    do {
      try ConfigLoader.validate(config)
    } catch {
      throw WindowsAPOProcessorError.invalidConfiguration("\(error)")
    }

    let processingParameters = ProcessingParameters()
    let pipeline: Pipeline
    do {
      pipeline = try Pipeline(
        config: config, processingParams: processingParameters, explicitChunkSize: maxFrames)
    } catch {
      throw WindowsAPOProcessorError.invalidConfiguration("\(error)")
    }
    guard pipeline.inputChannels == channels, pipeline.outputChannels == channels else {
      throw WindowsAPOProcessorError.invalidConfiguration(
        "The APO pipeline must preserve the endpoint channel count")
    }

    self.channels = channels
    self.maxFrames = maxFrames
    self.pipeline = pipeline
    input = AudioChunk(frames: maxFrames, channels: channels)
    output = AudioChunk(frames: maxFrames, channels: channels)
  }

  /// Processes one interleaved Float32 block without allocating.
  public func process(
    input source: UnsafeBufferPointer<Float>,
    output destination: UnsafeMutableBufferPointer<Float>,
    frames: Int
  ) throws {
    guard frames >= 0, frames <= maxFrames else {
      throw WindowsAPOProcessorError.bufferSizeMismatch
    }
    let sampleCount = frames * channels
    guard source.count >= sampleCount, destination.count >= sampleCount else {
      throw WindowsAPOProcessorError.bufferSizeMismatch
    }

    for frame in 0..<frames {
      for channel in 0..<channels {
        input[channel, frame] = Double(unsafe source[frame * channels + channel])
      }
    }
    input.validFrames = frames

    do {
      try pipeline.process(input: input, into: &output)
    } catch {
      throw WindowsAPOProcessorError.processing(error)
    }

    for frame in 0..<frames {
      for channel in 0..<channels {
        unsafe destination[frame * channels + channel] = Float(output[channel, frame])
      }
    }
  }
}

private enum WindowsAPOStatus {
  static let success: Int32 = 0
  static let invalidArgument: Int32 = 1
  static let invalidConfiguration: Int32 = 2
  static let unsupportedFormat: Int32 = 3
  static let bufferTooLarge: Int32 = 4
  static let processingFailure: Int32 = 5
}

@_cdecl("dspmonitor_apo_create")
public func dspmonitorAPOCreate(
  _ configJSON: UnsafePointer<CChar>?,
  _ sampleRate: Int32,
  _ channels: Int32,
  _ maxFrames: Int32,
  _ outProcessor: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
) -> Int32 {
  guard let configJSON = unsafe configJSON, let outProcessor = unsafe outProcessor else {
    return WindowsAPOStatus.invalidArgument
  }
  unsafe outProcessor.pointee = nil
  guard sampleRate > 0, channels > 0, maxFrames > 0 else {
    return WindowsAPOStatus.unsupportedFormat
  }

  do {
    let json = unsafe String(cString: configJSON)
    let processor = try WindowsAPOProcessor(
      configJSON: json,
      sampleRate: Int(sampleRate),
      channels: Int(channels),
      maxFrames: Int(maxFrames))
    unsafe outProcessor.pointee = unsafe Unmanaged.passRetained(processor).toOpaque()
    return WindowsAPOStatus.success
  } catch WindowsAPOProcessorError.invalidAudioFormat {
    return WindowsAPOStatus.unsupportedFormat
  } catch is WindowsAPOProcessorError {
    return WindowsAPOStatus.invalidConfiguration
  } catch {
    return WindowsAPOStatus.invalidConfiguration
  }
}

@_cdecl("dspmonitor_apo_process")
public func dspmonitorAPOProcess(
  _ handle: UnsafeMutableRawPointer?,
  _ input: UnsafePointer<Float>?,
  _ output: UnsafeMutablePointer<Float>?,
  _ frames: UInt32
) -> Int32 {
  guard let handle = unsafe handle else { return WindowsAPOStatus.invalidArgument }
  let processor =
    unsafe Unmanaged<WindowsAPOProcessor>.fromOpaque(handle).takeUnretainedValue()
  let frameCount = Int(frames)
  guard frameCount <= processor.maxFrames else { return WindowsAPOStatus.bufferTooLarge }
  if frameCount == 0 { return WindowsAPOStatus.success }
  guard let input = unsafe input, let output = unsafe output else {
    return WindowsAPOStatus.invalidArgument
  }

  let sampleCount = frameCount * processor.channels
  let source = unsafe UnsafeBufferPointer(start: input, count: sampleCount)
  let destination = unsafe UnsafeMutableBufferPointer(start: output, count: sampleCount)
  do {
    try unsafe processor.process(input: source, output: destination, frames: frameCount)
    return WindowsAPOStatus.success
  } catch {
    return WindowsAPOStatus.processingFailure
  }
}

@_cdecl("dspmonitor_apo_destroy")
public func dspmonitorAPODestroy(_ handle: UnsafeMutableRawPointer?) {
  guard let handle = unsafe handle else { return }
  unsafe Unmanaged<WindowsAPOProcessor>.fromOpaque(handle).release()
}
