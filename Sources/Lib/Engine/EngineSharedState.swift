// The stop flag shared by the engine controller and its audio thread.
import Synchronization

/// The atomic lets `stop()` request shutdown while the audio thread is
/// waiting for capture data or processing a chunk.
final class EngineSharedState: Sendable {
  /// Written once per engine run; the audio thread polls between chunks.
  let shouldStop = Atomic<Bool>(false)
}
