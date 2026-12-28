import DSPConfig
import Synchronization

/// One fader's live values. Every field is atomic, so reads and writes are
/// wait-free from any thread.
public final class FaderState: Sendable {
  private let _target = AtomicDouble(ProcessingParameters.defaultVolume)
  private let _current = AtomicDouble(ProcessingParameters.defaultVolume)
  private let _muted = Atomic<Bool>(ProcessingParameters.defaultMute)
  private let _system = Atomic<Bool>(false)

  init() {}

  /// Volume (dB) the user asked for. Written by the control side.
  public var targetVolume: Sample {
    get { _target.value }
    set { _target.value = newValue }
  }

  /// Volume (dB) being applied, published by the filter that applies this
  /// fader; loudness compensation follows it.
  public var currentVolume: Sample {
    get { _current.value }
    set { _current.value = newValue }
  }

  public var isMuted: Bool {
    get { _muted.load(ordering: .acquiring) }
    set { _muted.store(newValue, ordering: .releasing) }
  }

  /// The operating system applies this level and mute (the main fader
  /// following the system volume): filters on the fader still publish it
  /// as the current volume, for loudness compensation, but apply no gain.
  public var isAppliedBySystem: Bool {
    get { _system.load(ordering: .acquiring) }
    set { _system.store(newValue, ordering: .releasing) }
  }
}

/// Values shared between the control side and the audio thread: the state
/// of every fader. All of it is atomic, so reads and writes are wait-free
/// from any thread.
public final class ProcessingParameters: Sendable {
  /// Default volume (dB) when an engine starts.
  public static let defaultVolume: Sample = 0.0
  /// Default mute state.
  public static let defaultMute = false

  /// Indexed by `Fader.rawValue`.
  private let faders: [FaderState] = Fader.allCases.map { _ in FaderState() }

  public init() {}

  public func fader(_ fader: Fader) -> FaderState { faders[fader.rawValue] }

  // The main fader, applied by the pipeline's master volume.

  /// Main fader volume (dB) the user asked for.
  public var targetVolume: Sample {
    get { faders[0].targetVolume }
    set { faders[0].targetVolume = newValue }
  }

  /// Main fader volume (dB) the pipeline is currently applying.
  public var currentVolume: Sample {
    get { faders[0].currentVolume }
    set { faders[0].currentVolume = newValue }
  }

  public var isMuted: Bool {
    get { faders[0].isMuted }
    set { faders[0].isMuted = newValue }
  }
}

/// Counts how long the capture signal stays at or below a dB threshold
/// and reports the state the engine should be in (`.running` or
/// `.paused`). Chunks may have any length.
public struct SilenceDetector: Sendable {
  private let limitFrames: Int
  private let thresholdDb: Double
  private var silentFrames = 0

  public init(thresholdDb: Double, timeoutSeconds: Double, samplerate: Int) {
    self.thresholdDb = thresholdDb
    if timeoutSeconds > 0, samplerate > 0 {
      limitFrames = max(Int((timeoutSeconds * Double(samplerate)).rounded()), 1)
    } else {
      limitFrames = 0
    }
  }

  /// `true` when the signal has been below the threshold for the timeout,
  /// after a chunk of `frames` frames peaking at `peakDb`.
  public mutating func isSilent(afterPeakDb peakDb: Double, frames: Int) -> Bool {
    guard limitFrames > 0 else { return false }
    if peakDb > thresholdDb {
      silentFrames = 0
      return false
    }
    if silentFrames < limitFrames { silentFrames += frames }
    return silentFrames >= limitFrames
  }
}
