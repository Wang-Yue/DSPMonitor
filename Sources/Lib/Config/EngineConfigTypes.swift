// Standalone Engine Configuration and API Types

import Foundation

/// Engine processing state.
public enum ProcessingState: String, Codable, Sendable, Equatable {
  case inactive = "Inactive"
  case starting = "Starting"
  case running = "Running"
  case paused = "Paused"
  case stalled = "Stalled"
}

/// Why the engine stopped.
public enum ProcessingStopReason: Sendable, Equatable {
  case none
  case done
  case captureError(String)
  case playbackError(String)
  case captureFormatChange(Int)
  case playbackFormatChange(Int)
  case unknownError(String)
}

public struct StateUpdate: Sendable {
  public let state: ProcessingState
  public let stopReason: ProcessingStopReason

  public init(state: ProcessingState, stopReason: ProcessingStopReason) {
    self.state = state
    self.stopReason = stopReason
  }
}

public struct AudioDevice: Identifiable, Sendable, Equatable {
  public var id: String { name }
  public let name: String
  public init(name: String) { self.name = name }
}

public enum AudioBackendError: Error, LocalizedError, Sendable {
  case configParse(message: String)
  case commandSend(message: String)
  case invalidSamplerate(message: String)
  case spectrumCompute(message: String)
  case engineNotRunning
  case bufferEmpty

  public var errorDescription: String? {
    switch self {
    case .configParse(let m): return "Config parse error: \(m)"
    case .commandSend(let m): return "Command send error: \(m)"
    case .invalidSamplerate(let m): return "Invalid samplerate: \(m)"
    case .spectrumCompute(let m): return "Spectrum compute error: \(m)"
    case .engineNotRunning: return "Engine not running"
    case .bufferEmpty: return "Audio history buffer is empty"
    }
  }
}

// MARK: - Telemetry

/// Per-channel signal levels of the latest chunk, in dBFS (-100 = silent).
public struct VuLevels: Codable, Sendable, Equatable {
  public let playback_rms: [Float]
  public let playback_peak: [Float]
  public let capture_rms: [Float]
  public let capture_peak: [Float]

  public init(
    playback_rms: [Float], playback_peak: [Float], capture_rms: [Float], capture_peak: [Float]
  ) {
    self.playback_rms = playback_rms
    self.playback_peak = playback_peak
    self.capture_rms = capture_rms
    self.capture_peak = capture_peak
  }
}

/// A log-binned magnitude spectrum: bin centres (Hz) and levels (dBFS).
public struct Spectrum: Codable, Sendable, Equatable {
  public let frequencies: [Float]
  public let magnitudes: [Float]

  public init(frequencies: [Float], magnitudes: [Float]) {
    self.frequencies = frequencies
    self.magnitudes = magnitudes
  }
}

/// Recent samples, one array per channel (oldest first).
public struct AudioSamples: Codable, Sendable, Equatable {
  public let channels: [[Float]]

  public init(channels: [[Float]]) {
    self.channels = channels
  }

  public var left: [Float] { channels.first ?? [] }
  public var right: [Float] { channels.count > 1 ? channels[1] : (channels.first ?? []) }
}

// MARK: - Capability data model

public enum SampleFormat: String, Codable, CaseIterable, Sendable {
  case s16 = "S16"
  case s24 = "S24"
  case s32 = "S32"
  case f32 = "F32"
}

public struct SamplerateCapability: Codable, Sendable, Equatable {
  public let samplerate: Int
  public let formats: [String]

  public init(samplerate: Int, formats: [String]) {
    self.samplerate = samplerate
    self.formats = formats
  }
}

public struct ChannelCapability: Codable, Sendable, Equatable {
  public let channels: Int
  public let samplerates: [SamplerateCapability]

  public init(channels: Int, samplerates: [SamplerateCapability]) {
    self.channels = channels
    self.samplerates = samplerates
  }
}

public struct DeviceCapabilitySet: Codable, Sendable, Equatable {
  public let capabilities: [ChannelCapability]

  public init(capabilities: [ChannelCapability]) {
    self.capabilities = capabilities
  }
}

public struct AudioDeviceDescriptor: Codable, Sendable, Equatable {
  public let name: String
  public let capability_sets: [DeviceCapabilitySet]

  public init(name: String = "", capability_sets: [DeviceCapabilitySet] = []) {
    self.name = name
    self.capability_sets = capability_sets
  }
}

// MARK: - Device Config Models

/// Audio I/O backend.
public enum AudioBackendType: String, Codable, Equatable, Sendable {
  case coreAudio = "CoreAudio"
  case pipeWire = "PipeWire"
  case windowsAPO = "WindowsAPO"
}

public struct CaptureDeviceConfig: Codable, Equatable, Sendable {
  public var type: AudioBackendType
  public var channels: Int
  public var device: String?
  public var loopback: Bool { true }

  enum CodingKeys: String, CodingKey {
    case type, channels, device, loopback
  }

  public init(type: AudioBackendType, channels: Int, device: String? = nil) {
    self.type = type
    self.channels = channels
    self.device = device
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    type = try container.decode(AudioBackendType.self, forKey: .type)
    channels = try container.decode(Int.self, forKey: .channels)
    device = try container.decodeIfPresent(String.self, forKey: .device)
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(type, forKey: .type)
    try container.encode(channels, forKey: .channels)
    try container.encodeIfPresent(device, forKey: .device)
    try container.encode(true, forKey: .loopback)
  }
}

public struct PlaybackDeviceConfig: Codable, Equatable, Sendable {
  public var type: AudioBackendType
  public var channels: Int
  public var device: String?

  enum CodingKeys: String, CodingKey {
    case type, channels, device
  }
  public init(type: AudioBackendType, channels: Int, device: String? = nil) {
    self.type = type
    self.channels = channels
    self.device = device
  }
}

public struct DevicesConfig: Codable, Equatable, Sendable {
  public var samplerate: Int
  public var chunksize: Int
  public var capture: CaptureDeviceConfig
  public var playback: PlaybackDeviceConfig
  /// Silence detection threshold (dB). 0 = disabled.
  public var silenceThreshold: Double?
  /// Silence detection timeout (seconds). 0 = disabled.
  public var silenceTimeout: Double?

  enum CodingKeys: String, CodingKey {
    case samplerate, chunksize, capture, playback
    case silenceThreshold = "silence_threshold"
    case silenceTimeout = "silence_timeout"
  }

  public init(
    samplerate: Int = 0, chunksize: Int, capture: CaptureDeviceConfig, playback: PlaybackDeviceConfig
  ) {
    self.samplerate = samplerate
    self.chunksize = chunksize
    self.capture = capture
    self.playback = playback
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    samplerate = try container.decodeIfPresent(Int.self, forKey: .samplerate) ?? 0
    chunksize = try container.decode(Int.self, forKey: .chunksize)
    capture = try container.decode(CaptureDeviceConfig.self, forKey: .capture)
    playback = try container.decode(PlaybackDeviceConfig.self, forKey: .playback)
    silenceThreshold = try container.decodeIfPresent(Double.self, forKey: .silenceThreshold)
    silenceTimeout = try container.decodeIfPresent(Double.self, forKey: .silenceTimeout)
  }
}
