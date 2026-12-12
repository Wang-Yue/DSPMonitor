// top-level engine orchestrator.
//
// This class owns the *shape* of an engine run — config, sizing,
// device handles, the three audio threads — but contains no audio
// processing logic itself. Each thread body lives in its own file:
//
//   * `EngineCaptureLoop`     — capture → DoP-decode → level meter
//                               → SPSC queue.
//   * `EngineProcessingLoop`  — SPSC dequeue → pipeline
//                               → SPSC enqueue.
//   * `EnginePlaybackLoop`    — SPSC dequeue → device write.
//
// All cross-thread state (the stop flag and SPSC queues) lives in
// `EngineSharedState`. State
// machine + stop-reason publication lives in `EngineStateMachine`.
//
// Lock-free / allocation-free guarantees
// --------------------------------------
//   * The audio threads use lock-free SPSC queues and atomics;
//     only `DispatchSemaphore` is used for signal/wait, which is
//     a kernel signaling primitive (not a lock).
//   * Every per-chunk allocation is pre-allocated at `start()` —
//     the working capture chunk and pipeline output scratch.
//   * The stall watchdog uses `clock_gettime_nsec_np` (vDSO read,
//     no syscall) — no `Date()` on the hot path.

import DSPAudio
import DSPBackend
import DSPConfig
import DSPLogging
import DSPPipeline
import Foundation
import Synchronization

internal final class DSPEngineCore {
  private let logger = Logger(label: "dsp.engine.core")

  // MARK: - Configuration

  internal private(set) var currentConfig: DSPConfiguration
  internal let processingParams: ProcessingParameters

  // MARK: - Shared state

  private let stateMachine = EngineStateMachine()
  private let shared = EngineSharedState()

  // MARK: - Public state surface

  internal var state: ProcessingState { stateMachine.state }
  internal var stopReason: ProcessingStopReason? { stateMachine.stopReason }

  // MARK: - Components built per run

  private var capture: CaptureBackend?
  private var playback: PlaybackBackend?
  private var processingLoop: EngineProcessingLoop?

  private var chunkSize: Int = 0

  // MARK: - Threading

  private let threadsExitGroup = DispatchGroup()

  // MARK: - Init

  internal init(config: DSPConfiguration) {
    self.currentConfig = config
    self.processingParams = ProcessingParameters()
  }

  // MARK: - Lifecycle

  internal func start() throws {
    guard state == .inactive else {
      logger.warning("Engine already running")
      return
    }

    stateMachine.setState(.starting)
    shared.shouldStop.store(false, ordering: .releasing)
    logger.info("Starting DSP engine")

    let runtime = try buildRuntime()
    self.capture = runtime.capture
    self.playback = runtime.playback
    self.chunkSize = runtime.chunkSize

    try runtime.capture.open()
    try runtime.playback.open()

    // Keep a few chunks ready for the CoreAudio render thread at startup.
    try runtime.playback.prefillSilence(frames: runtime.chunkSize * 4)

    spawnThreads(runtime: runtime)

    stateMachine.setState(.running)
    logger.info(
      "DSP engine started: %dHz, chunk=%d", .int(currentConfig.devices.samplerate),
      .int(runtime.chunkSize))
  }

  internal func stop(reason: ProcessingStopReason = .none) {
    // Idempotent. Only the first caller drives teardown — concurrent
    // requests (typically the captureLoop's format-change report
    // racing with the actor's `previous.stop(.none)`) just return.
    guard stateMachine.beginStop(reason: reason) else { return }
    guard state != .inactive else { return }

    logger.info("Stopping engine: %s", .string("\(reason)"))
    shared.shouldStop.store(true, ordering: .releasing)

    // Wake the loops out of their semaphore waits so they can
    // observe `shouldStop` and exit cleanly.
    shared.capturedSemaphore.signal()
    shared.processedSemaphore.signal()

    _ = threadsExitGroup.wait(timeout: .now() + 0.5)

    // Drain any chunks left in the lock-free queues before the
    // device handles go away. Prevents stale-chunk pollution if
    // the engine is restarted with a different config.
    shared.capturedQueue.drain()
    shared.processedQueue.drain()

    capture?.close()
    playback?.close()
    processingLoop = nil

    stateMachine.setState(.inactive)
    logger.info("Engine stopped")
  }

