// Linux PipeWire DSP daemon for DSPMonitor.
//
// Reads a JSON pipeline configuration (default: ~/.config/dspmonitor/config.json)
// and runs it as a filter in front of the configured PipeWire sink (or the
// default sink): WirePlumber routes everything played to that sink through
// DSPMonitor. Reloads the configuration as soon as the file changes (or on
// SIGHUP), and follows the sink's rate and channel count on its own.
//
// One daemon filters one sink. To filter several, run one named instance
// per sink (`--instance <name>`): each has its own config
// (~/.config/dspmonitor/devices/<name>.json by default), saved faders and
// shared block, so a control app can tell them apart.

import DSPLib
import Foundation
import Synchronization

private let logger = Logger(label: "dsp.daemon")

/// The shared block, once open: every log line goes there too, so a
/// control app shows the daemon's log.
private let logBlock = Mutex<SharedState?>(nil)

private func configDirectory() -> URL {
  let env = ProcessInfo.processInfo.environment
  let baseDir: URL
  if let xdg = env["XDG_CONFIG_HOME"], !xdg.isEmpty {
    baseDir = URL(fileURLWithPath: xdg, isDirectory: true)
  } else {
    baseDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
      ".config", isDirectory: true)
  }
  return baseDir.appendingPathComponent("dspmonitor", isDirectory: true)
}

/// The default daemon's config.json, or a named instance's file in `devices`.
private func defaultConfigURL(instance: String?) -> URL {
  guard let instance else {
    return configDirectory().appendingPathComponent("config.json", isDirectory: false)
  }
  return configDirectory()
    .appendingPathComponent("devices", isDirectory: true)
    .appendingPathComponent("\(instance).json", isDirectory: false)
}

/// Where the faders are saved: faders.json next to the default daemon's
/// config, `<name>.faders.json` next to a named instance's.
private func fadersURL(configURL: URL, instance: String?) -> URL {
  let directory = configURL.deletingLastPathComponent()
  guard instance != nil else { return directory.appendingPathComponent("faders.json") }
  return directory.appendingPathComponent(
    "\(configURL.deletingPathExtension().lastPathComponent).faders.json")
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
  /// Set by --config; otherwise the instance's default.
  var explicitConfigURL: URL?
  /// A named instance (nil: the default daemon).
  var instance: String?
  var configURL: URL { explicitConfigURL ?? defaultConfigURL(instance: instance) }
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
      options.explicitConfigURL = URL(fileURLWithPath: value(of: args[i]))
    case "--instance", "-i":
      let name = value(of: args[i])
      guard SharedState.isValidInstance(name) else {
        usageError("--instance takes a name of letters, digits and .-_ (up to \(SharedState.instanceMaxLength))")
      }
      options.instance = name
    case "--list-devices":
      options.listDevices = true
    case "--check":
      options.check = true
      // `--check <path>` is `--check --config <path>`.
      if i + 1 < args.count, !args[i + 1].hasPrefix("-") {
        options.explicitConfigURL = URL(fileURLWithPath: value(of: "--check"))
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
          -c, --config <path>   Path to JSON config (default: ~/.config/dspmonitor/config.json,
                                or devices/<name>.json there for --instance)
          -i, --instance <name> Run as a named instance, to filter another sink alongside
                                the default daemon: its own config, faders and control block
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

/// Another live dspmonitor that owns block `blockName`, if any. A stale
/// block keeps the ID of a process that has exited, or that another program
/// now has: only a running process named dspmonitor counts.
private func runningDaemon(blockName: String?) -> UInt32? {
  guard let pid = SharedState.enginePID(name: blockName), pid != 0,
    pid != UInt32(getpid()), kill(pid_t(pid), 0) == 0
  else { return nil }
  #if os(Linux)
    guard let comm = try? String(contentsOfFile: "/proc/\(pid)/comm", encoding: .utf8),
      comm.trimmingCharacters(in: .whitespacesAndNewlines) == "dspmonitor"
    else { return nil }
  #endif
  return pid
}

/// Open the shared block a control app uses, with the faders saved next to
/// the config, and keep it up to date: status and heartbeat every 250 ms,
/// and the faders saved whenever the app has changed them. Without the
/// block the daemon still runs, at unity gain.
private func shareControl(
  with engine: DSPEngine, configURL: URL, instance: String?, blockName: String?
) async -> SharedState? {
  let fadersPath = fadersURL(configURL: configURL, instance: instance).path
  let shared: SharedState
  do {
    shared = try SharedState.create(
      restoring: SavedFaders.load(from: fadersPath), name: blockName)
    logBlock.withLock { $0 = shared }
    if let blockName { logger.info("Control apps can connect to \(blockName)") }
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
          try SavedFaders.save(faders, to: fadersPath, creatingDirectory: true)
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
      logBlock.withLock { $0 }?.appendLog(
        level: record.level, time: UInt64(max(0, record.timestamp.timeIntervalSince1970 * 1000)),
        text: "\(record.label): \(record.message)")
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

    // The default daemon keeps the block name it always had.
    let blockName = options.instance.flatMap { SharedState.blockName(instance: $0) }
    if let pid = runningDaemon(blockName: blockName) {
      let which = options.instance.map { "instance \"\($0)\"" } ?? "the default daemon"
      print("dspmonitor already runs as \(which) (pid \(pid)); use --instance <name> for another sink")
      exit(1)
    }

    let engine = DSPEngine()
    let shared = await shareControl(
      with: engine, configURL: configURL, instance: options.instance, blockName: blockName)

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
