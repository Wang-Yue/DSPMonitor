import Synchronization

/// Values shared between the control side and the audio thread. Every field
/// is atomic, so reads and writes are wait-free from any thread.
public final class ProcessingParameters: Sendable {
  /// Default volume (dB) when an engine starts.
  public static let defaultVolume: PrcFmt = 0.0
  /// Default mute state.
  public static let defaultMute = false

  private let _targetVolume = AtomicDouble(defaultVolume)
  private let _currentVolume = AtomicDouble(defaultVolume)
  private let _muted = Atomic<Bool>(defaultMute)

  public init() {}

  /// Volume (dB) the user asked for. Written by the control side, applied
  /// by the pipeline's master volume each chunk.
  public var targetVolume: PrcFmt {
    get { _targetVolume.value }
    set { _targetVolume.value = newValue }
  }

  /// Volume (dB) the pipeline is currently applying. Written by the master
  /// volume stage; read by loudness compensation.
  public var currentVolume: PrcFmt {
    get { _currentVolume.value }
    set { _currentVolume.value = newValue }
  }

  public var isMuted: Bool {
    get { _muted.load(ordering: .acquiring) }
    set { _muted.store(newValue, ordering: .releasing) }
  }
}

/// Counts consecutive silent chunks against a dB threshold and reports the
/// state the engine should be in (`.running` or `.paused`).
public struct SilenceDetector: Sendable {
  private let limitChunks: Int
  private let thresholdDb: Double
  private var silentChunks = 0

  public init(thresholdDb: Double, timeoutSeconds: Double, samplerate: Int, chunksize: Int) {
    self.thresholdDb = thresholdDb
    if timeoutSeconds > 0, chunksize > 0 {
      limitChunks = Int((timeoutSeconds * Double(samplerate) / Double(chunksize)).rounded())
    } else {
      limitChunks = 0
    }
  }

  /// `true` when the signal has been below the threshold for the timeout.
  public mutating func isSilent(afterPeakDb peakDb: Double) -> Bool {
    guard limitChunks > 0 else { return false }
    if peakDb > thresholdDb {
      silentChunks = 0
      return false
    }
    if silentChunks < limitChunks { silentChunks += 1 }
    return silentChunks >= limitChunks
  }
}
