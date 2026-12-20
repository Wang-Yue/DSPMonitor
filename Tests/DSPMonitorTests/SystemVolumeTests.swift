// The main fader following the device's system volume: the sync rules, the
// bypassed gain, the configuration flag, and the engine end to end with a
// fake device.

import Foundation
import Synchronization
import Testing

@testable import DSPAudio
@testable import DSPBackend
@testable import DSPConfig
@testable import DSPEngine
@testable import DSPFilters
@testable import DSPShared

private func level(_ db: Double, muted: Bool = false) -> SystemVolume {
  SystemVolume(volume: db, muted: muted)
}

@Suite struct SystemVolumeLevelTests {
  @Test func silenceShowsAsTheFloor() {
    #expect(level(-.infinity).asFader == level(SystemVolume.floor))
    #expect(level(.nan, muted: true).asFader == level(SystemVolume.floor, muted: true))
    #expect(level(-20).asFader == level(-20))
  }

  @Test func floatRoundingIsTheSameLevel() {
    #expect(level(Double(Float(-17.123456789))).matches(level(-17.123456789)))
    #expect(!level(-17).matches(level(-17.2)))
    #expect(!level(-17).matches(level(-17, muted: true)))
  }
}

@Suite struct SystemAppliedFaderTests {
  @Test func appliedBySystemPublishesTheLevelButKeepsUnity() {
    let params = ProcessingParameters()
    params.targetVolume = -20
    params.isMuted = true
    params.fader(.main).isAppliedBySystem = true
    var filter = VolumeFilter(processingParameters: params)
    var samples = [PrcFmt](repeating: 1, count: 64)
    var span = samples.mutableSpan
    filter.process(&span)
    #expect(samples.allSatisfy { $0 == 1 })
    #expect(params.currentVolume == -20)

    // Back to applying it here: ramps down to the muted gain.
    params.fader(.main).isAppliedBySystem = false
    params.isMuted = false
    var more = [PrcFmt](repeating: 1, count: 64)
    var moreSpan = more.mutableSpan
    filter.process(&moreSpan)
    #expect(abs(more[63] - PrcFmt.fromDB(-20)) < 1e-9)
  }
}

