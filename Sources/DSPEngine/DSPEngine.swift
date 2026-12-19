// The control side of the engine.
//
// All lifecycle decisions happen here, on the actor: opening the device at
// its own format, hot-reloading pipelines, following the device when its
// format changes, reopening it when it comes back, and a ~500 ms
// housekeeping timer that turns the atomics published by
// the IO threads (render heartbeat, faults, counters) into state changes and
// log lines.

import DSPAudio
import DSPBackend
import DSPConfig
import DSPLogging
import DSPPipeline
import DSPShared
import Foundation

public actor SwiftDSPEngine {
  private let logger = Logger(label: "dsp.engine")
  private let backend: any AudioBackend
  /// Shared by every session, so volume and mute survive restarts.
  private let processingParams = ProcessingParameters()
  /// Whether sessions publish levels and history (see `setTelemetryEnabled`).
  private var telemetryEnabled = false
  /// The block a control app talks through, if the host shares one.
  private var shared: SharedState?
  private static let monitorInterval: Duration = .milliseconds(500)
  private static let monitorLeeway: Duration = .milliseconds(50)
  /// How often to look for the device again while waiting for it.
  private static let reopenInterval: Duration = .seconds(1)

  /// The configuration the engine was asked to run, until `stop()`. Kept
  /// while there is no session (device gone, or at a format the
  /// configuration does not fit), so the engine can reopen by itself.
  private var wanted: DSPConfiguration?
  private var session: EngineSession?
  private var lastStopReason: ProcessingStopReason?
  /// The device format `wanted` last failed to open at: not retried until
  /// the device moves to another format.
  private var failedFormat: StreamFormat?
  private var lastReopen = ContinuousClock.now
  private var monitorTask: Task<Void, Never>?
  /// One per side, so each keeps its FFT setup and binning plan.
  private let captureAnalyzer = SpectrumAnalyzer()
  private let playbackAnalyzer = SpectrumAnalyzer()

  /// Whether the main fader follows the system volume now.
  private var mainLinked = false

  // Stall watchdog: no input IO cycle for `stallTimeout` means stalled.
  private static let stallTimeout: Duration = .milliseconds(500)
  private var stalled = false
  private var lastCycles = 0
  private var lastProgress = ContinuousClock.now

  // Counters accumulated between periodic log lines.
  private var underruns = 0
  private var droppedFrames = 0
  private var skippedCycles = 0
  private var lastCounterLog = ContinuousClock.now

  public init(backend: any AudioBackend) {
    self.backend = backend
  }

  // MARK: Configuration

  /// Run `json` on its device, or apply it to the running session.
  ///
  /// An invalid configuration is rejected without touching a running
  /// session: with live editing, a half-typed value must not cut the audio.
  /// A valid one that cannot open now (device missing, or a format it does
  /// not fit) still throws, but the engine keeps it and opens it as soon as
  /// the device allows.
  public func setConfig(json: String) async throws {
    logger.info("Set config: \(json)")
    let parsed: DSPConfiguration
    do {
      parsed = try ConfigLoader.parse(json: json)
    } catch {
      logger.error("Rejected config: \(error)")
      throw AudioBackendError.configParse(message: "\(error)")
    }

    if let session {
      let change = ConfigChange.between(session.config, parsed)
      if change == .none {
        if parsed.device.followsSystemVolume != wanted?.device.followsSystemVolume {
          // Only the system volume link changed: (un)link right away.
          wanted = parsed
          poll()
        } else {
          logger.info("No changes in config")
        }
        return
      }
      if change < .device {
        do {
          try ConfigLoader.validate(parsed, for: session.format)
          try session.reload(parsed, change: change)
        } catch {
          logger.error("Rejected config: \(error)")
          throw AudioBackendError.configParse(message: "\(error)")
        }
        wanted = parsed
        logger.info("Config change (\(change)): pipeline rebuilt without restarting the device")
        return
      }
      logger.info("Config change (device): restarting session")
    }

    wanted = parsed
    startMonitor()
    try open(parsed)
  }

  /// Stop processing and forget the configuration.
  public func stop() {
    wanted = nil
    monitorTask?.cancel()
    monitorTask = nil
    end(.none)
    unlinkMain()
  }

  /// Take faders from `shared` and publish the signal into it while an app
  /// watches, from the next session on. For headless hosts; the setters
  /// below are then overridden by the app's faders at the next chunk.
  public func attach(_ shared: SharedState) {
    self.shared = shared
    if let wanted { try? open(wanted) }
  }

  /// Chunk size of the configuration being run (or waited for), if any.
  public var chunkSize: Int? { wanted?.device.chunksize }

  /// Device named by the configuration being run (`nil`: the default).
  public var deviceName: String? { wanted?.device.name }

  // MARK: Controls

  public func setVolume(_ db: Float) {
    processingParams.targetVolume = PrcFmt(db)
  }

  public func setMute(_ mute: Bool) {
    processingParams.isMuted = mute
  }

  public func setFaderVolume(_ fader: Fader, _ db: Float) {
    processingParams.fader(fader).targetVolume = PrcFmt(db)
  }

  public func setFaderMute(_ fader: Fader, _ mute: Bool) {
    processingParams.fader(fader).isMuted = mute
  }

  // MARK: Status

  public func getStatus() -> StateUpdate {
    guard let session else {
      return StateUpdate(
        state: .inactive, stopReason: lastStopReason ?? .none,
        linkedMain: mainLinked ? mainFader : nil)
    }
    let state: ProcessingState =
      stalled ? .stalled : session.render.isPaused ? .paused : .running
    return StateUpdate(
      state: state, stopReason: .none, format: session.format,
      linkedMain: mainLinked ? mainFader : nil)
  }

  // MARK: Devices

  public func outputDevices() -> [AudioDevice] {
    backend.outputDeviceNames().map(AudioDevice.init(name:))
  }

  public func deviceCapabilities(name: String) -> AudioDeviceDescriptor? {
    backend.describeDevice(name: name)
  }

  /// The format `name` (`nil` = default output) runs at now.
  public func deviceFormat(name: String?) throws -> StreamFormat {
    do {
      return try backend.currentFormat(deviceName: name)
    } catch {
      throw AudioBackendError.device(message: error.description)
    }
  }

  // MARK: Telemetry

  /// Turn signal telemetry (levels, spectrum, samples) on or off. Off by
  /// default: it is measured on the audio thread for every chunk, which is
  /// wasted CPU without a UI to show it. While off, levels read as silence
  /// and the spectrum and samples stop updating. Survives restarts.
  public func setTelemetryEnabled(_ enabled: Bool) {
    telemetryEnabled = enabled
    session?.render.telemetry.enabled.store(enabled, ordering: .relaxed)
  }

  public var isTelemetryEnabled: Bool { telemetryEnabled }

  /// Levels of the latest chunk on both sides (empty when not running).
  public func getVuLevels() -> VuLevels {
    guard let telemetry = session?.render.telemetry else {
      return VuLevels(playback_rms: [], playback_peak: [], capture_rms: [], capture_peak: [])
    }
    let playback = telemetry.playbackLevels.decibels()
    let capture = telemetry.captureLevels.decibels()
    return VuLevels(
      playback_rms: playback.rms, playback_peak: playback.peak,
      capture_rms: capture.rms, capture_peak: capture.peak)
  }

  /// Log-binned spectrum of the recent capture or playback signal, of one
  /// channel or (if `channel` is nil) the average of all channels.
  public func getSpectrum(
    isCapture: Bool, channel: UInt32?, minFreq: Double, maxFreq: Double, nBins: UInt32
  ) throws -> Spectrum {
    guard let session else { throw AudioBackendError.engineNotRunning }
    let telemetry = session.render.telemetry
    let analyzer = isCapture ? captureAnalyzer : playbackAnalyzer
    return try analyzer.compute(
      history: isCapture ? telemetry.captureHistory : telemetry.playbackHistory,
      channel: channel.map(Int.init), minFreq: minFreq, maxFreq: maxFreq,
      bins: Int(nBins), sampleRate: session.format.sampleRate)
  }

  /// Up to the latest `nFrames` frames of every capture or playback channel.
  public func getSamples(isCapture: Bool, nFrames: UInt32) throws -> AudioSamples {
    guard let session else { throw AudioBackendError.engineNotRunning }
    let telemetry = session.render.telemetry
    let history = isCapture ? telemetry.captureHistory : telemetry.playbackHistory
    guard history.framesWritten > 0 else { throw AudioBackendError.bufferEmpty }
    return AudioSamples(channels: history.latest(Int(nFrames)))
  }

  // MARK: Lifecycle

  /// Open `config` on its device at the device's current format, replacing
  /// any running session. On failure the engine is left without a session,
  /// waiting (see `reopenIfDue`).
  private func open(_ config: DSPConfiguration) throws {
    end(.none)
    lastReopen = .now
    let format: StreamFormat
    do {
      format = try backend.currentFormat(deviceName: config.device.name)
    } catch {
      logger.error("Cannot open device: \(error)")
      lastStopReason = .deviceError(error.description)
      failedFormat = nil
      throw AudioBackendError.device(message: error.description)
    }

    do {
      try ConfigLoader.validate(config, for: format)
      session = try EngineSession(
        backend: backend, config: config, format: format, processingParams: processingParams,
        shared: shared,
        onEvent: { [weak self] in
          Task { await self?.poll() }
        })
      session?.render.telemetry.enabled.store(telemetryEnabled, ordering: .relaxed)
    } catch let error as EngineSession.OpenError {
      try failed(at: format, error)
    } catch {
      try failed(at: format, .configuration(error))
    }

    failedFormat = nil
    lastStopReason = nil
    stalled = false
    lastCycles = 0
    lastProgress = .now
    logger.info(
      "DSP engine started on \(config.device.name ?? "default output") at \(format), chunk=\(config.device.chunksize)"
    )
    if let session { syncSystemVolume(session.stream) }
  }

  private func failed(at format: StreamFormat, _ error: EngineSession.OpenError) throws -> Never {
    failedFormat = format
    switch error {
    case .configuration(let cause):
      logger.error("Config does not fit the device at \(format): \(cause)")
      lastStopReason = .formatChange(format)
      throw AudioBackendError.configParse(message: "\(cause)")
    case .device(let cause):
      logger.error("Cannot start device at \(format): \(cause)")
      lastStopReason = .deviceError(cause.description)
      throw AudioBackendError.device(message: cause.description)
    }
  }

  /// Tear down the running session (if any) and remember why. `wanted`
  /// stays, so the monitor can reopen it.
  private func end(_ reason: ProcessingStopReason) {
    guard let session else { return }
    logger.info("Stopping engine: \(reason)")
    session.stop()
    session.render.collectRetired()
    self.session = nil
    stalled = false
    lastStopReason = reason
    logger.info("Engine stopped")
  }

  private func startMonitor() {
    guard monitorTask == nil else { return }
    monitorTask = Task.detached(priority: .utility) { [weak self] in
      while !Task.isCancelled {
        do {
          try await Task.sleep(
            for: Self.monitorInterval, tolerance: Self.monitorLeeway, clock: .continuous)
        } catch {
          return
        }
        guard let self else { return }
        await self.poll()
      }
    }
  }

  /// One monitor tick: follow the device's format, and react to
  /// disconnects, faults and stalls.
  private func poll() {
    guard let session else { return reopenIfDue() }

    if let newFormat = session.stream.formatChange {
      return adapt(session, to: newFormat)
    }
    if !session.stream.isAlive {
      logger.error("Device disconnected")
      return end(.deviceError("Device disconnected"))
    }
    if let fault = session.render.takeFault() {
      logger.error("Processing error: \(fault)")
      wanted = nil
      return end(.unknownError(fault.description))
    }

    session.render.collectRetired()
    syncSystemVolume(session.stream)
    checkStall(cycles: session.render.cycles, idle: session.stream.isIdle)
    logCounters(session)
  }

  // MARK: System volume

  /// The main fader, from the app's block if there is one.
  private var mainFader: SystemVolume {
    if let shared {
      let level = shared.fader(.main)
      return SystemVolume(volume: Double(level.volume), muted: level.mute)
    }
    return SystemVolume(volume: processingParams.targetVolume, muted: processingParams.isMuted)
  }

  private func setMainFader(_ level: SystemVolume) {
    if let shared {
      shared.setFader(.main, SharedState.FaderLevel(volume: Float(level.volume), mute: level.muted))
    }
    // Also with a block, so the next chunk already has it.
    processingParams.targetVolume = level.volume
    processingParams.isMuted = level.muted
  }

  /// While the configuration asks for it and the device has a volume
  /// control, set the main fader to the system volume (overriding anything
  /// else that set it) and leave the gain to the system. The system volume
  /// is only read.
  private func syncSystemVolume(_ stream: any AudioStream) {
    guard wanted?.device.followsSystemVolume == true, let system = stream.systemVolume else {
      return unlinkMain()
    }
    if !mainLinked {
      mainLinked = true
      processingParams.fader(.main).isAppliedBySystem = true
      shared?.isMainLinked = true
      logger.info("Main fader follows the system volume (now \(system))")
    }
    let level = system.asFader
    if !level.matches(mainFader) {
      logger.debug("Main fader follows the system volume to \(level)")
      setMainFader(level)
    }
  }

  /// Give the main fader its own gain back. It returns to 0 dB, unmuted:
  /// the system volume stays where it is, and keeps applying.
  private func unlinkMain() {
    guard mainLinked else { return }
    mainLinked = false
    processingParams.fader(.main).isAppliedBySystem = false
    shared?.isMainLinked = false
    setMainFader(SystemVolume(volume: ProcessingParameters.defaultVolume, muted: false))
    logger.info("Main fader no longer follows the system volume")
  }

  /// The device moved to `newFormat`: follow it in place if the backend can
  /// and only the rate changed, else reopen at the new format.
  private func adapt(_ session: EngineSession, to newFormat: StreamFormat) {
    logger.info("Device format changed from \(session.format) to \(newFormat)")
    do {
      try ConfigLoader.validate(session.config, for: newFormat)
      if try session.follow(newFormat) {
        logger.info("Pipeline rebuilt for \(newFormat); device kept running")
        return
      }
    } catch {
      // Reopening reports it, as a format the config does not fit.
    }
    try? open(session.config)
  }

  /// Without a session but with a configuration to run, look for the
  /// device about once a second and open it once its format is one the
  /// configuration has not already failed at.
  private func reopenIfDue() {
    guard let wanted, ContinuousClock.now - lastReopen >= Self.reopenInterval else { return }
    lastReopen = .now
    guard let format = try? backend.currentFormat(deviceName: wanted.device.name),
      format != failedFormat
    else { return }
    logger.info("Device available at \(format); reopening")
    try? open(wanted)
  }
  private func checkStall(cycles: Int, idle: Bool) {
    let now = ContinuousClock.now
    if cycles != lastCycles || idle {
      lastCycles = cycles
      lastProgress = now
      if stalled {
        stalled = false
        logger.info("Device recovered from stall")
      }
    } else if !stalled, now - lastProgress >= Self.stallTimeout {
      stalled = true
      logger.warning("Device stalled — no input for \(Self.stallTimeout)")
    }
  }

  /// Log non-zero glitch counters at most once a second.
  private func logCounters(_ session: EngineSession) {
    underruns += session.output.takeUnderruns()
    droppedFrames += session.render.takeDroppedFrames()
    skippedCycles += session.render.takeSkippedCycles()
    let now = ContinuousClock.now
    guard now - lastCounterLog >= .seconds(1) else { return }
    lastCounterLog = now
    if underruns > 0 {
      logger.warning("Playback underrun: \(underruns) cycle(s) filled with silence")
    }
    if droppedFrames > 0 {
      logger.warning("Output queue full: dropped \(droppedFrames) frame(s)")
    }
    if skippedCycles > 0 {
      logger.warning("Render state busy: skipped \(skippedCycles) input cycle(s)")
    }
    underruns = 0
    droppedFrames = 0
    skippedCycles = 0
  }
}
