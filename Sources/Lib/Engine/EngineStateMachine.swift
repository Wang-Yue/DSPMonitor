// Engine state machine + stop-reason publication.
//
// Concurrency model
// -----------------
//   * `state` is an `Atomic<UInt8>` holding the raw byte encoding of
//     `ProcessingState`. Every read uses acquire ordering; every
//     write uses release ordering.
//   * `stopReason` is published using the *release-store on `state`
//     to `.inactive`* as the synchronisation edge. A reader that
//     acquire-loads `state` and observes `.inactive` is guaranteed
//     by release-acquire ordering to see the writer's prior
//     `_stopReason` assignment. Readers that have not yet observed
//     `.inactive` may see a stale (or `nil`) reason — that's fine,
//     the public API only treats `stopReason` as meaningful once
//     the engine has settled.
//   * `beginStop(reason:)` atomically requests stop and elects one
//     teardown owner. The audio thread polls the same stop flag.

import DSPConfig
import Synchronization

final class EngineStateMachine: @unchecked Sendable {
  private let stateRaw: Atomic<UInt8> = Atomic(ProcessingState.inactive.rawByte)
  private let stopRequested = Atomic<Bool>(false)
  /// See class-level note for the publication discipline.
  private var _stopReason: ProcessingStopReason?

  /// Current state. Acquire-load; pairs with `setState`'s release-store.
  var state: ProcessingState {
    ProcessingState(rawByte: stateRaw.load(ordering: .acquiring))
  }

  /// Set the engine state. Release-store; pairs with the
  /// acquire-load in `state`. The release on a transition to
  /// `.inactive` is also what publishes `_stopReason` to readers.
  func setState(_ newValue: ProcessingState) {
    stateRaw.store(newValue.rawByte, ordering: .releasing)
  }

  /// Stop reason set by the most recent `beginStop` winner. Only
  /// guaranteed visible to readers that have observed
  /// `state == .inactive` via acquire-load.
  var stopReason: ProcessingStopReason? { _stopReason }

  var shouldStop: Bool { stopRequested.load(ordering: .acquiring) }

  func resetStopRequest() {
    _stopReason = nil
    stopRequested.store(false, ordering: .releasing)
  }

  /// The first caller requests stop and owns teardown. Later callers
  /// return; the audio thread observes the same request via `shouldStop`.
  func beginStop(reason: ProcessingStopReason) -> Bool {
    let result = stopRequested.compareExchange(
      expected: false, desired: true,
      ordering: .acquiringAndReleasing
    )
    guard result.exchanged else { return false }
    _stopReason = reason
    return true
  }

}
