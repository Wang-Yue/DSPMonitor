// Tests for the silence detector that drives the engine into `.paused`
// when the capture signal stays at or below `silenceThreshold` for
// `silenceTimeout` seconds.

import Testing

@testable import DSPAudio

@Suite struct SilenceCounterTests {

  /// Feeds `peaks` in order and returns the detector's verdict for each.
  private func run(_ detector: inout SilenceDetector, _ peaks: [Double]) -> [Bool] {
    peaks.map { detector.isSilent(afterPeakDb: $0, frames: 1024) }
  }

  @Test func DisabledWhenTimeoutZero() {
    var detector = SilenceDetector(
      thresholdDb: -40, timeoutSeconds: 0, samplerate: 48000)
    let verdicts = run(&detector, Array(repeating: -100, count: 10))
    #expect(verdicts.allSatisfy { !$0 })
  }

  @Test func StaysRunningUntilLimitReached() {
    // 1.0 s timeout × 48000 Hz / 1024 chunk ≈ 47 chunks before triggering.
    var detector = SilenceDetector(
      thresholdDb: -40, timeoutSeconds: 1.0, samplerate: 48000)
    let verdicts = run(&detector, Array(repeating: -100, count: 47))
    #expect(verdicts.prefix(46).allSatisfy { !$0 })
    // The chunk that reaches the limit pauses.
    #expect(verdicts.last == true)
  }

  @Test func RecoversWhenSignalReturns() {
    var detector = SilenceDetector(
      thresholdDb: -40, timeoutSeconds: 0.5, samplerate: 48000)
    let verdicts = run(&detector, Array(repeating: -100, count: 60) + [-10, -5])
    #expect(verdicts[59])
    // A loud chunk resumes immediately, and we stay running.
    #expect(!verdicts[60])
    #expect(!verdicts[61])
  }

  @Test func CountsFramesWhateverTheChunkLength() {
    // 0.1 s at 48 kHz is 4800 frames: 5 chunks of 1000, or 19 of 256.
    var long = SilenceDetector(thresholdDb: -40, timeoutSeconds: 0.1, samplerate: 48000)
    let longVerdicts = (0..<5).map { _ in long.isSilent(afterPeakDb: -100, frames: 1000) }
    #expect(longVerdicts == [false, false, false, false, true])
    var short = SilenceDetector(thresholdDb: -40, timeoutSeconds: 0.1, samplerate: 48000)
    let shortVerdicts = (0..<19).map { _ in short.isSilent(afterPeakDb: -100, frames: 256) }
    #expect(shortVerdicts.prefix(18).allSatisfy { !$0 })
    #expect(shortVerdicts.last == true)
  }

  @Test func ThresholdIsExclusive() {
    // Upstream uses `value_range > threshold` to count as non-silent.
    var detector = SilenceDetector(
      thresholdDb: -40, timeoutSeconds: 1.0, samplerate: 48000)
    // Right at the threshold counts as silent.
    let atThreshold = run(&detector, Array(repeating: -40, count: 47))
    #expect(atThreshold.last == true)
    // Strictly above the threshold resets the count.
    let afterReset = run(&detector, [-39.99] + Array(repeating: -40, count: 47))
    #expect(afterReset.dropLast().allSatisfy { !$0 })
    #expect(afterReset.last == true)
  }
}
