// The real-time half of the engine.
//
// `RenderEngine.render(_:)` runs on the device's input IO thread, once per
// IO cycle. It gathers the input channels into a chunk, and for every chunk
// runs silence detection and the pipeline and queues the result for the
// device's output callback. With fixed chunking a chunk is always full
// (cycles are gathered until it is); when following the cycles, every
// cycle is processed at once, cut into pieces no longer than the chunk.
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
    /// The chunk being gathered (with fixed chunking `validFrames` is
    /// always the full chunk).
    var input: AudioChunk
    /// Frames of `input` gathered so far.
    var filled = 0
    var output: AudioChunk
    var silence: SilenceDetector
    /// Whether the last chunk was published to `telemetry`.
    var publishing = false
  }

  private let state: Mutex<State>
  private let handoff = PipelineHandoff()
  private let pendingSilence = Mutex<SilenceDetector?>(nil)
  private let fault = Mutex<PipelineError?>(nil)

  private let output: PlaybackQueue
  let telemetry: Telemetry
  private let shared: SharedState?
  private let processingParams: ProcessingParameters?
  private let chunkSize: Int
  /// Process every cycle at once instead of gathering full chunks.
  private let followsCycles: Bool
  private let channels: Int
  /// Frames in the last IO cycle.
  private let lastCycleFrames = Atomic<Int>(0)

  private let cycleCount = Atomic<Int>(0)
  private let droppedFrames = Atomic<Int>(0)
  private let skippedCycles = Atomic<Int>(0)
  private let paused = Atomic<Bool>(false)

  init(
    pipeline: Pipeline, output: PlaybackQueue, silence: SilenceDetector,
    followsCycles: Bool = false, shared: SharedState? = nil,
    processingParams: ProcessingParameters? = nil
  ) {
    self.followsCycles = followsCycles
    self.shared = shared
    self.processingParams = processingParams
    let chunkSize = pipeline.framesPerChunk
    self.chunkSize = chunkSize
    self.channels = pipeline.inputChannels
    self.output = output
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

  /// Process one input IO cycle.
  func render(_ input: borrowing InputBuffers) {
    cycleCount.wrappingAdd(1, ordering: .relaxed)
    lastCycleFrames.store(input.frames, ordering: .relaxed)
    let done: Void? = state.withLockIfAvailable { state in
      adoptPendingPipeline(&state)
      var offset = 0
      if followsCycles {
        while offset < input.frames {
          let count = min(chunkSize, input.frames - offset)
          state.filled = 0
          state.input.validFrames = count
          gather(input, from: offset, count: count, into: &state)
          offset += count
          processChunk(&state)
        }
        return
      }
      while offset < input.frames {
        let count = min(chunkSize - state.filled, input.frames - offset)
        gather(input, from: offset, count: count, into: &state)
        offset += count
        if state.filled == chunkSize {
          state.filled = 0
          processChunk(&state)
        }
      }
    }
    if done == nil { skippedCycles.wrappingAdd(1, ordering: .relaxed) }
  }

  /// Copy `count` frames starting at `offset` of every tapped channel.
  private func gather(
    _ input: borrowing InputBuffers, from offset: Int, count: Int, into state: inout State
  ) {
    let at = state.filled
    for channel in 0..<channels {
      state.input.withMutableChannel(channel) { destination in
        let found = input.withChannel(channel) { source, stride, lane in
          for i in 0..<count {
            destination[at + i] = PrcFmt(source[(offset + i) * stride + lane])
          }
        }
        if !found {
          for i in 0..<count { destination[at + i] = 0 }
        }
      }
    }
    state.filled += count
  }

  private func processChunk(_ state: inout State) {
    let frames = state.input.validFrames
    let silent = state.silence.isSilent(afterPeakDb: state.input.peakDB(), frames: frames)
    paused.store(silent, ordering: .relaxed)
    output.isPaused = silent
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
      return
    }

    do {
      try state.pipeline.process(input: state.input, into: &state.output)
    } catch {
      _ = fault.withLockIfAvailable { fault in
        if fault == nil { fault = error }
      }
      return
    }
    if publish {
      telemetry.playbackLevels.update(state.output)
      telemetry.playbackHistory.write(state.output)
    }
    if sharing { shared?.publishPlayback(state.output) }
    let dropped = output.ring.write(state.output)
    if dropped > 0 { droppedFrames.wrappingAdd(dropped, ordering: .relaxed) }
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

  /// Frames dropped because the output queue was full, since the last call.
  func takeDroppedFrames() -> Int { droppedFrames.exchange(0, ordering: .relaxed) }

  /// IO cycles skipped because the state was busy, since the last call.
  func takeSkippedCycles() -> Int { skippedCycles.exchange(0, ordering: .relaxed) }
}
