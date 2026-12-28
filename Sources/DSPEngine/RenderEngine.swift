// The real-time half of the engine.
//
// `RenderEngine.render(_:_:)` runs on the device's IO thread, once per IO
// cycle, with that cycle's input and the output buffers it is played from.
// It cuts the cycle into pieces no longer than the chunk, and for each
// converts the input straight into the pipeline's working buffer, runs
// silence detection and the pipeline in place, and converts the result
// straight into the output buffers, so the cycle is played in the call
// that captured it.
// Whatever it does not write (silence, a skipped cycle, a fault) stays
// silent.
//
// Real-time rules on that thread: no allocation, no blocking, no logging,
// no system calls. Every piece of shared state is therefore either atomic
// or behind a `Mutex` that the IO thread only ever *try*-locks
// (`withLockIfAvailable`), so it can never wait for the control side:
//
//   * `state` — the pipeline (which owns the working buffers) and the
//     silence detector. Only the IO thread locks it while the engine runs.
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
    self.telemetry = Telemetry(
      captureChannels: pipeline.inputChannels, playbackChannels: pipeline.outputChannels,
      chunkSize: chunkSize)
    self.state = Mutex(State(pipeline: pipeline, silence: silence))
  }

  // MARK: IO thread

  /// Process one IO cycle and write it into `output` (silent on entry).
  func render(_ input: borrowing InputBuffers, _ output: borrowing OutputBuffers) {
    cycleCount.wrappingAdd(1, ordering: .relaxed)
    lastCycleFrames.store(input.frames, ordering: .relaxed)
    let done: Void? = state.withLockIfAvailable { state in
      adoptPendingPipeline(&state)
      // The telemetry is sized for `chunkSize`; a pipeline swapped in
      // later may take less.
      let piece = min(chunkSize, state.pipeline.framesPerChunk)
      var offset = 0
      while offset < input.frames {
        let count = min(piece, input.frames - offset)
        if processChunk(input, from: offset, count: count, &state) {
          state.pipeline.withOutput { play($0, at: offset, into: output) }
        }
        offset += count
      }
    }
    if done == nil { skippedCycles.wrappingAdd(1, ordering: .relaxed) }
  }

  /// Convert `count` frames starting at `offset` of every tapped channel
  /// into `chunk`.
  private static func gather(
    _ input: borrowing InputBuffers, from offset: Int, count: Int, into chunk: inout AudioChunk
  ) {
    for channel in 0..<chunk.channels {
      chunk.withMutableChannel(channel) { destination in
        let found = input.withChannel(channel) { source, stride, lane in
          for i in 0..<count {
            destination[i] = Sample(source[(offset + i) * stride + lane])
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

  /// Load `count` frames of `input` from `offset` into the pipeline and
  /// process them. Returns whether there is output to play: not while
  /// silent, nor after a fault.
  private func processChunk(
    _ input: borrowing InputBuffers, from offset: Int, count frames: Int, _ state: inout State
  ) -> Bool {
    do throws(PipelineError) {
      try state.pipeline.load(frames: frames) {
        Self.gather(input, from: offset, count: frames, into: &$0)
      }
    } catch {
      report(error)
      return false
    }
    let peak = state.pipeline.withInput { $0.peakDB() }
    let silent = state.silence.isSilent(afterPeakDb: peak, frames: frames)
    paused.store(silent, ordering: .relaxed)
    if let shared, let processingParams { shared.applyFaders(to: processingParams) }
    let sharing = shared?.isTelemetryActive ?? false
    let publish = telemetry.enabled.load(ordering: .relaxed)
    if sharing || publish {
      state.pipeline.withInput { captured in
        if sharing { shared?.publishCapture(captured) }
        if publish {
          telemetry.captureLevels.update(captured)
          telemetry.captureHistory.write(captured)
        }
      }
    }
    if !publish && state.publishing {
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
        shared?.publishPlaybackSilence(frames: frames, channels: state.pipeline.outputChannels)
      }
      return false
    }

    do throws(PipelineError) {
      try state.pipeline.run()
    } catch {
      report(error)
      return false
    }
    if sharing || publish {
      state.pipeline.withOutput { played in
        if publish {
          telemetry.playbackLevels.update(played)
          telemetry.playbackHistory.write(played)
        }
        if sharing { shared?.publishPlayback(played) }
      }
    }
    return true
  }

  /// Keep the first processing error for the control side.
  private func report(_ error: PipelineError) {
    _ = fault.withLockIfAvailable { fault in
      if fault == nil { fault = error }
    }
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
