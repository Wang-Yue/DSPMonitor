// The control side of the engine.
//
// All lifecycle decisions happen here, on the actor: starting and stopping
// sessions, hot-reloading pipelines, reacting to push-based device watcher
// events, and a ~500 ms housekeeping timer that turns the atomics published by
// the IO threads (render heartbeat, faults, counters) into state changes and
// log lines.

import DSPAudio
import DSPBackend
import DSPConfig
import DSPLogging
import DSPPipeline
import Foundation

public actor SwiftDSPEngine {
  private let logger = Logger(label: "dsp.engine")
  private let backend: any AudioBackend
  /// Shared by every session, so volume and mute survive restarts.
  private let processingParams = ProcessingParameters()
  private static let monitorInterval: Duration = .milliseconds(500)
  private static let monitorLeeway: Duration = .milliseconds(50)

  private var session: EngineSession?
  private var autoSampleRate = false
  private var lastStopReason: ProcessingStopReason?
  private var monitorTask: Task<Void, Never>?
  /// One per side, so each keeps its FFT setup and binning plan.
  private let captureAnalyzer = SpectrumAnalyzer()
  private let playbackAnalyzer = SpectrumAnalyzer()

  // Stall watchdog: no capture IO cycle for `stallTimeout` means stalled.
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

  public func setConfig(json: String) async throws {
    logger.info("Set config: \(json)")
    let parsed: DSPConfiguration
    // An invalid config is rejected without touching a running session:
    // with live editing, a half-typed value must not cut the audio.
    do {
      parsed = try ConfigLoader.parse(json: json)
    } catch {
      logger.error("Rejected config: \(error)")
      throw AudioBackendError.configParse(message: "\(error)")
    }

    let isAutoRate = parsed.devices.samplerate == 0
    var effectiveConfig = parsed
    if isAutoRate {
      effectiveConfig.devices.samplerate = session?.config.devices.samplerate ?? 48000
    }

    if let session, isAutoRate == autoSampleRate {
      let change = ConfigChange.between(session.config, effectiveConfig)
      if change == .none {
        logger.info("No changes in config")
        return
      }
      if change < .devices {
        do {
          try session.reload(effectiveConfig, change: change)
          logger.info("Config change (\(change)): pipeline rebuilt without audio-device restart")
        } catch {
          logger.error("Rejected config: \(error)")
          throw AudioBackendError.configParse(message: "\(error)")
        }
        return
      }
      logger.info("Config change (devices): restarting session")
    }

    self.autoSampleRate = isAutoRate
    end(.none)
    do {
      session = try EngineSession(
        backend: backend,
        config: effectiveConfig,
        processingParams: processingParams,
        autoSampleRate: isAutoRate,
        onDeviceEvent: { [weak self] in
          Task { await self?.poll() }
        })
    } catch {
      throw AudioBackendError.commandSend(message: "\(error)")
    }
    lastStopReason = nil
    stalled = false
    lastCycles = 0
    lastProgress = .now
    startMonitor()
    logger.info(
      "DSP engine started: \(effectiveConfig.devices.samplerate)Hz\(isAutoRate ? " (auto)" : ""), chunk=\(effectiveConfig.devices.chunksize)"
    )
  }

  public func stop() {
    if session != nil { end(.none) }
  }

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
      return StateUpdate(state: .inactive, stopReason: lastStopReason ?? .none)
    }
    let state: ProcessingState =
      stalled ? .stalled : session.render.isPaused ? .paused : .running
    return StateUpdate(state: state, stopReason: .none)
  }

  public func getAvailableDevices(backend: String, input: Bool) -> [AudioDevice] {
    guard backend.lowercased() == self.backend.name.lowercased() else { return [] }
    // Capture taps an output device, so both lists are output devices.
    return self.backend.outputDeviceNames().map(AudioDevice.init(name:))
  }

  public func getDeviceCapabilities(backend: String, device: String, isCapture: Bool)
    -> AudioDeviceDescriptor?
  {
    guard backend.lowercased() == self.backend.name.lowercased() else { return nil }
    return self.backend.describeDevice(name: device, isCapture: isCapture)
  }

  // MARK: Telemetry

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
      bins: Int(nBins), sampleRate: session.config.devices.samplerate)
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

  /// Tear down the running session (if any) and remember why.
  private func end(_ reason: ProcessingStopReason) {
    monitorTask?.cancel()
    monitorTask = nil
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
    monitorTask?.cancel()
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

  /// One monitor tick: react to device events, faults, and stalls.
  private func poll() {
    guard let session else { return }

    if let rate = session.capture.watcher.rateChange {
      let newRate = Int(rate.rounded())
      if autoSampleRate && newRate > 0 {
        logger.info("Capture rate changed to \(newRate) Hz; adapting DSP pipeline and playback")
        var updated = session.config
        updated.devices.samplerate = newRate
        end(.none)
        do {
          self.session = try EngineSession(
            backend: backend,
            config: updated,
            processingParams: processingParams,
            autoSampleRate: true,
            onDeviceEvent: { [weak self] in
              Task { await self?.poll() }
            })
          lastStopReason = nil
          stalled = false
          lastCycles = 0
          lastProgress = .now
          startMonitor()
        } catch {
          logger.error("Failed to switch sample rate to \(newRate) Hz: \(error)")
          end(.captureFormatChange(newRate))
        }
        return
      }
      logger.info("Capture device rate changed to \(rate) Hz; stopping engine")
      return end(.captureFormatChange(newRate))
    }
    if let rate = session.playback.watcher.rateChange {
      logger.info("Playback device rate changed to \(rate) Hz; stopping engine")
      return end(.playbackFormatChange(Int(rate.rounded())))
    }
    if !session.capture.watcher.isAlive {
      logger.error("Capture device disconnected")
      return end(.captureError("Capture device disconnected"))
    }
    if !session.playback.watcher.isAlive {
      logger.error("Playback device disconnected")
      return end(.playbackError("Playback device disconnected"))
    }
    if let fault = session.render.takeFault() {
      logger.error("Processing error: \(fault)")
      return end(.unknownError(fault.description))
    }

    session.render.collectRetired()
    checkStall(cycles: session.render.cycles)
    logCounters(session)
  }

  private func checkStall(cycles: Int) {
    let now = ContinuousClock.now
    if cycles != lastCycles {
      lastCycles = cycles
      lastProgress = now
      if stalled {
        stalled = false
        logger.info("Capture recovered from stall")
      }
    } else if !stalled, now - lastProgress >= Self.stallTimeout {
      stalled = true
      logger.warning("Capture device stalled — no data for \(Self.stallTimeout)")
    }
  }

  /// Log non-zero glitch counters at most once a second.
  private func logCounters(_ session: EngineSession) {
    underruns += session.playback.playbackState.takeUnderruns()
    droppedFrames += session.render.takeDroppedFrames()
    skippedCycles += session.render.takeSkippedCycles()
    let now = ContinuousClock.now
    guard now - lastCounterLog >= .seconds(1) else { return }
    lastCounterLog = now
    if underruns > 0 {
      logger.warning("Playback underrun: \(underruns) cycle(s) filled with silence")
    }
    if droppedFrames > 0 {
      logger.warning("Playback FIFO full: dropped \(droppedFrames) frame(s)")
    }
    if skippedCycles > 0 {
      logger.warning("Render state busy: skipped \(skippedCycles) capture cycle(s)")
    }
    underruns = 0
    droppedFrames = 0
    skippedCycles = 0
  }
}
