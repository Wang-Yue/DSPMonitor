// A control app's end of the shared block: set faders, and read what the
// engine is doing and the signal it publishes. The Swift counterpart of the
// Qt app's EngineLink (gui/engine/EngineLink.cpp), for the macOS app, which
// talks to its in-process engine through an in-memory block the same way
// the Qt app talks to the Linux daemon or the Windows APO.
//
// Control side: one thread (the app's main actor) uses a link.

import DSPAudio
import DSPConfig
import DSPShared
import Foundation

public final class ControlLink {
  public let shared: SharedState

  /// Levels are measured over at most this many frames.
  private static let maxLevelFrames = 16_384
  /// The spectrum's longest FFT: a power of two the history can be trusted
  /// for.
  private static let maxFFTLength = 16_384
  private static let silentDb: Float = -100

  /// Per side (capture, playback): the next frame levels start from, and
  /// the last levels measured.
  private var levelFrom: [UInt64] = [0, 0]
  private var lastPeak: [[Float]] = [[], []]
  private var lastRms: [[Float]] = [[], []]
  private let captureAnalyzer = SpectrumAnalyzer()
  private let playbackAnalyzer = SpectrumAnalyzer()

  public init(_ shared: SharedState) {
    self.shared = shared
  }

  // MARK: Faders

  public func fader(_ fader: Fader) -> SharedState.FaderLevel { shared.fader(fader) }

  /// Set a fader; the engine applies it at the next chunk.
  public func setFader(_ fader: Fader, _ level: SharedState.FaderLevel) {
    shared.setFader(fader, level)
  }

  public func setFader(_ fader: Fader, volume: Float) {
    var level = shared.fader(fader)
    level.volume = volume
    shared.setFader(fader, level)
  }

  public func setFader(_ fader: Fader, mute: Bool) {
    var level = shared.fader(fader)
    level.mute = mute
    shared.setFader(fader, level)
  }

  /// The main fader's level while the engine sets it from the system
  /// volume (it is read only then), else nil.
  public var linkedMain: SystemVolume? {
    guard shared.isMainLinked else { return nil }
    let level = shared.fader(.main)
    return SystemVolume(volume: Double(level.volume), muted: level.mute)
  }

  // MARK: Status

  public var state: ProcessingState { shared.processingState }
  public var format: StreamFormat? { shared.format }
  /// Frames per chunk as the engine runs, if it published one.
  public var chunkSize: Int? {
    let frames = shared.chunkSize
    return frames > 0 ? frames : nil
  }

  /// Keep telemetry flowing: call at least once a second while showing it.
  public func watch() { shared.beatViewer() }

  // MARK: Signal

  /// Levels in dBFS over the signal published since the previous call (the
  /// last ones again if nothing new arrived while running).
  public func levels() -> VuLevels {
    let running = state == .running
    for (which, capture) in [true, false].enumerated() {
      let channels = shared.publishedChannels(capture: capture)
      let end = shared.framesPublished(capture: capture)
      var from = levelFrom[which]
      if from > end || end - from > UInt64(SharedState.trustedHistoryFrames) {
        from = end > UInt64(Self.maxLevelFrames) ? end - UInt64(Self.maxLevelFrames) : 0
      }
      let n = Int(min(end - from, UInt64(Self.maxLevelFrames)))
      if !(n == 0 && running && lastPeak[which].count == channels) {
        var peaks = [Float](repeating: Self.silentDb, count: channels)
        var rmss = peaks
        if n > 0 {
          for (ch, frames) in shared.history(capture: capture, count: n, end: end).enumerated() {
            var sum = 0.0
            var peak: Float = 0
            for x in frames {
              sum += Double(x) * Double(x)
              peak = max(peak, abs(x))
            }
            peaks[ch] = Self.decibels(Double(peak))
            rmss[ch] = Self.decibels((sum / Double(n)).squareRoot())
          }
        }
        lastPeak[which] = peaks
        lastRms[which] = rmss
      }
      levelFrom[which] = end
      if !running {
        lastPeak[which] = [Float](repeating: Self.silentDb, count: channels)
        lastRms[which] = lastPeak[which]
      }
    }
    return VuLevels(
      playback_rms: lastRms[1], playback_peak: lastPeak[1],
      capture_rms: lastRms[0], capture_peak: lastPeak[0])
  }

  /// Log-binned spectrum of the recent signal on one side, of one channel
  /// or (if `channel` is nil) the average of all (see `SpectrumAnalyzer`).
  public func spectrum(
    isCapture: Bool, channel: Int?, minFreq: Double, maxFreq: Double, bins: Int
  ) throws -> Spectrum {
    let channels = shared.publishedChannels(capture: isCapture)
    let end = shared.framesPublished(capture: isCapture)
    guard channels > 0, end > 0 else { throw AudioBackendError.bufferEmpty }
    let analyzer = isCapture ? captureAnalyzer : playbackAnalyzer
    return try analyzer.compute(
      channels: channels, capacity: Self.maxFFTLength, channel: channel, minFreq: minFreq,
      maxFreq: maxFreq, bins: bins, sampleRate: shared.sampleRate
    ) { n in
      let all = shared.history(capture: isCapture, count: n, end: end)
      if let channel { return channel < all.count ? all[channel] : nil }
      guard var mono = all.first else { return nil }
      for other in all.dropFirst() {
        for i in 0..<n { mono[i] += other[i] }
      }
      let scale = 1 / Float(all.count)
      for i in 0..<n { mono[i] *= scale }
      return mono
    }
  }

  /// Up to the latest `frames` frames of every channel on one side.
  public func samples(isCapture: Bool, frames: Int) throws -> AudioSamples {
    let end = shared.framesPublished(capture: isCapture)
    guard shared.publishedChannels(capture: isCapture) > 0, end > 0, frames > 0 else {
      throw AudioBackendError.bufferEmpty
    }
    let n = Int(min(UInt64(min(frames, SharedState.trustedHistoryFrames)), end))
    return AudioSamples(channels: shared.history(capture: isCapture, count: n, end: end))
  }

  private static func decibels(_ linear: Double) -> Float {
    guard linear > 0 else { return silentDb }
    return max(Float(20 * log10(linear)), silentDb)
  }
}
