import DSPAudio
import DSPConfig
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

public enum MixerError: Error, Sendable, CustomStringConvertible {
  /// `input.validFrames` is larger than the chunkSize the mixer was constructed with.
  case inputSizeMismatch(needed: Int, got: Int)
  /// Caller's output AudioChunk doesn't have enough capacity per channel.
  case outputBufferTooSmall(needed: Int, got: Int)
  /// Caller's output AudioChunk has the wrong channel count for this mixer.
  case channelCountMismatch(needed: Int, got: Int)

  public var description: String {
    switch self {
    case .inputSizeMismatch(let needed, let got):
      return "Mixer input size mismatch: needed \(needed), got \(got)"
    case .outputBufferTooSmall(let needed, let got):
      return "Mixer output buffer too small: needed \(needed), got \(got)"
    case .channelCountMismatch(let needed, let got):
      return "Mixer channel count mismatch: needed \(needed), got \(got)"
    }
  }
}

/// Mixer that changes channel count and routes/sums audio between channels.
public struct AudioMixer: Sendable {

  public let chunkSize: Int
  public let channelsIn: Int
  public let channelsOut: Int

  private struct PreparedSource: Sendable {
    let inChannel: Int
    let gain: PrcFmt
  }
  private let mapping: [[PreparedSource]]

  public init(config: MixerConfig, chunkSize: Int) {
    self.chunkSize = chunkSize
    self.channelsIn = config.channelsIn
    self.channelsOut = config.channelsOut

    var mapping = [[PreparedSource]](repeating: [], count: config.channelsOut)

    for map in config.mapping {
      let dest = map.dest
      guard dest < config.channelsOut else { continue }

      if map.mute == true {
        continue
      }

      var sources: [PreparedSource] = []
      for src in map.sources {
        if src.mute == true { continue }

        let gain = src.gainValue
        let isLinear = src.scale == .linear
        var linGain = isLinear ? gain : PrcFmt.fromDB(gain)

        if src.inverted == true {
          linGain *= -1.0
        }

        sources.append(PreparedSource(inChannel: src.channel, gain: linGain))
      }
      mapping[dest] = sources
    }
    self.mapping = mapping
  }
  /// Zero-allocation API. The caller pre-allocates `output` with
  /// `output.channels == channelsOut` and `output.frames >= input.validFrames`.
  /// The mixer writes the mixed samples directly and sets `output.validFrames`.
  public func process(input: borrowing AudioChunk, into output: inout AudioChunk)
    throws(MixerError)
  {
    let frames = input.validFrames
    guard frames <= chunkSize else {
      throw MixerError.inputSizeMismatch(needed: chunkSize, got: frames)
    }
    guard output.channels == channelsOut else {
      throw MixerError.channelCountMismatch(needed: channelsOut, got: output.channels)
    }
    guard output.frames >= frames else {
      throw MixerError.outputBufferTooSmall(needed: frames, got: output.frames)
    }

    output.validFrames = frames
    for outCh in 0..<channelsOut {
      output.withMutableChannel(outCh) { dst in
        DSPOps.clear(&dst)
        for src in mapping[outCh] where src.inChannel < input.channels && src.gain != 0.0 {
          input.withChannel(src.inChannel) { samples in
            if src.gain == 1.0 {
              DSPOps.add(samples, to: &dst)
            } else {
              DSPOps.multiplyAdd(samples, src.gain, to: &dst)
            }
          }
        }
      }
    }
  }
}
