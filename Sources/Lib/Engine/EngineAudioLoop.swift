// Single audio thread body: capture → pipeline → playback.

import DSPAudio
import DSPBackend
import DSPConfig
import DSPLogging
import DSPPipeline
import Foundation
import Synchronization

/// The loop owns its working chunks and active pipeline. A single-slot
/// mailbox keeps only the latest pending pipeline update.
final class EngineAudioLoop: @unchecked Sendable {
  private let logger = Logger(label: "dsp.audio")

  private let stateMachine: EngineStateMachine
  private let capture: CaptureBackend
  private let playback: PlaybackBackend
  private let processingParams: ProcessingParameters

  private let chunkSize: Int
  private let samplerate: Int
  private let onStop: (ProcessingStopReason) -> Void

  // The slot owns one retained reference until either replaced or consumed.
  private let pendingPipeline = Atomic<UnsafeRawPointer?>(nil)
  /// Keeps swapped-out pipelines alive until the control thread collects them.
  private let retiredPipeline = Atomic<UnsafeRawPointer?>(nil)
  private var activePipeline: Pipeline
  private var captureScratch: AudioChunk
  private var pipelineScratch: AudioChunk
  private var silenceCounter: SilenceCounter
  private var watchdog = StallWatchdog(timeoutSeconds: 0.5)

  init(
    stateMachine: EngineStateMachine,
    capture: CaptureBackend,
    playback: PlaybackBackend,
    processingParams: ProcessingParameters,
    pipelineRate: Int,
    pipeline: Pipeline,
    chunkSize: Int,
    channels: Int,
    playbackChannels: Int,
    silenceThresholdDb: Double,
    silenceTimeoutSeconds: Double,
    onStop: @escaping (ProcessingStopReason) -> Void
  ) {
    self.stateMachine = stateMachine
    self.capture = capture
    self.playback = playback
    self.processingParams = processingParams
    self.samplerate = pipelineRate
    self.activePipeline = pipeline
    self.chunkSize = chunkSize
    self.onStop = onStop
    self.captureScratch = AudioChunk(frames: chunkSize, channels: channels)
    self.pipelineScratch = AudioChunk(frames: chunkSize, channels: playbackChannels)
    self.silenceCounter = SilenceCounter(
      thresholdDb: silenceThresholdDb,
      timeoutSeconds: silenceTimeoutSeconds,
      samplerate: pipelineRate,
      chunksize: chunkSize
    )
  }

  deinit {
    if let pending = pendingPipeline.exchange(nil, ordering: .acquiringAndReleasing) {
      releasePipeline(pending)
    }
    if let retired = retiredPipeline.exchange(nil, ordering: .acquiringAndReleasing) {
      releasePipeline(retired)
    }
  }

  func run() {
    logger.info("Audio thread started")
    setRealtimeThreadPriority(name: "Audio", bufferFrames: chunkSize, sampleRate: samplerate)

    while !stateMachine.shouldStop {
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

      if stateMachine.shouldStop { break }
      watchdog.onSuccessfulRead { logger.info("Capture recovered from stall") }

      let loudestPeak = processingParams.updateCaptureLevels(from: captureScratch)
      let desired = silenceCounter.update(signalPeakDb: loudestPeak)
      let current = stateMachine.state
      if desired != current {
        stateMachine.setState(desired)
        playback.isPaused = (desired == .paused)
      }

      if let nextPipeline = takePendingPipeline() {
        let previousPipeline = activePipeline
        activePipeline = nextPipeline
        retirePipeline(previousPipeline)
      }
      if stateMachine.state == .paused { continue }

      do {
        try activePipeline.process(input: captureScratch, into: &pipelineScratch)
      } catch {
        logger.error("Processing error: %s", .string("\(error)"))
        onStop(.unknownError("\(error)"))
        return
      }

      if stateMachine.shouldStop { break }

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
    let pointer = UnsafeRawPointer(Unmanaged.passRetained(newPipeline).toOpaque())
    if let replaced = pendingPipeline.exchange(pointer, ordering: .acquiringAndReleasing) {
      releasePipeline(replaced)
    }
  }

  /// Called by the control thread so the pipeline is released off the audio thread.
  func collectRetiredPipeline() {
    if let retired = retiredPipeline.exchange(nil, ordering: .acquiringAndReleasing) {
      releasePipeline(retired)
    }
  }

  private func takePendingPipeline() -> sending Pipeline? {
    guard let pointer = pendingPipeline.exchange(nil, ordering: .acquiringAndReleasing) else {
      return nil
    }
    return Unmanaged<Pipeline>.fromOpaque(pointer).takeRetainedValue()
  }

  private func retirePipeline(_ pipeline: Pipeline) {
    let pointer = UnsafeRawPointer(Unmanaged.passRetained(pipeline).toOpaque())
    if let uncollected = retiredPipeline.exchange(pointer, ordering: .acquiringAndReleasing) {
      logger.warning("Previous retired pipeline was not collected before the next swap")
      releasePipeline(uncollected)
    }
  }

  private func releasePipeline(_ pointer: UnsafeRawPointer) {
    Unmanaged<Pipeline>.fromOpaque(pointer).release()
  }

  private func handleEmptyRead() {
    if stateMachine.shouldStop { return }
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
