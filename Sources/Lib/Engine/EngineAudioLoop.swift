// Single audio thread body: capture → pipeline → playback.

import DSPAudio
import DSPBackend
import DSPConfig
import DSPLogging
import DSPPipeline
import Foundation

/// The loop owns its working chunks and active pipeline. Pipeline updates
/// are handed off from the control actor through a single-producer queue.
final class EngineAudioLoop: @unchecked Sendable {
  private let logger = Logger(label: "dsp.audio")

  private let shared: EngineSharedState
  private let stateMachine: EngineStateMachine
  private let capture: CaptureBackend
  private let playback: PlaybackBackend
  private let processingParams: ProcessingParameters

  private let chunkSize: Int
  private let channels: Int
  private let samplerate: Int
  private let onStop: (ProcessingStopReason) -> Void

  private let pipelineQueue = SPSCQueue<Pipeline>(minimumCapacity: 2)
  private var activePipeline: Pipeline
  private var captureScratch: AudioChunk
  private var pipelineScratch: AudioChunk
  private var silenceCounter: SilenceCounter
  private var watchdog = StallWatchdog(timeoutSeconds: 0.5)

  init(
    shared: EngineSharedState,
    stateMachine: EngineStateMachine,
    capture: CaptureBackend,
    playback: PlaybackBackend,
    processingParams: ProcessingParameters,
    pipelineRate: Int,
    pipeline: Pipeline,
    pipelineScratch: AudioChunk,
    chunkSize: Int,
    channels: Int,
    silenceThresholdDb: Double,
    silenceTimeoutSeconds: Double,
    onStop: @escaping (ProcessingStopReason) -> Void
  ) {
    self.shared = shared
    self.stateMachine = stateMachine
    self.capture = capture
    self.playback = playback
    self.processingParams = processingParams
    self.samplerate = pipelineRate
    self.activePipeline = pipeline
    self.pipelineScratch = pipelineScratch
    self.chunkSize = chunkSize
    self.channels = channels
    self.onStop = onStop
    self.captureScratch = AudioChunk(frames: chunkSize, channels: channels)
    self.silenceCounter = SilenceCounter(
      thresholdDb: silenceThresholdDb,
      timeoutSeconds: silenceTimeoutSeconds,
      samplerate: pipelineRate,
      chunksize: chunkSize
    )
  }

  func run() {
    logger.info("Audio thread started")
    setRealtimeThreadPriority(name: "Audio", bufferFrames: chunkSize, sampleRate: samplerate)

    while !shared.shouldStop.load(ordering: .acquiring) {
      if let rate = capture.pendingRateChange {
        logger.info("Capture device rate changed to %f Hz; stopping engine", .double(rate))
        onStop(.captureFormatChange(Int(rate.rounded())))
        return
      }
      if let rate = playback.pendingRateChange {
        logger.info("Playback device rate changed to %f Hz; stopping engine", .double(rate))
        onStop(.playbackFormatChange(Int(rate.rounded())))
        return
      }

      do {
        guard try capture.read(frames: chunkSize, into: &captureScratch) else {
          handleEmptyRead()
          continue
        }
      } catch {
        logger.error("Capture error: %s", .string("\(error)"))
        onStop(.captureError("\(error)"))
        return
      }

      if shared.shouldStop.load(ordering: .acquiring) { break }
      watchdog.onSuccessfulRead { logger.info("Capture recovered from stall") }

      let loudestPeak = processingParams.updateCaptureLevels(from: captureScratch)
      let desired = silenceCounter.update(signalPeakDb: loudestPeak)
      let current = stateMachine.state
      if desired != current {
        stateMachine.setState(desired)
        playback.isPaused = (desired == .paused)
      }

      if let nextPipeline = pipelineQueue.dequeue() {
        activePipeline = nextPipeline
      }
      if stateMachine.state == .paused { continue }

      do {
        try activePipeline.process(input: captureScratch, into: &pipelineScratch)
      } catch {
        logger.error("Processing error: %s", .string("\(error)"))
        onStop(.unknownError("\(error)"))
        return
      }

      if shared.shouldStop.load(ordering: .acquiring) { break }

      do {
        try playback.write(chunk: pipelineScratch)
      } catch {
        logger.error("Playback error: %s", .string("\(error)"))
        onStop(.playbackError("\(error)"))
        return
      }
    }

    logger.info("Audio thread stopped")
  }

  func setPipeline(_ newPipeline: sending Pipeline) {
    _ = pipelineQueue.enqueue(newPipeline)
  }

  private func handleEmptyRead() {
    if shared.shouldStop.load(ordering: .acquiring) { return }
    if watchdog.tickEmptyRead() {
      stateMachine.setState(.stalled)
      logger.warning("Capture device stalled — no data for %fs", .double(watchdog.timeoutSeconds))
    }

    _ = capture.wait(timeout: .now() + .milliseconds(20))
  }
}

// MARK: - SilenceCounter

/// Counts consecutive silent chunks against a dB threshold and
/// reports back the desired engine state.
struct SilenceCounter {
  private let limitChunks: Int
  private let thresholdDb: Double
  private var silentChunks: Int = 0

  init(thresholdDb: Double, timeoutSeconds: Double, samplerate: Int, chunksize: Int) {
    self.thresholdDb = thresholdDb
    if timeoutSeconds > 0, chunksize > 0 {
      self.limitChunks = Int((timeoutSeconds * Double(samplerate) / Double(chunksize)).rounded())
    } else {
      self.limitChunks = 0
    }
  }

  mutating func update(signalPeakDb: Double) -> ProcessingState {
    guard limitChunks > 0 else { return .running }
    if signalPeakDb > thresholdDb {
      silentChunks = 0
      return .running
    }
    if silentChunks < limitChunks {
      silentChunks += 1
    }
    return silentChunks >= limitChunks ? .paused : .running
  }
}

// MARK: - StallWatchdog

/// Detects a hung capture device without using wall-clock time.
struct StallWatchdog {
  let timeoutSeconds: Double
  private var lastSuccessNs: UInt64
  private var triggered = false

  init(timeoutSeconds: Double) {
    self.timeoutSeconds = timeoutSeconds
    self.lastSuccessNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
  }

  mutating func tickEmptyRead() -> Bool {
    if triggered { return false }
    let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    let elapsed = Double(now &- lastSuccessNs) / 1_000_000_000.0
    if elapsed > timeoutSeconds {
      triggered = true
      return true
    }
    return false
  }

  mutating func onSuccessfulRead(_ onRecovery: () -> Void) {
    lastSuccessNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    if triggered {
      triggered = false
      onRecovery()
    }
  }
}
