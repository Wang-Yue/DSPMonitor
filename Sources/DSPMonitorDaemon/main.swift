// Linux PipeWire DSP daemon for DSPMonitor.
//
// Reads a JSON pipeline configuration (default: ~/.config/dspmonitor/config.json)
// and runs it as a filter in front of the configured PipeWire sink (or the
// default sink): WirePlumber routes everything played to that sink through
// DSPMonitor. Reloads the configuration as soon as the file changes (or on
// SIGHUP), and follows the sink's rate and channel count on its own.

import DSPConfig
import DSPLib
import DSPLogging
import DSPPipeWire
import Foundation

private let logger = Logger(label: "dsp.daemon")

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

    // Watch before the first read, so no edit can fall in between.
    let events = DaemonEvents(watching: configURL)
    /// The text last handed to the engine, applied or not: a directory
    /// event for some other file, or a save without changes, is not a reload.
    var lastJson: String?

    func apply(force: Bool) async {
      guard let json = try? String(contentsOf: configURL, encoding: .utf8) else {
        // Mid-save (the file is briefly missing) or deleted: keep running.
        if lastJson != nil {
          logger.warning("Cannot read \(configURL.path); keeping the running config")
        }
        lastJson = nil
        return
      }
      if json == lastJson && !force { return }
      lastJson = json
      do {
        try await engine.start(configJson: json)
        logger.info("Applied config from \(configURL.path)")
      } catch {
        logger.error("Config from \(configURL.path) not applied: \(error)")
      }
    }

    await apply(force: true)

    loop: for await event in events.stream {
      switch event {
      case .fileChanged:
        // One save is several events; let it finish.
        try? await Task.sleep(for: .milliseconds(100))
        await apply(force: false)
      case .reloadRequested:
        logger.info("SIGHUP: reloading \(configURL.path)")
        await apply(force: true)
      case .stop:
        break loop
      }
    }

    logger.info("Shutting down DSPMonitor...")
    await engine.stop()
  }
}
