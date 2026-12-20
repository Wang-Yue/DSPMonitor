// The real-time half of the engine.
//
// `RenderEngine.render(_:_:)` runs on the device's IO thread, once per IO
// cycle, with that cycle's input and the output buffers it is played from.
// It cuts the cycle into pieces no longer than the chunk, and for each runs
// silence detection and the pipeline and writes the result straight into
// the output buffers, so the cycle is played in the call that captured it.
// Whatever it does not write (silence, a skipped cycle, a fault) stays
// silent.
//
// Real-time rules on that thread: no allocation, no blocking, no logging,
// no system calls. Every piece of shared state is therefore either atomic
// or behind a `Mutex` that the IO thread only ever *try*-locks
// (`withLockIfAvailable`), so it can never wait for the control side:
//
//   * `state` — the pipeline and working buffers. Only the IO thread locks
//     it while the engine runs.
//   * `handoff` — hot-swaps the pipeline (see `PipelineHandoff`);
//     `pendingSilence` travels with a pipeline built for a new sample rate.
//     The old pipeline is freed on the control side.
//   * `fault` — the first processing error, for the control side to report.
//   * `telemetry` — levels and sample history for the UI, atomic cells the
//     IO thread only stores into. Off unless a UI asks for it: measuring
//     every chunk costs CPU that a headless host has no use for.
//   * `shared` — the block a control app talks through (headless hosts
//     only): faders are read from it every chunk, and the signal is
//     published into it while an app is watching.

import DSPAudio
import DSPBackend
import DSPPipeline
import DSPShared
import Synchronization

/// What the IO thread publishes about the signal, for the UI.
final class Telemetry: Sendable {
  /// Whether the IO thread measures and records the signal. While off the
  /// levels read as silence and the history stops advancing.
  let enabled = Atomic<Bool>(false)
  let captureLevels: SignalLevels
  let playbackLevels: SignalLevels
  let captureHistory: HistoryRing
  let playbackHistory: HistoryRing

  init(captureChannels: Int, playbackChannels: Int, chunkSize: Int) {
    captureLevels = SignalLevels(channels: captureChannels)
    playbackLevels = SignalLevels(channels: playbackChannels)
    captureHistory = HistoryRing(channels: captureChannels, maxWriteFrames: chunkSize)
    playbackHistory = HistoryRing(channels: playbackChannels, maxWriteFrames: chunkSize)
  }
}

final class RenderEngine: Sendable {
  private struct State: Sendable {
    var pipeline: Pipeline
    /// The piece of the cycle being processed.
    var input: AudioChunk
    var output: AudioChunk
    var silence: SilenceDetector
    /// Whether the last chunk was published to `telemetry`.
    var publishing = false
  }

  private let state: Mutex<State>
  private let handoff = PipelineHandoff()
  private let pendingSilence = Mutex<SilenceDetector?>(nil)
  private let fault = Mutex<PipelineError?>(nil)

  let telemetry: Telemetry
  private let shared: SharedState?
  private let processingParams: ProcessingParameters?
  private let chunkSize: Int
  private let channels: Int
  /// Frames in the last IO cycle.
  private let lastCycleFrames = Atomic<Int>(0)

  private let cycleCount = Atomic<Int>(0)
  private let skippedCycles = Atomic<Int>(0)
  private let paused = Atomic<Bool>(false)

  init(
    pipeline: Pipeline, silence: SilenceDetector, shared: SharedState? = nil,
    processingParams: ProcessingParameters? = nil
  ) {
    self.shared = shared
    self.processingParams = processingParams
    let chunkSize = pipeline.framesPerChunk
    self.chunkSize = chunkSize
    self.channels = pipeline.inputChannels
    self.telemetry = Telemetry(
      captureChannels: pipeline.inputChannels, playbackChannels: pipeline.outputChannels,
      chunkSize: chunkSize)
    self.state = Mutex(
      State(
        pipeline: pipeline,
        input: AudioChunk(frames: chunkSize, channels: pipeline.inputChannels),
        output: AudioChunk(frames: chunkSize, channels: pipeline.outputChannels),
        silence: silence))
  }

  // MARK: IO thread

  /// Process one IO cycle and write it into `output` (silent on entry).
  func render(_ input: borrowing InputBuffers, _ output: borrowing OutputBuffers) {
    cycleCount.wrappingAdd(1, ordering: .relaxed)
    lastCycleFrames.store(input.frames, ordering: .relaxed)
    let done: Void? = state.withLockIfAvailable { state in
      adoptPendingPipeline(&state)
      var offset = 0
      while offset < input.frames {
        let count = min(chunkSize, input.frames - offset)
        state.input.validFrames = count
        gather(input, from: offset, count: count, into: &state)
        if processChunk(&state) { play(state.output, at: offset, into: output) }
        offset += count
      }
    }
    if done == nil { skippedCycles.wrappingAdd(1, ordering: .relaxed) }
  }

