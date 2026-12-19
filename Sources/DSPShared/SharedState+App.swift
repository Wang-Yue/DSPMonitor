// The control app's reads of the shared block: what the engine is doing and
// the signal it published. The Swift counterpart of what the Qt app reads in
// gui/engine/EngineLink.cpp. Control side, never the audio thread.

import CDSPShared
import DSPConfig

extension SharedState {
  /// Frames of history a reader can trust: the writer may be overwriting
  /// the oldest `DSPM_HISTORY_MAX_WRITE` while they are read.
  public static let trustedHistoryFrames = Int(DSPM_HISTORY_FRAMES - DSPM_HISTORY_MAX_WRITE)

  /// What the engine last published it is doing.
  public var processingState: ProcessingState {
    switch unsafe dspm_load32(&block.pointee.state) {
    case UInt32(DSPM_STATE_STARTING): .starting
    case UInt32(DSPM_STATE_RUNNING): .running
    case UInt32(DSPM_STATE_PAUSED): .paused
    case UInt32(DSPM_STATE_STALLED): .stalled
    default: .inactive
    }
  }

  /// The format the engine last published, if it runs at one.
  public var format: StreamFormat? {
    let format = StreamFormat(sampleRate: sampleRate, channels: channels)
    return format.isValid ? format : nil
  }

  /// Channels one side publishes.
  public func publishedChannels(capture: Bool) -> Int {
    let side = unsafe capture ? dspm_capture(block)! : dspm_playback(block)!
    return min(Int(unsafe dspm_load32_relaxed(&side.pointee.channels)), Int(DSPM_MAX_CHANNELS))
  }

  /// Frames one side has published so far.
  public func framesPublished(capture: Bool) -> UInt64 {
    let side = unsafe capture ? dspm_capture(block)! : dspm_playback(block)!
    return unsafe dspm_load64(&side.pointee.write_index)
  }

  /// The `count` frames of every published channel that end at frame
  /// `end` (see `framesPublished`), oldest first. Frames before the first
  /// one published read as silence.
  public func history(capture: Bool, count: Int, end: UInt64) -> [[Float]] {
    let side = unsafe capture ? dspm_capture(block)! : dspm_playback(block)!
    let mask = UInt64(DSPM_HISTORY_FRAMES - 1)
    return (0..<publishedChannels(capture: capture)).map { channel in
      let history = unsafe dspm_side_history(side, Int32(channel))!
      return (0..<count).map { i in
        let back = UInt64(count - i)
        guard back <= end else { return 0 }
        return unsafe dspm_bits_to_float(dspm_load32_relaxed(history + Int((end - back) & mask)))
      }
    }
  }
}
