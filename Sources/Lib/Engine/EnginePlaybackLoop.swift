// Playback thread body. Drains the processing→playback SPSC queue and writes
// each chunk to the playback backend.

import DSPAudio
import DSPBackend
import DSPConfig
import DSPLogging
import Foundation
import Synchronization

/// `@unchecked Sendable` is a transfer vouch: this instance crosses the
/// Thread spawn boundary, then is accessed only by the playback thread.
final class EnginePlaybackLoop: @unchecked Sendable {
  private let logger = Logger(label: "dsp.playback")
  private let shared: EngineSharedState
  private let playback: PlaybackBackend
  private let chunkSize: Int
  private let pipelineRate: Int
  private let onStop: (ProcessingStopReason) -> Void

  init(
    shared: EngineSharedState,
    playback: PlaybackBackend,
    pipelineRate: Int,
    chunkSize: Int,
    onStop: @escaping (ProcessingStopReason) -> Void
  ) {
    self.shared = shared
    self.playback = playback
    self.pipelineRate = pipelineRate
    self.chunkSize = chunkSize
    self.onStop = onStop
  }

  func run() {
    logger.info("Playback thread started")
    setRealtimeThreadPriority(name: "Playback", bufferFrames: chunkSize, sampleRate: pipelineRate)

    while !shared.shouldStop.load(ordering: .acquiring) {
      shared.processedSemaphore.wait()
      if shared.shouldStop.load(ordering: .acquiring) { break }

      while let chunk = shared.processedQueue.dequeue() {
        if shared.shouldStop.load(ordering: .acquiring) { return }

        do {
          try playback.write(chunk: chunk)
        } catch {
          logger.error("Playback error: %s", .string("\(error)"))
          onStop(.playbackError("\(error)"))
          return
        }
      }
    }
    logger.info("Playback thread stopped")
  }
}
