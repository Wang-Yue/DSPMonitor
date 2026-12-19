// The main fader's link to the system volume, as every engine host uses it.

import Testing

@testable import DSPAudio
@testable import DSPConfig
@testable import DSPShared

@Suite struct MainFaderLinkTests {
  @Test func followsAndUnlinksWithoutABlock() {
    let params = ProcessingParameters()
    var link = MainFaderLink(params: params, shared: nil)
    let system = SystemVolume(volume: -12, muted: false)
    #expect(link.sync(follows: true, system: system) == .linked(system))
    #expect(link.isLinked)
    #expect(params.fader(.main).isAppliedBySystem)
    #expect(params.targetVolume == -12)
    #expect(link.sync(follows: true, system: system) == nil)

    let lower = SystemVolume(volume: -20, muted: true)
    #expect(link.sync(follows: true, system: lower) == .moved(lower))
    #expect(params.isMuted)

    #expect(link.sync(follows: false, system: lower) == .unlinked)
    #expect(!link.isLinked)
    #expect(!params.fader(.main).isAppliedBySystem)
    #expect(params.targetVolume == ProcessingParameters.defaultVolume)
    #expect(!params.isMuted)
    #expect(link.unlink() == nil)
  }

  @Test func writesTheBlock() {
    let params = ProcessingParameters()
    let shared = SharedState.inMemory()
    var link = MainFaderLink(params: params, shared: shared)
    link.sync(follows: true, system: SystemVolume(volume: -300, muted: false))
    #expect(shared.isMainLinked)
    #expect(shared.fader(.main).volume == Float(SystemVolume.floor))
    #expect(link.level.volume == SystemVolume.floor)

    // The app moving the fader is overridden at the next sync.
    shared.setFader(.main, SharedState.FaderLevel(volume: -3, mute: false))
    #expect(link.sync(follows: true, system: SystemVolume(volume: -300, muted: false)) != nil)
    #expect(shared.fader(.main).volume == Float(SystemVolume.floor))

    #expect(link.sync(follows: true, system: nil) == .unlinked)
    #expect(!shared.isMainLinked)
    #expect(shared.fader(.main) == SharedState.FaderLevel(volume: 0, mute: false))
  }

  @Test func describesChanges() {
    #expect(MainFaderLink.Change.moved(SystemVolume(volume: -1, muted: false)).isRoutine)
    #expect(!MainFaderLink.Change.unlinked.isRoutine)
    #expect("\(MainFaderLink.Change.unlinked)" == "Main fader no longer follows the system volume")
  }
}
