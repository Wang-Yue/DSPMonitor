// Linux PipeWire DSP daemon for DSPMonitor.
//
// Reads a JSON pipeline configuration (default: ~/.config/dspmonitor/config.json)
// and runs it as a filter in front of the configured PipeWire sink (or the
// default sink): WirePlumber routes everything played to that sink through
// DSPMonitor. Reloads the configuration whenever the file changes, and
// follows the sink's rate and channel count on its own.

import DSPConfig
import DSPLib
import DSPLogging
import DSPPipeWire
import Foundation
import Glibc
import Synchronization

private let logger = Logger(label: "dsp.daemon")
private let shouldStop = Atomic<Bool>(false)

private let handleSignal: @convention(c) (Int32) -> Void = { _ in
  shouldStop.store(true, ordering: .releasing)
}

private func defaultConfigURL() -> URL {
  let env = ProcessInfo.processInfo.environment
  let baseDir: URL
  if let xdg = env["XDG_CONFIG_HOME"], !xdg.isEmpty {
    baseDir = URL(fileURLWithPath: xdg, isDirectory: true)
  } else {
    baseDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
      ".config", isDirectory: true)
  }
  return baseDir
    .appendingPathComponent("dspmonitor", isDirectory: true)
    .appendingPathComponent("config.json", isDirectory: false)
}

/// Filters the default sink and does nothing to the signal yet.
private let starterConfigJSON = """
  {
    "device": {
      "chunksize": 1024
    },
    "filters": {},
    "pipeline": []
  }
  """

private func ensureConfigExists(at url: URL) throws {
  let fm = FileManager.default
  if fm.fileExists(atPath: url.path) { return }
  let dir = url.deletingLastPathComponent()
  try fm.createDirectory(at: dir, withIntermediateDirectories: true)
  try starterConfigJSON.write(to: url, atomically: true, encoding: .utf8)
  logger.info("Created starter config at \(url.path)")
}

private func modificationStamp(of url: URL) -> Date? {
  guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else {
    return nil
  }
  return attrs[.modificationDate] as? Date
}

private func parseArgs() -> (configURL: URL, listDevices: Bool) {
  var configURL = defaultConfigURL()
  var listDevices = false
  let args = Array(CommandLine.arguments.dropFirst())
  var i = 0
  while i < args.count {
    switch args[i] {
    case "--config", "-c":
      if i + 1 < args.count {
        configURL = URL(fileURLWithPath: args[i + 1])
        i += 1
      }
    case "--list-devices":
      listDevices = true
    case "--help", "-h":
      print(
        """
        Usage: dspmonitor [options]

        Options:
          -c, --config <path>   Path to JSON config (default: ~/.config/dspmonitor/config.json)
              --list-devices    List the PipeWire sinks that can be filtered and exit
          -h, --help            Show this help message
        """)
      exit(0)
    default:
      break
    }
    i += 1
  }
  return (configURL, listDevices)
}

@main
struct DSPMonitorDaemon {
  static func main() async {
    // One unbuffered write per line: under systemd stdout is a pipe, which
    // `print` would block-buffer.
    Logger.setHandler { record in
      FileHandle.standardOutput.write(Data((record.formatted + "\n").utf8))
    }
    signal(SIGINT, handleSignal)
    signal(SIGTERM, handleSignal)

    let (configURL, listDevices) = parseArgs()

    if listDevices {
      do {
        let sinks = try PipeWireBackend.sinks()
        if sinks.isEmpty { print("No PipeWire sinks found.") }
        for sink in sinks { print("\(sink.description)\n    device.name: \(sink.name)") }
      } catch {
        print("Cannot list PipeWire sinks: \(error)")
        exit(1)
      }
      return
    }

    let engine = DSPEngine()

    do {
      try ensureConfigExists(at: configURL)
    } catch {
      logger.error("Failed to prepare config at \(configURL.path): \(error)")
      exit(1)
    }

    var lastStamp: Date?
    var lastJson: String?

    func loadAndApply() async {
      guard let json = try? String(contentsOf: configURL, encoding: .utf8) else {
        logger.error("Could not read config file: \(configURL.path)")
        return
      }
      if json == lastJson { return }
      do {
        try await engine.start(configJson: json)
        lastJson = json
        logger.info("Applied config from \(configURL.path)")
      } catch {
        logger.error("Failed to apply config: \(error)")
      }
    }

    lastStamp = modificationStamp(of: configURL)
    await loadAndApply()

    while !shouldStop.load(ordering: .acquiring) {
      try? await Task.sleep(for: .milliseconds(500))
      if let stamp = modificationStamp(of: configURL), stamp != lastStamp {
        lastStamp = stamp
        await loadAndApply()
      }
    }

    logger.info("Shutting down DSPMonitor...")
    await engine.stop()
  }
}
