// The real-time half of the engine.
//
// `RenderEngine.render(_:)` runs on the device's input IO thread, once per
// IO cycle. It gathers the input channels into a chunk, and for every full
// chunk runs silence detection and the pipeline and queues the result for
// the device's output callback.
//
// Real-time rules on that thread: no allocation, no blocking, no logging,
// no system calls. Every piece of shared state is therefore either atomic
// or behind a `Mutex` that the IO thread only ever *try*-locks
// (`withLockIfAvailable`), so it can never wait for the control side:
//
//   * `state` — the pipeline and working buffers. Only the IO thread locks
//     it while the engine runs.
//   * `pending` / `retired` — single-slot mailboxes for hot-swapping the
//     pipeline (`pendingSilence` travels with a pipeline built for a new
//     sample rate). The control side holds them only to move a value in or
//     out, and the old pipeline is freed on the control side.
//   * `fault` — the first processing error, for the control side to report.
//   * `telemetry` — levels and sample history for the UI, atomic cells the
//     IO thread only stores into.

import DSPAudio
import DSPBackend
import DSPPipeline
import Synchronization

/// What the IO thread publishes about the signal, for the UI.
final class Telemetry: Sendable {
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
    /// The chunk being gathered (`validFrames` is always the full chunk).
    var input: AudioChunk
    /// Frames of `input` gathered so far.
    var filled = 0
    var output: AudioChunk
    var silence: SilenceDetector
  }

  private let state: Mutex<State>
  private let pending = Mutex<Pipeline?>(nil)
  private let pendingSilence = Mutex<SilenceDetector?>(nil)
  private let retired = Mutex<Pipeline?>(nil)
  private let fault = Mutex<PipelineError?>(nil)

  private let output: PlaybackQueue
  let telemetry: Telemetry
  private let chunkSize: Int
  private let channels: Int

  private let cycleCount = Atomic<Int>(0)
  private let droppedFrames = Atomic<Int>(0)
  private let skippedCycles = Atomic<Int>(0)
  private let paused = Atomic<Bool>(false)

  init(pipeline: Pipeline, output: PlaybackQueue, silence: SilenceDetector) {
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
    let done: Void? = state.withLockIfAvailable { state in
      adoptPendingPipeline(&state)
      var offset = 0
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
    let silent = state.silence.isSilent(afterPeakDb: state.input.peakDB())
    paused.store(silent, ordering: .relaxed)
    output.isPaused = silent
    telemetry.captureLevels.update(state.input)
    telemetry.captureHistory.write(state.input)
    if silent {
      telemetry.playbackLevels.clear()
      telemetry.playbackHistory.writeSilence(frames: chunkSize)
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
    telemetry.playbackLevels.update(state.output)
    telemetry.playbackHistory.write(state.output)
    let dropped = output.ring.write(state.output)
    if dropped > 0 { droppedFrames.wrappingAdd(dropped, ordering: .relaxed) }
  }

  /// Swap in a pending pipeline, parking the old one in `retired` so it is
  /// freed on the control side. A pipeline marked `inheritsState` first
  /// takes over the running pipeline's filter state. Skipped (until the
  /// next cycle) if the previous retiree has not been collected yet.
  private func adoptPendingPipeline(_ state: inout State) {
    _ = retired.withLockIfAvailable { retired in
      guard retired == nil else { return }
      _ = pending.withLockIfAvailable { pending in
        guard var next = pending.take() else { return }
        // Hand the filter state over now, while it is current: the old
        // pipeline ran right up to this cycle.
        if next.inheritsState { next.adoptState(from: state.pipeline) }
        swap(&next, &state.pipeline)
        // Set before the pipeline was queued, so it is here now if it was
        // sent with it.
        _ = pendingSilence.withLockIfAvailable { silence in
          if let detector = silence.take() { state.silence = detector }
        }
        retired = consume next
      }
    }
  }

  // MARK: Control side

  /// Queue `pipeline` to replace the running one at the next IO cycle,
  /// along with a new silence detector if the sample rate changed.
  func install(_ pipeline: sending Pipeline, silence: SilenceDetector? = nil) {
    if let silence { pendingSilence.withLock { $0 = silence } }
    let replaced = pending.withLock { pending in
      let replaced = pending.take()
      pending = pipeline
      return replaced
    }
    _ = consume replaced
  }

  /// Free a pipeline the IO thread has swapped out, if any.
  func collectRetired() {
    let old = retired.withLock { $0.take() }
    _ = consume old
  }

  /// The first processing error since the last call.
  func takeFault() -> PipelineError? {
    fault.withLock { $0.take() }
  }

  /// IO cycles seen so far (the stall watchdog's heartbeat).
  var cycles: Int { cycleCount.load(ordering: .relaxed) }

  /// Whether the last chunk was judged silent (output paused).
  var isPaused: Bool { paused.load(ordering: .relaxed) }

  /// Frames dropped because the output queue was full, since the last call.
  func takeDroppedFrames() -> Int { droppedFrames.exchange(0, ordering: .relaxed) }

  /// IO cycles skipped because the state was busy, since the last call.
  func takeSkippedCycles() -> Int { skippedCycles.exchange(0, ordering: .relaxed) }
}
