// The shared block a control app uses to set faders and watch the engine.

import CDSPShared
import Foundation
import Testing

@testable import DSPAudio
@testable import DSPBackend
@testable import DSPConfig
@testable import DSPEngine
@testable import DSPPipeline
@testable import DSPShared
@testable import DSPWindowsAPO

private func chunk(_ values: [[PrcFmt]]) -> AudioChunk {
  var chunk = AudioChunk(frames: values[0].count, channels: values.count)
  for (ch, samples) in values.enumerated() {
    chunk.withMutableChannel(ch) { out in
      for (i, x) in samples.enumerated() { out[i] = x }
    }
  }
  return chunk
}

@Suite struct SharedStateTests {
  @Test func appliesTheAppsFaders() {
    let shared = SharedState.inMemory()
    let params = ProcessingParameters()
    var levels = shared.faders()
    #expect(levels.count == Fader.allCases.count)
    #expect(levels.allSatisfy { $0 == SharedState.FaderLevel() })
    levels[0] = .init(volume: -12, mute: false)
    levels[2] = .init(volume: -3.5, mute: true)
    shared.setFaders(levels)
    shared.applyFaders(to: params)
    #expect(params.targetVolume == -12)
    #expect(!params.isMuted)
    #expect(params.fader(.aux2).targetVolume == -3.5)
    #expect(params.fader(.aux2).isMuted)
    #expect(params.fader(.aux1).targetVolume == 0)
  }

  @Test func publishesLevelsAndHistory() {
    let shared = SharedState.inMemory()
    shared.publishCapture(chunk([[0.5, -0.5, 0.25, 0], [1, 1, 1, 1]]))
    #expect(shared.history(capture: true, channel: 0, count: 8) == [0.5, -0.5, 0.25, 0])
    #expect(shared.peak(capture: true, channel: 0) == 0.5)
    #expect(shared.peak(capture: true, channel: 1) == 1)
    shared.publishCapture(chunk([[0.125, 0.125], [0, 0]]))
    #expect(shared.history(capture: true, channel: 0, count: 3) == [0, 0.125, 0.125])
    #expect(shared.history(capture: false, channel: 0, count: 3).isEmpty)

    shared.publishPlaybackSilence(frames: 5, channels: 2)
    #expect(shared.history(capture: false, channel: 1, count: 8) == [0, 0, 0, 0, 0])
  }

  @Test func historyWrapsAroundItsCapacity() {
    let shared = SharedState.inMemory()
    let frames = Int(DSPM_HISTORY_FRAMES)
    for block in 0..<3 {
      shared.publishPlayback(chunk([[PrcFmt](repeating: PrcFmt(block), count: frames / 2 + 7)]))
    }
    let latest = shared.history(capture: false, channel: 0, count: 10)
    #expect(latest == [Float](repeating: 2, count: 10))
  }

  @Test func telemetryFollowsTheViewerHeartbeat() {
    let shared = SharedState.inMemory()
    _ = shared.housekeep()
    #expect(!shared.isTelemetryActive)
    shared.beatViewer()
    _ = shared.housekeep()
    #expect(shared.isTelemetryActive)
    for _ in 1..<SharedState.viewerTimeoutTicks { _ = shared.housekeep() }
    #expect(shared.isTelemetryActive)
    _ = shared.housekeep()
    #expect(!shared.isTelemetryActive)
    #expect(shared.engineHeartbeat == UInt32(SharedState.viewerTimeoutTicks + 2))
  }

  @Test func savesFadersOnceTheyHaveSettled() {
    let shared = SharedState.inMemory()
    #expect(shared.housekeep() == nil)
    shared.setFaders([.init(volume: -20, mute: false)])
    shared.markFadersChanged()
    // Changed during the last tick: wait for one more.
    #expect(shared.housekeep() == nil)
    let saved = shared.housekeep()
    #expect(saved?.first == .init(volume: -20, mute: false))
    #expect(shared.housekeep() == nil)
  }

  @Test func savedFadersRoundTrip() throws {
    let path = FileManager.default.temporaryDirectory
      .appendingPathComponent("faders-\(UUID().uuidString).json").path
    defer { try? FileManager.default.removeItem(atPath: path) }
    #expect(SavedFaders.load(from: path) == nil)
    let faders: [SharedState.FaderLevel] = [.init(volume: -6, mute: true), .init()]
    try SavedFaders.save(faders, to: path)
    #expect(SavedFaders.load(from: path) == faders)
  }

