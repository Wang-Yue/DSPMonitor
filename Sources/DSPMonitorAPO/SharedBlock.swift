// The shared block a control app talks to the APO through (see
// `SharedState`): one per audio engine process, opened on first use. Its
// faders are saved next to the configuration, so they survive the audio
// engine restarting.

import DSPConfig
import DSPShared

enum SharedBlock {
  static let fadersPath = ConfigFile.directory + #"\faders.json"#

  static let state: SharedState? = {
    do {
      let state = try SharedState.create(restoring: SavedFaders.load(from: fadersPath))
      state.publishConfigPath(ConfigFile.path)
      APOLog.write("Control apps can connect")
      return state
    } catch {
      APOLog.write("No control app can connect: \(error)")
      return nil
    }
  }()

  /// One control-side tick (from the configuration watcher's thread):
  /// publish what the locked instances run, and save changed faders.
  static func housekeep() {
    guard let state else { return }
    let processors = APOInstance.locked.compactMap(\.processor)
    let shown = processors.first { $0.isPublishing } ?? processors.first
    let device =
      switch processors.count {
      case 0: "No playback device"
      case 1: "1 playback device"
      default: "\(processors.count) playback devices"
      }
    state.publish(
      SharedState.Status(
        state: shown == nil ? .inactive : .running, format: shown?.format,
        chunkSize: shown?.maxFrames ?? 0, device: device))
    if let faders = state.housekeep() {
      do {
        try SavedFaders.save(faders, to: fadersPath)
      } catch {
        APOLog.write("Cannot save faders to \(fadersPath): \(error)")
      }
    }
  }
}

