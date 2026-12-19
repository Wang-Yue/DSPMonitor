// AudioSettings - Processing parameters and user preferences

import DSPLib
import Foundation
import Observation

@MainActor
@Observable
final class AudioSettings {
  let defaults = UserDefaults.standard

  var chunkSize: Int = 1024 {
    didSet {
      defaults.set(chunkSize, forKey: "chunksize")
      onChanged?()
    }
  }
  var volume: Float = 0.0 {
    didSet { defaults.set(volume, forKey: "volume") }
  }
  var isMuted: Bool = false {
    didSet { defaults.set(isMuted, forKey: "isMuted") }
  }
  /// Whether the main fader shows the device's system volume (the engine
  /// links them) instead of being set here. Not saved: the engine says.
  var mainFollowsSystem = false
  /// Aux 1 to Aux 4 (`Fader.aux1` is index 0). `volume` and `isMuted` are
  /// the main fader.
  var auxVolumes: [Float] = Array(repeating: 0, count: 4) {
    didSet {
      for (i, v) in auxVolumes.enumerated() { defaults.set(v, forKey: "fader\(i + 1)Volume") }
    }
  }
  var auxMuted: [Bool] = Array(repeating: false, count: 4) {
    didSet {
      for (i, m) in auxMuted.enumerated() { defaults.set(m, forKey: "fader\(i + 1)Muted") }
    }
  }

  func volume(for fader: Fader) -> Float {
    fader == .main ? volume : auxVolumes[fader.rawValue - 1]
  }

  func setVolume(_ db: Float, for fader: Fader) {
    if fader == .main { volume = db } else { auxVolumes[fader.rawValue - 1] = db }
  }

  func isMuted(for fader: Fader) -> Bool {
    fader == .main ? isMuted : auxMuted[fader.rawValue - 1]
  }

  func setMuted(_ muted: Bool, for fader: Fader) {
    if fader == .main { isMuted = muted } else { auxMuted[fader.rawValue - 1] = muted }
  }

  /// For slider bindings.
  subscript(faderVolume fader: Fader) -> Float {
    get { volume(for: fader) }
    set { setVolume(newValue, for: fader) }
  }
  var silenceThreshold: Int = -60 {
    didSet {
      defaults.set(silenceThreshold, forKey: "silenceThreshold")
      onChanged?()
    }
  }
  var silenceTimeout: Int = 0 {
    didSet {
      defaults.set(silenceTimeout, forKey: "silenceTimeout")
      onChanged?()
    }
  }

  /// Fired when a setting that affects the DSP config changes. Volume and mute are excluded
  /// because they are applied as live engine commands by DSPEngineController, not via a full
  /// config rebuild.
  var onChanged: (() -> Void)?

  func loadPreferences() {
    let savedChunkSize = defaults.integer(forKey: "chunksize")
    chunkSize = savedChunkSize > 0 ? savedChunkSize : 1024
    volume = defaults.float(forKey: "volume")
    isMuted = defaults.bool(forKey: "isMuted")
    auxVolumes = (1...4).map { defaults.float(forKey: "fader\($0)Volume") }
    auxMuted = (1...4).map { defaults.bool(forKey: "fader\($0)Muted") }
    silenceThreshold = defaults.object(forKey: "silenceThreshold") as? Int ?? -60
    silenceTimeout = defaults.object(forKey: "silenceTimeout") as? Int ?? 0
  }
}