  @Test func reportsStatusAndConfigText() {
    let shared = SharedState.inMemory()
    shared.publish(
      .init(
        state: .running, format: StreamFormat(sampleRate: 96000, channels: 2), chunkSize: 512,
        device: "USB DAC"))
    #expect(shared.sampleRate == 96000)
    #expect(shared.channels == 2)
    #expect(shared.chunkSize == 512)
    #expect(ControlLink(shared).chunkSize == 512)
    #expect(shared.readText(.device) == "USB DAC")
    shared.reportConfig(applied: false, message: "Unknown filter \"eq\"")
    #expect(shared.configGeneration == 1)
    #expect(!shared.configApplied)
    #expect(shared.readText(.device) == "USB DAC")
    #expect(shared.readText(.message) == "Unknown filter \"eq\"")
    shared.reportConfig(applied: true, message: String(repeating: "x", count: 5000))
    #expect(shared.configApplied)
    #expect(shared.readText(.message).count == Int(DSPM_TEXT_BYTES) - 1)
  }

  @Test func publishesTheConfigPathAndDevices() {
    let shared = SharedState.inMemory()
    shared.publishConfigPath("/home/me/.config/dspmonitor/config.json")
    shared.publishDevices([
      (name: "alsa_output.usb", description: "USB DAC"),
      (name: "hdmi", description: "HDMI\tOut"),
    ])
    #expect(shared.readText(.configPath) == "/home/me/.config/dspmonitor/config.json")
    #expect(shared.readText(.devices) == "USB DAC\talsa_output.usb\nHDMI Out\thdmi\n")
  }

  @Test func renderEngineUsesTheBlock() throws {
    let shared = SharedState.inMemory()
    let params = ProcessingParameters()
    let frames = 64
    let pipeline = try Pipeline(
      config: DSPConfiguration(device: DeviceSettings(chunksize: frames)),
      format: StreamFormat(sampleRate: 48000, channels: 1), processingParams: params)
    let engine = RenderEngine(
      pipeline: pipeline, output: PlaybackQueue(channels: 1, chunkSize: frames),
      silence: SilenceDetector(thresholdDb: -200, timeoutSeconds: 0, samplerate: 48000),
      shared: shared, processingParams: params)
    shared.setFaders([.init(volume: -10, mute: false)])
    shared.beatViewer()
    _ = shared.housekeep()

    let samples = [Float](repeating: 0.5, count: frames)
    samples.withUnsafeBytes { bytes in
      let input = unsafe InputBuffers(frames: frames, context: bytes.baseAddress!) {
        context, _, channel, body in
        guard channel == 0 else { return false }
        let span = unsafe Span(_unsafeStart: context.assumingMemoryBound(to: Float.self), count: frames)
        body(span, 1, 0)
        return true
      }
      engine.render(input)
    }
    #expect(params.targetVolume == -10)
    #expect(shared.history(capture: true, channel: 0, count: frames).count == frames)
    #expect(shared.peak(capture: true, channel: 0) == 0.5)
    #expect(shared.history(capture: false, channel: 0, count: frames).count == frames)
  }

  @Test func apoProcessorsShareOnePublisher() throws {
    let shared = SharedState.inMemory()
    shared.beatViewer()
    _ = shared.housekeep()
    let format = StreamFormat(sampleRate: 48000, channels: 2)
    let first = try APOProcessor(format: format, maxFrames: 4, shared: shared)
    let second = try APOProcessor(format: format, maxFrames: 4, shared: shared)
    var a: [Float] = [0.5, 0.5, 0.5, 0.5]
    var b: [Float] = [0.25, 0.25, 0.25, 0.25]
    var spanA = a.mutableSpan
    var spanB = b.mutableSpan
    #expect(first.process(&spanA, frames: 2, silent: false))
    #expect(second.process(&spanB, frames: 2, silent: false))
    // Only the first one publishes.
    #expect(shared.history(capture: true, channel: 0, count: 8) == [0.5, 0.5])
    #expect(first.isPublishing)
    #expect(!second.isPublishing)
  }

  @Test func apoProcessorAppliesFaders() throws {
    let shared = SharedState.inMemory()
    shared.setFaders([.init(volume: 0, mute: true)])
    let processor = try APOProcessor(
      format: StreamFormat(sampleRate: 48000, channels: 1), maxFrames: 4800, shared: shared)
    // Muting ramps down; after a few calls the output is silent.
    var samples = [Float](repeating: 1, count: 4800)
    for _ in 0..<10 {
      for i in samples.indices { samples[i] = 1 }
      var span = samples.mutableSpan
      #expect(processor.process(&span, frames: 4800, silent: false))
    }
    #expect(samples.allSatisfy { abs($0) < 1e-6 })
  }

