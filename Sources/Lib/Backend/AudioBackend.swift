// Audio backend protocols.
//
// `ProcessingState` and `ProcessingStopReason` — used by both the
// engine internals and the public actor — live in `Engine/DSPEngine.swift`.

import DSPAudio
import DSPConfig
import Foundation

public func createCaptureBackend(config: CaptureDeviceConfig, sampleRate: Int, chunkSize: Int)
  throws -> CaptureBackend
{
  switch config.type {
  case .coreAudio:
    return CoreAudioCapture(config: config, sampleRate: sampleRate, chunkSize: chunkSize)
  }
}

public func createPlaybackBackend(config: PlaybackDeviceConfig, sampleRate: Int, chunkSize: Int)
  throws -> PlaybackBackend
{
  switch config.type {
  case .coreAudio:
    return CoreAudioPlayback(config: config, sampleRate: sampleRate, chunkSize: chunkSize)
  }
}

/// Protocol for audio capture backends
public protocol CaptureBackend: AnyObject {
  /// Open the capture device
  func open() throws
  /// Read a chunk of audio into the provided buffer. Returns false on end-of-stream or no data.
  func read(frames: Int, into chunk: inout AudioChunk) throws -> Bool
  /// Close the capture device
  func close()

  /// New nominal sample rate detected on the device since `open()`,
  /// or `nil` if the rate is still the one we asked for. Polled by
  /// the engine each chunk to surface
  /// `ProcessingStopReason.captureFormatChange` when a user (or
  /// another app) flips the device rate at runtime.
  var pendingRateChange: Double? { get }

  /// Wait for new samples to become available, up to the given timeout.
  func wait(timeout: DispatchTime) -> Bool
}

extension CaptureBackend {
  public var pendingRateChange: Double? { nil }
  public func wait(timeout: DispatchTime) -> Bool {
    Thread.sleep(forTimeInterval: 0.001)
    return false
  }
}

/// Protocol for audio playback backends
public protocol PlaybackBackend: AnyObject {
  /// Open the playback device
  func open() throws
  /// Write a chunk of audio
  func write(chunk: AudioChunk) throws
  /// Close the playback device
  func close()
  /// See `CaptureBackend.pendingRateChange`. Used to surface
  /// `ProcessingStopReason.playbackFormatChange`.
  var pendingRateChange: Double? { get }
  /// Push `frames` zero samples per channel into the output ring
  /// before the engine's first real chunk arrives. Used at startup
  /// to avoid an initial underrun while the processing pipeline starts.
  func prefillSilence(frames: Int) throws
  /// Flag to indicate if the playback is currently paused, to suppress underrun warnings.
  var isPaused: Bool { get set }
}

extension PlaybackBackend {
  public var pendingRateChange: Double? { nil }
  public func prefillSilence(frames: Int) throws {}
  public var isPaused: Bool {
    get { false }
    set {}
  }
}