@Suite struct SystemVolumeConfigTests {
  @Test func flagRoundTripsAndDefaultsOff() throws {
    let config = try JSONDecoder().decode(
      DeviceSettings.self, from: Data(#"{"follow_system_volume": true}"#.utf8))
    #expect(config.followsSystemVolume)
    #expect(try JSONDecoder().decode(DeviceSettings.self, from: Data("{}".utf8)).followsSystemVolume == false)
    let again = try JSONDecoder().decode(DeviceSettings.self, from: JSONEncoder().encode(config))
    #expect(again == config)
  }

  @Test func togglingTheLinkDoesNotRestartTheDevice() {
    let off = DSPConfiguration()
    var on = DSPConfiguration()
    on.device.followSystemVolume = true
    #expect(ConfigChange.between(off, on) == .none)
    on.device.chunksize = 512
    #expect(ConfigChange.between(off, on) == .device)
  }
}

// MARK: - Engine

private final class FakeVolumeStream: AudioStream, @unchecked Sendable {
  let format: StreamFormat
  let volume: Mutex<SystemVolume?>
  let onEvent: @Sendable () -> Void

  init(format: StreamFormat, volume: SystemVolume?, onEvent: @escaping @Sendable () -> Void) {
    self.format = format
    self.volume = Mutex(volume)
    self.onEvent = onEvent
  }

  var formatChange: StreamFormat? { nil }
  var isAlive: Bool { true }
  var isIdle: Bool { true }
  func start() throws(BackendError) {}
  func stop() {}

  var systemVolume: SystemVolume? { volume.withLock { $0 } }

  /// The user moved the system volume.
  func move(to level: SystemVolume) {
    volume.withLock { $0 = level }
    onEvent()
  }
}

private final class FakeVolumeBackend: AudioBackend, @unchecked Sendable {
  let name = "fake"
  let initial: SystemVolume?
  let stream = Mutex<FakeVolumeStream?>(nil)
  let format = StreamFormat(sampleRate: 48000, channels: 2)

  init(volume: SystemVolume?) { initial = volume }

  func outputDeviceNames() -> [String] { ["Fake"] }
  func describeDevice(name: String) -> AudioDeviceDescriptor? { nil }
  func currentFormat(deviceName: String?) throws(BackendError) -> StreamFormat { format }
  func openStream(
    deviceName: String?, format: StreamFormat, chunkSize: Int,
    onEvent: @escaping @Sendable () -> Void,
    onCycle: @escaping @Sendable (borrowing InputBuffers, borrowing OutputBuffers) -> Void
  ) throws(BackendError) -> any AudioStream {
    let opened = FakeVolumeStream(format: format, volume: initial, onEvent: onEvent)
    stream.withLock { $0 = opened }
    return opened
  }

  final class Watcher: AudioDeviceListWatcher {}
  func makeDeviceListWatcher(_ handler: @escaping @Sendable () -> Void) -> any AudioDeviceListWatcher {
    Watcher()
  }

  var opened: FakeVolumeStream { stream.withLock { $0! } }
}

private func json(follow: Bool) -> String {
  #"{"device": {"chunksize": 256, "follow_system_volume": \#(follow)}}"#
}

/// Poll `condition` until it holds, for up to two seconds.
private func eventually(_ condition: () async -> Bool) async -> Bool {
  for _ in 0..<200 {
    if await condition() { return true }
    try? await Task.sleep(for: .milliseconds(10))
  }
  return false
}

@Suite struct EngineSystemVolumeTests {
  @Test func mainFaderFollowsTheSystemVolume() async throws {
    let backend = FakeVolumeBackend(volume: level(-20))
    let engine = SwiftDSPEngine(backend: backend)
    try await engine.setConfig(json: json(follow: true))
    defer { Task { await engine.stop() } }
    #expect(await engine.getStatus().linkedMain == level(-20))

    backend.opened.move(to: level(-30, muted: true))
    #expect(await eventually { await engine.getStatus().linkedMain == level(-30, muted: true) })

    // Moving the main fader while linked does not stick, and never sets
    // the system volume.
    await engine.setFaderVolume(.main, -12)
    backend.opened.onEvent()
    #expect(await eventually { await engine.getStatus().linkedMain == level(-30, muted: true) })
    #expect(backend.opened.systemVolume == level(-30, muted: true))

    // Unlinking hands the gain back at 0 dB.
    try await engine.setConfig(json: json(follow: false))
    #expect(await engine.getStatus().linkedMain == nil)
  }

  @Test func deviceWithoutVolumeControlStaysManual() async throws {
    let backend = FakeVolumeBackend(volume: nil)
    let engine = SwiftDSPEngine(backend: backend)
    try await engine.setConfig(json: json(follow: true))
    defer { Task { await engine.stop() } }
    #expect(await engine.getStatus().linkedMain == nil)
  }

  @Test func sharedBlockCarriesTheLinkedFader() async throws {
    let backend = FakeVolumeBackend(volume: level(-20))
    let engine = SwiftDSPEngine(backend: backend)
    let shared = SharedState.inMemory()
    await engine.attach(shared)
    try await engine.setConfig(json: json(follow: true))
    defer { Task { await engine.stop() } }
    #expect(shared.isMainLinked)
    #expect(shared.fader(.main) == .init(volume: -20, mute: false))

    // An app writing the main fader is overridden by the system's level.
    shared.setFader(.main, .init(volume: -6, mute: false))
    backend.opened.onEvent()
    #expect(await eventually { shared.fader(.main) == .init(volume: -20, mute: false) })

    try await engine.setConfig(json: json(follow: false))
    #expect(!shared.isMainLinked)
    #expect(shared.fader(.main) == .init(volume: 0, mute: false))
  }
}