  #if !os(Windows)
    @Test func mapsANamedBlock() throws {
      // A block of its own, so a running daemon's is left alone.
      let name = "/dspmtest-\(getpid())"
      defer { dspm_remove(name) }
      let engine = try SharedState.create(
        restoring: [.init(volume: -7, mute: false)], name: name)
      #expect(engine.faders().first?.volume == -7)
      engine.reportConfig(applied: true, message: "mapped")
      var error = [CChar](repeating: 0, count: 256)
      let app = try #require(unsafe dspm_map(name, 0, nil, &error, error.count))
      defer { unsafe dspm_unmap(app) }
      // Mapping it again as the engine keeps its faders.
      let again = try SharedState.create(restoring: [.init(volume: -1, mute: true)], name: name)
      #expect(again.faders().first?.volume == -7)
      #expect(unsafe app.pointee.magic == DSPM_SHARED_MAGIC)
      #expect(unsafe dspm_load32(&app.pointee.config_generation) == engine.configGeneration)
      #expect(SharedState.enginePID(name: name) == UInt32(getpid()))
      #expect(SharedState.enginePID(name: "/dspmtest-missing-\(getpid())") == nil)
    }
  #endif

  @Test func namesEachInstancesBlock() throws {
    let defaultName = try #require(SharedState.blockName(instance: nil))
    #expect(SharedState.blockName(instance: "") == defaultName)
    let guid = "{7ed6be58-6e80-472d-b066-3fc2368daf16}"
    #if os(Windows)
      #expect(defaultName == "Global\\DSPMonitor")
      #expect(SharedState.blockName(instance: guid) == "Global\\DSPMonitor-\(guid)")
    #else
      #expect(defaultName == "/dspmonitor-\(getuid())")
      #expect(SharedState.blockName(instance: "headphones") == "/dspmonitor-\(getuid())-headphones")
      #expect(SharedState.blockName(instance: guid) == "/dspmonitor-\(getuid())-\(guid)")
    #endif
    for bad in ["../x", "a/b", ".hidden", "with space", "back\\slash", String(repeating: "a", count: 65)] {
      #expect(!SharedState.isValidInstance(bad))
      #expect(SharedState.blockName(instance: bad) == nil)
    }
    #expect(SharedState.isValidInstance(String(repeating: "a", count: SharedState.instanceMaxLength)))
    #expect(SharedState.isValidInstance("usb-dac_2.0"))
  }

  @Test func savesFadersIntoANewDirectory() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("devices-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("hp.faders.json").path
    let faders: [SharedState.FaderLevel] = [.init(volume: -3, mute: false)]
    try SavedFaders.save(faders, to: path, creatingDirectory: true)
    #expect(SavedFaders.load(from: path) == faders)
  }
}

/// The engine's recent log lines, which control apps show.
@Suite struct SharedLogTests {
  @Test func readsLinesInOrderFromWhereItLeftOff() {
    let shared = SharedState.inMemory()
    #expect(shared.logLines(from: 0).lines.isEmpty)
    shared.appendLog(level: .info, time: 1000, text: "apo: one")
    shared.appendLog(level: .warn, time: 2000, text: "apo: two")
    let first = shared.logLines(from: 0)
    #expect(
      first.lines == [
        .init(level: .info, time: 1000, text: "apo: one"), .init(level: .warn, time: 2000, text: "apo: two"),
      ])
    #expect(first.next == 2)
    shared.appendLog(level: .error, time: 3000, text: "dsp.daemon: three")
    shared.appendLog(level: .off, time: 4000, text: "never")
    let second = shared.logLines(from: first.next)
    #expect(second.lines == [.init(level: .error, time: 3000, text: "dsp.daemon: three")])
    #expect(second.next == 3)
  }

  @Test func keepsTheLatestLines() {
    let shared = SharedState.inMemory()
    let total = Int(DSPM_LOG_LINES) + 10
    for i in 0..<total { shared.appendLog(level: .debug, time: UInt64(i), text: "line \(i)") }
    let read = shared.logLines(from: 0)
    #expect(read.lines.count == Int(DSPM_LOG_LINES))
    #expect(read.lines.first?.text == "line 10")
    #expect(read.lines.last?.text == "line \(total - 1)")
    #expect(read.next == UInt32(total))
  }

  @Test func cutsLongLinesOnACharacterBoundary() {
    let shared = SharedState.inMemory()
    // Three bytes each: no whole number of them fills the line.
    let long = String(repeating: "音", count: 400)
    shared.appendLog(level: .info, time: 0, text: long)
    let text = shared.logLines(from: 0).lines.first?.text ?? ""
    #expect(text.utf8.count <= Int(DSPM_LOG_BYTES) - 1)
    #expect(text.utf8.count > Int(DSPM_LOG_BYTES) - 4)
    #expect(text.allSatisfy { $0 == "音" })
  }

  @Test func skipsALineStillBeingWritten() {
    let shared = SharedState.inMemory()
    shared.appendLog(level: .info, time: 0, text: "done")
    // A writer that claimed the next line and has not finished it.
    _ = unsafe dspm_add32(&shared.block.pointee.log_count, 1)
    let read = shared.logLines(from: 0)
    #expect(read.lines.map(\.text) == ["done"])
    #expect(read.next == 1)
  }
}
