// Tests for the silence detector that drives the engine into `.paused`
// when the capture signal stays at or below `silenceThreshold` for
// `silenceTimeout` seconds.

import Testing

@testable import DSPAudio

@Suite struct SilenceCounterTests {

  /// Feeds `peaks` in order and returns the detector's verdict for each.
  private func run(_ detector: inout SilenceDetector, _ peaks: [Double]) -> [Bool] {
    peaks.map { detector.isSilent(afterPeakDb: $0) }
  }

  @Test func DisabledWhenTimeoutZero() {
    var detector = SilenceDetector(
      thresholdDb: -40, timeoutSeconds: 0, samplerate: 48000, chunksize: 1024)
    let verdicts = run(&detector, Array(repeating: -100, count: 10))
    #expect(verdicts.allSatisfy { !$0 })
  }

  @Test func StaysRunningUntilLimitReached() {
    // 1.0 s timeout × 48000 Hz / 1024 chunk ≈ 47 chunks before triggering.
    var detector = SilenceDetector(
      thresholdDb: -40, timeoutSeconds: 1.0, samplerate: 48000, chunksize: 1024)
    let verdicts = run(&detector, Array(repeating: -100, count: 47))
    #expect(verdicts.prefix(46).allSatisfy { !$0 })
    // The chunk that reaches the limit pauses.
    #expect(verdicts.last == true)
  }

  @Test func RecoversWhenSignalReturns() {
    var detector = SilenceDetector(
      thresholdDb: -40, timeoutSeconds: 0.5, samplerate: 48000, chunksize: 1024)
    let verdicts = run(&detector, Array(repeating: -100, count: 60) + [-10, -5])
    #expect(verdicts[59])
    // A loud chunk resumes immediately, and we stay running.
    #expect(!verdicts[60])
    #expect(!verdicts[61])
  }

  @Test func ThresholdIsExclusive() {
    // Upstream uses `value_range > threshold` to count as non-silent.
    var detector = SilenceDetector(
      thresholdDb: -40, timeoutSeconds: 1.0, samplerate: 48000, chunksize: 1024)
    // Right at the threshold counts as silent.
    let atThreshold = run(&detector, Array(repeating: -40, count: 47))
    #expect(atThreshold.last == true)
    // Strictly above the threshold resets the count.
    let afterReset = run(&detector, [-39.99] + Array(repeating: -40, count: 47))
    #expect(afterReset.dropLast().allSatisfy { !$0 })
    #expect(afterReset.last == true)
  }
}
