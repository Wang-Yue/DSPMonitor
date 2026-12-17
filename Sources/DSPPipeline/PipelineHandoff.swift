// Hot-swapping a running pipeline without blocking the audio thread.
//
// The control side builds a pipeline and `install`s it; the audio thread
// `adopt`s it at the start of its next cycle and parks the one it replaced,
// which the control side frees with `collectRetired()`. Both slots are
// single-value mailboxes the audio thread only ever try-locks, so it never
// waits for the control side and never frees memory.

import Synchronization

public final class PipelineHandoff: Sendable {
  private let pending = Mutex<Pipeline?>(nil)
  private let retired = Mutex<Pipeline?>(nil)

  public init() {}

  // MARK: Control side

  /// Queue `pipeline` to replace the running one at the next cycle. A
  /// pipeline still waiting from an earlier call is dropped.
  public func install(_ pipeline: sending Pipeline) {
    let replaced = pending.withLock { pending in
      let replaced = pending.take()
      pending = pipeline
      return replaced
    }
    _ = consume replaced
  }

  /// Free a pipeline the audio thread has swapped out, if any.
  public func collectRetired() {
    let old = retired.withLock { $0.take() }
    _ = consume old
  }

  // MARK: Audio thread

  /// Swap a pending pipeline in for `running`, parking the old one for the
  /// control side to free. A pipeline marked `inheritsState` first takes
  /// over the running pipeline's filter state. Returns whether it swapped;
  /// it does not when nothing is pending, when either mailbox is busy, or
  /// when the previous retiree has not been collected yet (it tries again
  /// next cycle).
  public func adopt(into running: inout Pipeline) -> Bool {
    let swapped: Bool? = retired.withLockIfAvailable { retired in
      guard retired == nil else { return false }
      let next: Pipeline?? = pending.withLockIfAvailable { $0.take() }
      guard case var next?? = consume next else { return false }
      // Hand the filter state over now, while it is current: the old
      // pipeline ran right up to this cycle.
      if next.inheritsState { next.adoptState(from: running) }
      swap(&next, &running)
      retired = consume next
      return true
    }
    return swapped ?? false
  }
}
