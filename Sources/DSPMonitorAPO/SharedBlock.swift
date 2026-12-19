// The shared blocks a control app talks to the APO through (see
// `SharedState`): one per playback device, named after its endpoint GUID,
// opened when the first instance on that device locks. An instance that
// cannot tell its device uses the unnamed block. Each block's faders are
// saved next to the device's configuration, so they survive the audio
// engine restarting. While a device's main fader follows its volume, the
// locked processor writes that fader here.

import CDSPShared
import DSPConfig
import DSPShared
import Synchronization

enum SharedBlock {
  private struct Entry: Sendable {
    let endpoint: Endpoint?
    let state: SharedState
  }

  private struct Blocks: Sendable {
    /// By endpoint ID ("" for instances that do not know theirs).
    var open: [String: Entry] = [:]
    /// Blocks that could not be created, so the failure is logged once.
    var failed: Set<String> = []
  }

  private static let blocks = Mutex(Blocks())

  private static func key(_ endpoint: Endpoint?) -> String { endpoint?.id ?? "" }

  /// `endpoint`'s block, created on first use (nil if it cannot be).
  static func state(for endpoint: Endpoint?) -> SharedState? {
    blocks.withLock { blocks in
      let key = key(endpoint)
      if let entry = blocks.open[key] { return entry.state }
      if blocks.failed.contains(key) { return nil }
      guard let name = SharedState.blockName(instance: endpoint?.id) else {
        APOLog.write("No shared block for device \(key): not a usable name")
        blocks.failed.insert(key)
        return nil
      }
      // A device without saved faders of its own starts from the ones all
      // devices shared before each had its own.
      let saved =
        SavedFaders.load(from: ConfigFile.fadersPath(for: endpoint))
        ?? SavedFaders.load(from: ConfigFile.fadersPath(for: nil))
      do {
        let state = try SharedState.create(restoring: saved, name: name)
        state.publishConfigPath(ConfigFile.path(for: endpoint))
        blocks.open[key] = Entry(endpoint: endpoint, state: state)
        APOLog.mirror(to: state)
        APOLog.write("Control apps can connect to \(name)")
        return state
      } catch {
        blocks.failed.insert(key)
        APOLog.write("No control app can connect to \(name): \(error)")
        return nil
      }
    }
  }

  /// One control-side tick (from the configuration watcher's thread): in
  /// each block, publish what that device's locked instances run, and save
  /// changed faders.
  static func housekeep() {
    let open = blocks.withLock { Array($0.open.values) }
    guard !open.isEmpty else { return }
    for instance in APOInstance.locked { instance.syncSystemVolume() }
    let locked = APOInstance.locked.compactMap { instance in
      instance.processor.map { (key: key(instance.endpoint), processor: $0) }
    }
    for entry in open {
      let processors = locked.filter { $0.key == key(entry.endpoint) }.map(\.processor)
      let shown = processors.first { $0.isPublishing } ?? processors.first
      let device: String
      if let endpoint = entry.endpoint {
        device = endpoint.name.isEmpty ? endpoint.id : endpoint.name
      } else {
        device =
          switch processors.count {
          case 0: "No playback device"
          case 1: "1 playback device"
          default: "\(processors.count) playback devices"
          }
      }
      entry.state.publish(
        SharedState.Status(
          state: shown == nil ? .inactive : .running, format: shown?.format,
          chunkSize: shown?.maxFrames ?? 0, device: device))
      if let faders = entry.state.housekeep() {
        let path = ConfigFile.fadersPath(for: entry.endpoint)
        do {
          try SavedFaders.save(faders, to: path, creatingDirectory: true)
        } catch {
          APOLog.write("Cannot save faders to \(path): \(error)")
        }
      }
    }
  }
}
