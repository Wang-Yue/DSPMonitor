// The main fader's link to the operating system's volume, shared by every
// engine host (the macOS and Linux engine, the Windows APO).
//
// While the configuration asks for it (`device.follow_system_volume`) and
// the device's volume is known, the main fader shows the system level and
// mute, overriding whatever else set it, and applies no gain: the system
// already does. The system volume is only read, never written. Unlinking
// gives the fader its own gain back at 0 dB, unmuted.
//
// Control side only. The host serializes calls (an actor, or a lock).

import DSPAudio
import DSPConfig

public struct MainFaderLink: Sendable {
  /// What a call changed, for the host to log.
  public enum Change: Equatable, Sendable, CustomStringConvertible {
    /// The fader now follows the system volume, at this level.
    case linked(SystemVolume)
    /// It followed the system volume to this level.
    case moved(SystemVolume)
    /// It has its own gain again.
    case unlinked

    /// Whether it is worth only a debug line (the level moved).
    public var isRoutine: Bool { if case .moved = self { true } else { false } }

    public var description: String {
      switch self {
      case .linked(let level): "Main fader follows the system volume (now \(level))"
      case .moved(let level): "Main fader follows the system volume to \(level)"
      case .unlinked: "Main fader no longer follows the system volume"
      }
    }
  }

  private let params: ProcessingParameters
  /// The app's block: the fader's level lives there when there is one.
  private let shared: SharedState?
  /// Whether the main fader follows the system volume now.
  public private(set) var isLinked = false

  public init(params: ProcessingParameters, shared: SharedState?) {
    self.params = params
    self.shared = shared
  }

  /// The main fader's level and mute, from the app's block if there is one.
  public var level: SystemVolume {
    if let shared {
      let level = shared.fader(.main)
      return SystemVolume(volume: Double(level.volume), muted: level.mute)
    }
    return SystemVolume(volume: params.targetVolume, muted: params.isMuted)
  }

  /// Follow `system` if `follows` and it is known; otherwise unlink.
  @discardableResult
  public mutating func sync(follows: Bool, system: SystemVolume?) -> Change? {
    guard follows, let system else { return unlink() }
    let target = system.asFader
    var change: Change? = nil
    if !isLinked {
      isLinked = true
      params.fader(.main).isAppliedBySystem = true
      shared?.isMainLinked = true
      change = .linked(target)
    }
    if !target.matches(level) {
      set(target)
      if change == nil { change = .moved(target) }
    }
    return change
  }

  /// Give the main fader its own gain back, at 0 dB unmuted (the system
  /// volume stays where it is, and keeps applying).
  @discardableResult
  public mutating func unlink() -> Change? {
    guard isLinked else { return nil }
    isLinked = false
    params.fader(.main).isAppliedBySystem = false
    shared?.isMainLinked = false
    set(SystemVolume(volume: ProcessingParameters.defaultVolume, muted: false))
    return .unlinked
  }

  private func set(_ level: SystemVolume) {
    shared?.setFader(.main, SharedState.FaderLevel(volume: Float(level.volume), mute: level.muted))
    // Also with a block, so the next chunk already has it.
    params.targetVolume = level.volume
    params.isMuted = level.muted
  }
}
