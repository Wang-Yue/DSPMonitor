// Standalone Engine Configuration and API Types

#if canImport(FoundationEssentials)
  // Not Foundation: it would pull ICU into the Windows APO.
  import FoundationEssentials
  #if canImport(ucrt)
    import ucrt
  #elseif canImport(Glibc)
    import Glibc
  #endif
#else
  import Foundation
#endif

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
  /// The device failed or disappeared.
  case deviceError(String)
  /// The device switched to a format the configuration cannot run at
  /// (typically a channel count its mixers do not fit). Rebuild the
  /// configuration for the new format and start again.
  case formatChange(StreamFormat)
  case unknownError(String)
}

public struct StateUpdate: Sendable {
  public let state: ProcessingState
  public let stopReason: ProcessingStopReason
  /// The format the engine is processing at (nil while inactive).
  public let format: StreamFormat?
  /// The main fader while it follows the device's system volume (nil while
  /// it does not). A control app shows this level instead of its own.
  public let linkedMain: SystemVolume?

  public init(
    state: ProcessingState, stopReason: ProcessingStopReason, format: StreamFormat? = nil,
    linkedMain: SystemVolume? = nil
  ) {
    self.state = state
    self.stopReason = stopReason
    self.format = format
    self.linkedMain = linkedMain
  }
}

/// A level and mute, as the operating system's volume control for a device
/// holds them (and as the main fader shows them while it follows that
/// control).
public struct SystemVolume: Codable, Equatable, Sendable, CustomStringConvertible {
  /// Level in dB.
  public var volume: Double
  public var muted: Bool

  public init(volume: Double, muted: Bool) {
    self.volume = volume
    self.muted = muted
  }

  /// Lowest level a fader is set to; quieter system levels (down to
  /// silence) show as this.
  public static let floor = -100.0

  /// Levels closer than this are the same level (a fader holds a Float).
  public static let tolerance = 0.05

  /// Same mute, and levels within `tolerance`.
  public func matches(_ other: SystemVolume) -> Bool {
    muted == other.muted && abs(volume - other.volume) <= Self.tolerance
  }

  /// This level as a fader holds it: no lower than `floor`.
  public var asFader: SystemVolume {
    SystemVolume(volume: volume.isNaN ? Self.floor : max(volume, Self.floor), muted: muted)
  }

  public var description: String {
    "\((volume * 100).rounded() / 100) dB\(muted ? " (muted)" : "")"
  }
}

public struct AudioDevice: Identifiable, Sendable, Equatable {
  public var id: String { name }
  public let name: String
  public init(name: String) { self.name = name }
}

public enum AudioBackendError: Error, LocalizedError, Sendable {
  case configParse(message: String)
  case device(message: String)
  case spectrumCompute(message: String)
  case engineNotRunning
  case bufferEmpty

  public var errorDescription: String? {
    switch self {
    case .configParse(let m): return "Config parse error: \(m)"
    case .device(let m): return "Device error: \(m)"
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

// MARK: - Device settings

/// The sample rate and channel count audio runs at. It always comes from the
/// device (or, for the Windows APO, from the audio engine); it is never part
/// of the configuration.
public struct StreamFormat: Codable, Hashable, Sendable, CustomStringConvertible {
  public var sampleRate: Int
  public var channels: Int

  public init(sampleRate: Int, channels: Int) {
    self.sampleRate = sampleRate
    self.channels = channels
  }

  /// Both values are positive. A device in the middle of reconfiguring can
  /// briefly report zero for either.
  public var isValid: Bool { sampleRate > 0 && channels > 0 }

  public var description: String { "\(sampleRate) Hz, \(channels) ch" }

  enum CodingKeys: String, CodingKey {
    case sampleRate = "samplerate"
    case channels
  }
}

/// Which device to process and how. Everything is optional: an empty
/// section processes the system's default output device.
///
/// On macOS the device is tapped and processed in place; on Linux the
/// engine inserts itself in front of it. The Windows APO is loaded by the
/// audio engine for one endpoint and ignores `name`.
///
/// `chunksize` is read on macOS only. PipeWire and the Windows audio
/// engine set the number of frames each cycle carries, and the engine
/// processes cycles as they come.
public struct DeviceSettings: Codable, Equatable, Sendable {
  public static let defaultChunkSize = 1024

  /// Output device name; `nil` for the system default.
  public var name: String?
  /// Frames per processing chunk (macOS); `nil` for the default.
  public var chunksize: Int?
  /// Silence detection threshold (dB). Used only with a timeout.
  public var silenceThreshold: Double?
  /// Seconds below the threshold before output pauses. 0 or nil = never.
  public var silenceTimeout: Double?
  /// Make the main fader follow the device's system volume (the level the
  /// operating system's mixer shows). The engine only reads the system
  /// volume; the main fader then shows it, applies no gain of its own
  /// (the system already does) and ignores other changes. Loudness
  /// compensation follows the system level. Off when nil. Ignored for a
  /// device without a volume control.
  public var followSystemVolume: Bool?

  enum CodingKeys: String, CodingKey {
    case name, chunksize
    case silenceThreshold = "silence_threshold"
    case silenceTimeout = "silence_timeout"
    case followSystemVolume = "follow_system_volume"
  }

  public init(
    name: String? = nil, chunksize: Int? = nil,
    silenceThreshold: Double? = nil, silenceTimeout: Double? = nil,
    followSystemVolume: Bool? = nil
  ) {
    self.name = name
    self.chunksize = chunksize
    self.silenceThreshold = silenceThreshold
    self.silenceTimeout = silenceTimeout
    self.followSystemVolume = followSystemVolume
  }

  /// Whether the main fader follows the system volume.
  public var followsSystemVolume: Bool { followSystemVolume ?? false }

  /// Frames per processing chunk where the configuration sets it.
  public var chunkFrames: Int { chunksize ?? Self.defaultChunkSize }

  /// These settings without the ones the engine changes without
  /// restarting the device.
  public var restartRelevant: DeviceSettings {
    var settings = self
    settings.followSystemVolume = nil
    return settings
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let name = try container.decodeIfPresent(String.self, forKey: .name)
    self.name = name?.isEmpty == true ? nil : name
    chunksize = try container.decodeIfPresent(Int.self, forKey: .chunksize)
    silenceThreshold = try container.decodeIfPresent(Double.self, forKey: .silenceThreshold)
    silenceTimeout = try container.decodeIfPresent(Double.self, forKey: .silenceTimeout)
    followSystemVolume = try container.decodeIfPresent(Bool.self, forKey: .followSystemVolume)
  }
}
