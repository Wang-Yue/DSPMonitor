import DSPAudio
import DSPConfig

/// The pipeline's implicit master volume. Applies the requested volume (or
/// silence when muted) and publishes the applied volume as
/// `currentVolume`, which loudness compensation follows.
public struct VolumeFilter: Filter {
  public let processingParameters: ProcessingParameters

  public init(processingParameters: ProcessingParameters) {
    self.processingParameters = processingParameters
  }

  /// Read the current gain once per chunk and publish it.
  public func currentGain() -> PrcFmt {
    let params = processingParameters
    let volume = params.targetVolume
    if params.currentVolume != volume { params.currentVolume = volume }
    return params.isMuted ? 0.0 : PrcFmt.fromDB(volume)
  }

  public mutating func process(_ samples: inout MutableSpan<PrcFmt>) {
    Self.apply(gain: currentGain(), to: &samples)
  }

  public static func apply(gain: PrcFmt, to samples: inout MutableSpan<PrcFmt>) {
    if gain == 0.0 {
      DSPOps.clear(&samples)
    } else if gain != 1.0 {
      DSPOps.scalarMultiply(&samples, by: gain)
    }
  }
}

/// A `Volume` filter: follows one aux fader's volume and mute. A change
/// ramps linearly in amplitude over `rampTime`, sample by sample, so moving
/// the fader or muting never clicks. The pipeline attaches the engine's
/// fader state; without it the filter passes audio through.
public struct FaderVolumeFilter: Filter {
  public let fader: Fader
  private let limit: PrcFmt
  private let rampFrames: Int

  private var state: FaderState?
  /// Gain applied to the next sample.
  private var gain: PrcFmt = 1.0
  /// Gain the ramp ends at.
  private var target: PrcFmt = 1.0
  private var step: PrcFmt = 0.0
  /// Samples left in the ramp.
  private var remaining = 0
  /// False until the first chunk, which starts at the fader's level
  /// instead of ramping up from unity.
  private var started = false

  init(parameters: VolumeParameters, sampleRate: Int) {
    fader = parameters.resolvedFader
    limit = parameters.limit ?? VolumeParameters.defaultLimit
    let ms = parameters.rampTime ?? VolumeParameters.defaultRampTime
    rampFrames = max(0, Int((ms * Double(sampleRate) / 1000.0).rounded()))
  }

  mutating func attach(_ parameters: ProcessingParameters) {
    state = parameters.fader(fader)
  }

  public mutating func process(_ samples: inout MutableSpan<PrcFmt>) {
    guard let state else { return }
    let volume = min(state.targetVolume, limit)
    if state.currentVolume != volume { state.currentVolume = volume }
    let wanted = state.isMuted ? 0.0 : PrcFmt.fromDB(volume)

    if !started {
      started = true
      gain = wanted
      target = wanted
    } else if wanted != target {
      // Retarget from wherever the current ramp has got to.
      target = wanted
      if rampFrames == 0 {
        gain = wanted
        remaining = 0
      } else {
        remaining = rampFrames
        step = (target - gain) / PrcFmt(rampFrames)
      }
    }

    var start = 0
    if remaining > 0 {
      let count = min(remaining, samples.count)
      for i in 0..<count {
        samples[i] *= gain
        gain += step
      }
      remaining -= count
      if remaining == 0 { gain = target }
      start = count
    }
    guard start < samples.count else { return }
    if gain == 0.0 {
      for i in start..<samples.count { samples[i] = 0.0 }
    } else if gain != 1.0 {
      for i in start..<samples.count { samples[i] *= gain }
    }
  }

  /// Continue the ramp of `source` (a filter on the same fader), so a
  /// rebuild neither jumps nor restarts a ramp.
  mutating func takeState(from source: FaderVolumeFilter) {
    guard source.fader == fader else { return }
    gain = source.gain
    target = source.target
    step = source.step
    remaining = source.remaining
    started = source.started
  }
}
