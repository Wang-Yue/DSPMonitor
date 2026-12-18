// Linux PipeWire DSP daemon for DSPMonitor.
//
// Reads a JSON pipeline configuration (default: ~/.config/dspmonitor/config.json)
// and runs it as a filter in front of the configured PipeWire sink (or the
// default sink): WirePlumber routes everything played to that sink through
// DSPMonitor. Reloads the configuration as soon as the file changes (or on
// SIGHUP), and follows the sink's rate and channel count on its own.

import DSPLib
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

private struct Options {
  var configURL = defaultConfigURL()
  var listDevices = false
  /// Check the config file offline instead of running it.
  var check = false
  var rates = ConfigCheck.defaultFormats.map(\.sampleRate)
  var channels = 2
}

private func usageError(_ message: String) -> Never {
  print("\(message) (see --help)")
  exit(2)
}

private func parseArgs() -> Options {
  var options = Options()
  let args = Array(CommandLine.arguments.dropFirst())
  var i = 0
  func value(of flag: String) -> String {
    guard i + 1 < args.count else { usageError("\(flag) needs a value") }
    i += 1
    return args[i]
  }
  while i < args.count {
    switch args[i] {
    case "--config", "-c":
      options.configURL = URL(fileURLWithPath: value(of: args[i]))
    case "--list-devices":
      options.listDevices = true
    case "--check":
      options.check = true
      // `--check <path>` is `--check --config <path>`.
      if i + 1 < args.count, !args[i + 1].hasPrefix("-") {
        options.configURL = URL(fileURLWithPath: value(of: "--check"))
      }
    case "--rates":
      guard let rates = ConfigCheck.rates(value(of: "--rates")) else {
        usageError("--rates takes sample rates separated by commas, such as 44100,48000")
      }
      options.rates = rates
    case "--channels":
      guard let channels = Int(value(of: "--channels")), channels > 0 else {
        usageError("--channels takes a positive channel count")
      }
      options.channels = channels
    case "--help", "-h":
      print(
        """
        Usage: dspmonitor [options]
               dspmonitor --check [path] [--rates 44100,48000,96000] [--channels 2]

        Options:
          -c, --config <path>   Path to JSON config (default: ~/.config/dspmonitor/config.json)
              --list-devices    List the PipeWire sinks that can be filtered and exit
              --check [path]    Check the config at each rate and exit: 0 if it is valid
                                everywhere, 1 if not. Builds every filter, so missing
                                or unreadable FIR files are reported too.
              --rates <list>    Rates for --check (default: 44100,48000,96000)
              --channels <n>    Channel count for --check (default: 2)
          -h, --help            Show this help message
        """)
      exit(0)
    default:
      usageError("Unknown option \(args[i])")
    }
    i += 1
  }
  return options
}

/// `--check`: report on the config file and exit.
private func check(_ options: Options) -> Never {
  let path = options.configURL.path
  guard let json = try? String(contentsOf: options.configURL, encoding: .utf8) else {
    print("Cannot read \(path)")
    exit(1)
  }
  let formats = options.rates.map { StreamFormat(sampleRate: $0, channels: options.channels) }
  let result = ConfigCheck(json: json, formats: formats)
  print("\(path)\n\(result)")
  exit(result.passed ? 0 : 1)
}

/// Open the shared block a control app uses, with the faders saved next to
/// the config, and keep it up to date: status and heartbeat every 250 ms,
/// and the faders saved whenever the app has changed them. Without the
/// block the daemon still runs, at unity gain.
private func shareControl(with engine: DSPEngine, configURL: URL) async -> SharedState? {
  let fadersPath = configURL.deletingLastPathComponent().appendingPathComponent("faders.json").path
  let shared: SharedState
  do {
    shared = try SharedState.create(restoring: SavedFaders.load(from: fadersPath))
  } catch {
    logger.warning("No control app can connect: \(error)")
    return nil
  }
  await engine.attach(shared)
  shared.publishConfigPath(configURL.path)
  Task.detached(priority: .utility) {
    var tick = 0
    while true {
      // The sinks change rarely; once a second is plenty.
      if tick % 4 == 0, let sinks = try? PipeWireBackend.sinks() {
        shared.publishDevices(sinks)
      }
      tick &+= 1
      let status = await engine.getStatus()
      let device = await engine.deviceName() ?? "Default output"
      let chunkSize = await engine.chunkSize() ?? 0
      shared.publish(
        SharedState.Status(
          state: status.state, format: status.format, chunkSize: chunkSize, device: device))
      if let faders = shared.housekeep() {
        do {
          try SavedFaders.save(faders, to: fadersPath)
        } catch {
          logger.warning("Cannot save faders to \(fadersPath): \(error)")
        }
      }
      try? await Task.sleep(for: .milliseconds(250))
    }
  }
  return shared
}

@main
struct DSPMonitorDaemon {
  static func main() async {
    // One unbuffered write per line: under systemd stdout is a pipe, which
    // `print` would block-buffer.
    Logger.setHandler { record in
      FileHandle.standardOutput.write(Data((record.formatted + "\n").utf8))
    }
    let options = parseArgs()
    let configURL = options.configURL
    if options.check { check(options) }

    if options.listDevices {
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
    let shared = await shareControl(with: engine, configURL: configURL)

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
        shared?.reportConfig(applied: true, message: "Applied \(configURL.path)")
      } catch {
        logger.error("Config from \(configURL.path) not applied: \(error)")
        shared?.reportConfig(applied: false, message: "\(error)")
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
