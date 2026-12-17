// What the audio engine proposes for an APO connection, reduced to what
// decides whether DSPMonitor can process it.

import DSPConfig

public struct APOFormat: Equatable, Sendable, CustomStringConvertible {
  /// IEEE float samples (the format subtype).
  public var isFloat: Bool
  public var bytesPerSample: Int
  public var validBits: Int
  public var channels: Int
  public var sampleRate: Double
  public var channelMask: UInt32

  public init(
    isFloat: Bool, bytesPerSample: Int, validBits: Int, channels: Int, sampleRate: Double,
    channelMask: UInt32
  ) {
    self.isFloat = isFloat
    self.bytesPerSample = bytesPerSample
    self.validBits = validBits
    self.channels = channels
    self.sampleRate = sampleRate
    self.channelMask = channelMask
  }

  /// The audio engine's own range (AUDIO_MIN/MAX_FRAMERATE).
  static let rates = 10.0...384_000.0
  static let maxChannels = 64

  /// The format, if DSPMonitor processes it: 32-bit float at a rate and
  /// channel count the engine allows. Shared-mode audio is mixed in float,
  /// so this is what an endpoint effect is offered.
  public var streamFormat: StreamFormat? {
    guard isFloat, bytesPerSample == 4, validBits == 32,
      (1...Self.maxChannels).contains(channels), Self.rates.contains(sampleRate)
    else { return nil }
    return StreamFormat(sampleRate: Int(sampleRate.rounded()), channels: channels)
  }

  public var description: String {
    let kind = isFloat ? "float" : "int"
    return "\(channels) ch \(validBits)-bit \(kind) at \(sampleRate) Hz"
  }
}
