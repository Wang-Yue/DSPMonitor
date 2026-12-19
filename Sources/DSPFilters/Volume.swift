import DSPAudio
import DSPConfig

/// A gain that moves to a new value linearly in amplitude over a fixed
/// number of samples, so volume and mute changes never click.
///
/// Once per chunk: `retarget` with the wanted gain, `apply` to every
/// channel (each gets the identical ramp), then `advance` by the chunk
/// length. Allocation-free.
public struct VolumeRamp: Sendable {
  public let rampFrames: Int
  /// Gain of the next sample.
  public private(set) var gain: PrcFmt = 1.0
  /// Gain the ramp ends at.
  public private(set) var target: PrcFmt = 1.0
  private var step: PrcFmt = 0.0
  /// Samples left in the ramp.
  private var remaining = 0
  /// False until the first chunk, which starts at the wanted gain instead
  /// of ramping from unity.
  private var started = false

  public init(rampFrames: Int) {
    self.rampFrames = max(0, rampFrames)
  }

  public init(rampTimeMs: Double, sampleRate: Int) {
    self.init(rampFrames: Int((rampTimeMs * Double(sampleRate) / 1000.0).rounded()))
  }

  public var isRamping: Bool { remaining > 0 }

  /// Start a ramp towards `wanted` when it differs from the current target,
  /// from wherever a running ramp has got to.
  public mutating func retarget(_ wanted: PrcFmt) {
    if !started {
      started = true
      gain = wanted
      target = wanted
      remaining = 0
    } else if wanted != target {
      target = wanted
      if rampFrames == 0 {
        gain = wanted
        remaining = 0
      } else {
        remaining = rampFrames
        step = (target - gain) / PrcFmt(rampFrames)
      }
    }
  }

  /// Scale `samples` by the ramp, starting from the current gain. Does not
  /// move the ramp, so every channel of a chunk gets the same gains.
  public func apply(to samples: inout MutableSpan<PrcFmt>) {
    var start = 0
    if remaining > 0 {
      let count = min(remaining, samples.count)
      for i in 0..<count {
        samples[i] *= gain + step * PrcFmt(i)
      }
      start = count
      if count == remaining {
        // The ramp ends inside this chunk; the rest is at the target.
        Self.scale(&samples, from: start, by: target)
      }
      return
    }
    Self.scale(&samples, from: start, by: gain)
  }

  /// Move the ramp forward by `frames` samples.
  public mutating func advance(by frames: Int) {
    guard remaining > 0 else { return }
    let count = min(remaining, frames)
    remaining -= count
    gain = remaining == 0 ? target : gain + step * PrcFmt(count)
  }

  /// Continue from `source`'s ramp (keeping this ramp's length for future
  /// changes).
  public mutating func takeState(from source: VolumeRamp) {
    gain = source.gain
    target = source.target
    step = source.step
    remaining = source.remaining
    started = source.started
  }

  private static func scale(_ samples: inout MutableSpan<PrcFmt>, from start: Int, by gain: PrcFmt) {
    guard start < samples.count, gain != 1.0 else { return }
    if gain == 0.0 {
      for i in start..<samples.count { samples[i] = 0.0 }
    } else {
      for i in start..<samples.count { samples[i] *= gain }
    }
  }
}

/// A volume control that follows one fader's volume and mute. A change
/// ramps linearly in amplitude over the ramp time, sample by sample, so
/// moving the fader or muting never clicks.
///
/// The pipeline's built-in master volume is one on the Main fader, applying
/// a single ramp to every channel (`update`, `apply` per channel,
/// `advance`). A `Volume` filter in the config is one on an aux fader, with
/// an optional limit; the pipeline attaches the engine's faders to it, and
/// until then it passes audio through.
public struct VolumeFilter: Filter {
  /// Ramp length of the master volume in a pipeline, in ms.
  public static let defaultRampTime = VolumeParameters.defaultRampTime

  public let fader: Fader
  private let limit: PrcFmt
  public private(set) var ramp: VolumeRamp
  private var state: FaderState?

  /// A volume on `fader` of `processingParameters` (the Main fader by
  /// default). `rampTime` is in ms; 0 applies every change at once.
  public init(
    processingParameters: ProcessingParameters, fader: Fader = .main,
    rampTime: Double = 0, sampleRate: Int = 48000
  ) {
    self.fader = fader
    limit = .infinity
    ramp = VolumeRamp(rampTimeMs: rampTime, sampleRate: sampleRate)
    state = processingParameters.fader(fader)
  }

  /// A `Volume` filter from the config, not yet attached to the faders.
  init(parameters: VolumeParameters, sampleRate: Int) {
    fader = parameters.resolvedFader
    limit = parameters.limit ?? VolumeParameters.defaultLimit
    ramp = VolumeRamp(
      rampTimeMs: parameters.rampTime ?? VolumeParameters.defaultRampTime,
      sampleRate: sampleRate)
  }

  mutating func attach(_ parameters: ProcessingParameters) {
    state = parameters.fader(fader)
  }

  /// Read the fader once per chunk and point the ramp at it. Publishes the
  /// applied volume as the fader's current volume, which loudness
  /// compensation follows. A fader the system applies is published but
  /// left at unity here.
  public mutating func update() {
    guard let state else { return }
    let volume = min(state.targetVolume, limit)
    if state.currentVolume != volume { state.currentVolume = volume }
    if state.isAppliedBySystem {
      ramp.retarget(1.0)
    } else {
      ramp.retarget(state.isMuted ? 0.0 : PrcFmt.fromDB(volume))
    }
  }

  /// Apply this chunk's ramp to one channel (call `update` first and
  /// `advance` after all channels).
  public func apply(to samples: inout MutableSpan<PrcFmt>) {
    guard state != nil else { return }
    ramp.apply(to: &samples)
  }

  public mutating func advance(by frames: Int) {
    ramp.advance(by: frames)
  }

  public mutating func process(_ samples: inout MutableSpan<PrcFmt>) {
    update()
    apply(to: &samples)
    advance(by: samples.count)
  }

  /// Continue the ramp of `source` (a volume on the same fader), so a
  /// rebuild neither jumps nor restarts a ramp.
  public mutating func takeState(from source: VolumeFilter) {
    guard source.fader == fader else { return }
    ramp.takeState(from: source.ramp)
  }
}