  /// Copy `count` frames starting at `offset` of every tapped channel.
  private func gather(
    _ input: borrowing InputBuffers, from offset: Int, count: Int, into state: inout State
  ) {
    for channel in 0..<channels {
      state.input.withMutableChannel(channel) { destination in
        let found = input.withChannel(channel) { source, stride, lane in
          for i in 0..<count {
            destination[i] = PrcFmt(source[(offset + i) * stride + lane])
          }
        }
        if !found {
          for i in 0..<count { destination[i] = 0 }
        }
      }
    }
  }

  /// Write the valid frames of `chunk` into `output` from frame `offset`.
  /// Frames past the output's end are not played.
  private func play(_ chunk: borrowing AudioChunk, at offset: Int, into output: borrowing OutputBuffers) {
    let count = min(chunk.validFrames, output.frames - offset)
    guard count > 0 else { return }
    for channel in 0..<chunk.channels {
      output.withChannel(channel) { destination, stride, lane in
        chunk.withChannel(channel) { samples in
          for i in 0..<count {
            destination[(offset + i) * stride + lane] = Float(samples[i])
          }
        }
      }
    }
  }

  /// Process `state.input` into `state.output`. Returns whether there is
  /// output to play: not while silent, nor after a fault.
  private func processChunk(_ state: inout State) -> Bool {
    let frames = state.input.validFrames
    let silent = state.silence.isSilent(afterPeakDb: state.input.peakDB(), frames: frames)
    paused.store(silent, ordering: .relaxed)
    if let shared, let processingParams { shared.applyFaders(to: processingParams) }
    let sharing = shared?.isTelemetryActive ?? false
    if sharing { shared?.publishCapture(state.input) }
    let publish = telemetry.enabled.load(ordering: .relaxed)
    if publish {
      telemetry.captureLevels.update(state.input)
      telemetry.captureHistory.write(state.input)
    } else if state.publishing {
      // Just switched off: leave the meters at silence, not the last chunk.
      telemetry.captureLevels.clear()
      telemetry.playbackLevels.clear()
    }
    state.publishing = publish
    if silent {
      if publish {
        telemetry.playbackLevels.clear()
        telemetry.playbackHistory.writeSilence(frames: frames)
      }
      if sharing {
        shared?.publishPlaybackSilence(frames: frames, channels: state.output.channels)
      }
      return false
    }

    do {
      try state.pipeline.process(input: state.input, into: &state.output)
    } catch {
      _ = fault.withLockIfAvailable { fault in
        if fault == nil { fault = error }
      }
      return false
    }
    if publish {
      telemetry.playbackLevels.update(state.output)
      telemetry.playbackHistory.write(state.output)
    }
    if sharing { shared?.publishPlayback(state.output) }
    return true
  }

  /// Swap in a pending pipeline (see `PipelineHandoff.adopt`) along with
  /// the silence detector sent with it, if any.
  private func adoptPendingPipeline(_ state: inout State) {
    guard handoff.adopt(into: &state.pipeline) else { return }
    // Set before the pipeline was queued, so it is here now if it was sent
    // with it.
    _ = pendingSilence.withLockIfAvailable { silence in
      if let detector = silence.take() { state.silence = detector }
    }
  }

  // MARK: Control side

  /// Queue `pipeline` to replace the running one at the next IO cycle,
  /// along with a new silence detector if the sample rate changed.
  func install(_ pipeline: sending Pipeline, silence: SilenceDetector? = nil) {
    if let silence { pendingSilence.withLock { $0 = silence } }
    handoff.install(pipeline)
  }

  /// Free a pipeline the IO thread has swapped out, if any.
  func collectRetired() { handoff.collectRetired() }

  /// The first processing error since the last call.
  func takeFault() -> PipelineError? {
    fault.withLock { $0.take() }
  }

  /// Frames in the last IO cycle (0 before the first).
  var cycleFrames: Int { lastCycleFrames.load(ordering: .relaxed) }

  /// IO cycles seen so far (the stall watchdog's heartbeat).
  var cycles: Int { cycleCount.load(ordering: .relaxed) }

  /// Whether the last chunk was judged silent (output paused).
  var isPaused: Bool { paused.load(ordering: .relaxed) }

  /// IO cycles skipped because the state was busy, since the last call.
  func takeSkippedCycles() -> Int { skippedCycles.exchange(0, ordering: .relaxed) }
}