  /// Rebuild the processing pipeline against `newConfig` without
  /// touching the audio devices. The caller is responsible for
  /// verifying that `newConfig.devices == currentConfig.devices` —
  /// the `DSPEngine` actor does this comparison and falls back to a
  /// full teardown when they differ.
  internal func reloadConfig(_ newConfig: DSPConfiguration) throws {
    currentConfig = newConfig

    guard state != .inactive else { return }
    let newPipeline = try Pipeline(
      config: currentConfig, processingParams: processingParams,
      explicitChunkSize: chunkSize)
    processingLoop?.setPipeline(newPipeline)
    logger.info("Pipeline rebuilt without audio-device restart")
  }

  // MARK: - Private: runtime construction

  /// Bag of components built in `start()` and handed to each loop.
  /// Bundling them avoids passing eight parameters around and keeps
  /// the loop initialisers concise.
  private struct Runtime {
    let capture: CaptureBackend
    let playback: PlaybackBackend
    let pipeline: Pipeline
    let pipelineScratch: AudioChunk
    let chunkSize: Int
    let pipelineRate: Int
  }

  private func buildRuntime() throws -> Runtime {
    let pipelineRate = currentConfig.devices.samplerate
    let chunkSize = currentConfig.devices.chunksize

    let capture = try createCaptureBackend(
      config: currentConfig.devices.capture,
      sampleRate: pipelineRate, chunkSize: chunkSize)
    let playback = try createPlaybackBackend(
      config: currentConfig.devices.playback,
      sampleRate: pipelineRate, chunkSize: chunkSize)

    let pipeline = try Pipeline(
      config: currentConfig, processingParams: processingParams,
      explicitChunkSize: chunkSize)

    var pipelineScratch = AudioChunk(
      frames: chunkSize, channels: currentConfig.devices.playback.channels)
    pipelineScratch.validFrames = 0

    return Runtime(
      capture: capture, playback: playback, pipeline: pipeline,
      pipelineScratch: pipelineScratch, chunkSize: chunkSize, pipelineRate: pipelineRate
    )
  }

  // MARK: - Private: thread spawn

  private func spawnThreads(runtime: Runtime) {
    let captureLoop = EngineCaptureLoop(
      shared: shared,
      stateMachine: stateMachine,
      capture: runtime.capture,
      playback: runtime.playback,
      processingParams: processingParams,
      chunkSize: runtime.chunkSize,
      channels: currentConfig.devices.capture.channels,
      samplerate: runtime.pipelineRate,
      silenceThresholdDb: currentConfig.devices.silenceThreshold ?? 0,
      silenceTimeoutSeconds: currentConfig.devices.silenceTimeout ?? 0,
      onStop: { [weak self] reason in self?.stop(reason: reason) }
    )

    let processingLoop = EngineProcessingLoop(
      shared: shared,
      stateMachine: stateMachine,
      pipelineRate: runtime.pipelineRate,
      pipeline: runtime.pipeline,
      pipelineScratch: runtime.pipelineScratch,
      onStop: { [weak self] reason in self?.stop(reason: reason) }
    )

    let playbackLoop = EnginePlaybackLoop(
      shared: shared,
      playback: runtime.playback,
      pipelineRate: runtime.pipelineRate,
      chunkSize: runtime.chunkSize,
      onStop: { [weak self] reason in self?.stop(reason: reason) }
    )

    self.processingLoop = processingLoop

    _ = spawnRealtimeThread(
      name: "dsp.capture", body: { captureLoop.run() })
    _ = spawnRealtimeThread(
      name: "dsp.processing", body: { processingLoop.run() })
    _ = spawnRealtimeThread(
      name: "dsp.playback", body: { playbackLoop.run() })
  }

  /// Wrap `Thread` construction so each spawn shares the same QoS,
  /// name pattern, and exit-group bookkeeping.
  private func spawnRealtimeThread(
    name: String, body: @escaping @Sendable () -> Void
  ) -> Thread {
    threadsExitGroup.enter()
    let group = threadsExitGroup
    let thread = Thread {
      defer { group.leave() }
      body()
    }
    thread.qualityOfService = .userInteractive
    thread.name = name
    thread.start()
    return thread
  }
}
