// Capture (system-audio tap) and playback streams.
//
// Both run a block-based IOProc directly on the HAL's real-time IO thread.
// The IO blocks only touch `Sendable` state — the caller's `@Sendable`
// handler, a lock-free `SampleRing`, and atomics — and never allocate, lock,
// log, or make system calls.

import CoreAudio
import DSPAudio
import DSPBackend
import DSPLogging
import Synchronization

private let logger = Logger(label: "dsp.backend")

/// Device queries for the app: the tap source and the playback sink are
/// output devices; measurement also needs input devices.
public enum AudioDevices {
  public static func outputDeviceNames() -> [String] {
    CoreAudioDevice.devices(scope: .output).map(\.name)
  }

  /// Names of the devices with at least one stream in the given direction.
  public static func deviceNames(input: Bool) -> [String] {
    CoreAudioDevice.devices(scope: input ? .input : .output).map(\.name)
  }

  /// The named device, or the system default for that direction when
  /// `name` is `nil` or empty.
  public static func deviceID(named name: String?, input: Bool) -> AudioDeviceID? {
    CoreAudioDevice.deviceID(forName: name, scope: input ? .input : .output)
  }

  /// Total channel count of the device's streams in the given direction.
  public static func channelCount(of device: AudioDeviceID, input: Bool) -> Int {
    CoreAudioDevice.channelCount(of: device, scope: input ? .input : .output)
  }

  public static func nominalSampleRate(of device: AudioDeviceID) -> Double? {
    CoreAudioDevice.nominalSampleRate(device)
  }
}

/// Put `device` at `rate` and ask for `chunkSize`-frame IO buffers. A rate
/// mismatch is fatal because the IOProc path does no rate conversion.
private func configure(
  _ device: AudioDeviceID, rate: Int, chunkSize: Int, scope: CoreAudioScope, role: String
) throws(BackendError) {
  guard CoreAudioDevice.setNominalSampleRate(device, Double(rate)) else {
    let actual = CoreAudioDevice.nominalSampleRate(device).map { "\(Int($0)) Hz" } ?? "unknown"
    throw .initializationFailed("\(role) device cannot run at \(rate) Hz (it is at \(actual))")
  }
  if !CoreAudioDevice.setBufferFrameSize(device, chunkSize, scope: scope) {
    logger.warning("\(role) device refused a buffer size of \(chunkSize) frames")
  }
}

// MARK: - Capture

/// Captures what an output device is playing, through a process tap.
public final class CaptureStream: AudioCaptureStream {
  /// Watches the tapped output device.
  public let deviceWatcher: DeviceWatcher
  public var watcher: any AudioDeviceWatcher { deviceWatcher }
  // Declared before `tap` so it is torn down first.
  private let ioProc: IOProc
  private let tap: CoreAudioTap

  /// - Parameter onInput: called on the IO thread with each cycle's tapped
  ///   channels, numbered from 0.
  public init(
    deviceName: String?, channels: Int, sampleRate: Int, chunkSize: Int,
    onDeviceEvent: (@Sendable () -> Void)? = nil,
    onInput: @escaping @Sendable (borrowing InputBuffers) -> Void
  ) throws(BackendError) {
    guard let target = CoreAudioDevice.deviceID(forName: deviceName, scope: .output) else {
      throw .deviceNotFound("Capture device '\(deviceName ?? "default")' not found")
    }
    try configure(target, rate: sampleRate, chunkSize: chunkSize, scope: .output, role: "Capture")

    let tap = try CoreAudioTap(deviceName: deviceName, channels: channels)
    let aggregate = tap.aggregateDeviceID
    let rateMatches = CoreAudioDevice.waitFor(seconds: 0.5) {
      CoreAudioDevice.nominalSampleRate(aggregate).map { abs($0 - Double(sampleRate)) < 0.5 }
        ?? false
    }
    guard rateMatches else {
      throw .initializationFailed("Capture aggregate device did not switch to \(sampleRate) Hz")
    }
    CoreAudioDevice.setBufferFrameSize(aggregate, chunkSize, scope: .input)

    let offset = tap.channelOffset
    self.ioProc = try IOProc(device: aggregate, channelOffset: offset, input: onInput)
    self.tap = tap
    self.deviceWatcher = DeviceWatcher(
      device: target, expectedRate: Double(sampleRate), onEvent: onDeviceEvent)
  }

  deinit { stop() }

  public func start() throws(BackendError) { try ioProc.start() }

  /// Stop capturing; `onInput` is not called again once this returns.
  public func stop() {
    ioProc.stop()
    deviceWatcher.dispose()
  }
}

// MARK: - Playback

/// Flags shared between the engine and the playback IO thread.
public final class PlaybackState: AudioPlaybackState {
  private let paused = Atomic<Bool>(false)
  private let primed = Atomic<Bool>(false)
  private let underruns = Atomic<Int>(0)

  public init() {}

  /// While paused the device plays silence and queued audio is dropped.
  public var isPaused: Bool {
    get { paused.load(ordering: .relaxed) }
    set { paused.store(newValue, ordering: .relaxed) }
  }

  /// Underruns since the last call.
  public func takeUnderruns() -> Int { underruns.exchange(0, ordering: .relaxed) }

  fileprivate func render(_ output: borrowing OutputBuffers, from ring: SampleRing) {
    let frames = output.frames
    if isPaused {
      ring.drain()
      output.silence()
      return
    }
    // Play whole cycles only: a partial cycle would chop the waveform.
    guard ring.availableToRead >= frames else {
      if primed.load(ordering: .relaxed) { underruns.wrappingAdd(1, ordering: .relaxed) }
      output.silence()
      return
    }
    primed.store(true, ordering: .relaxed)
    let ringChannels = ring.channels
    output.forEach { samples, channels, firstChannel in
      let count = min(frames, samples.count / channels)
      for lane in 0..<channels {
        let channel = firstChannel + lane
        if channel < ringChannels {
          ring.read(channel: channel, frames: count, into: &samples, stride: channels, lane: lane)
        } else {
          for frame in 0..<count { samples[frame * channels + lane] = 0 }
        }
      }
    }
    ring.consume(frames)
  }
}

/// Plays the contents of a `SampleRing` on an output device.
public final class PlaybackStream: AudioPlaybackStream {
  public let deviceWatcher: DeviceWatcher
  public var watcher: any AudioDeviceWatcher { deviceWatcher }
  /// The FIFO the engine fills with processed audio.
  public let ring: SampleRing
  public let state = PlaybackState()
  public var playbackState: any AudioPlaybackState { state }
  private let ioProc: IOProc

  public init(
    deviceName: String?, channels: Int, sampleRate: Int, chunkSize: Int,
    onDeviceEvent: (@Sendable () -> Void)? = nil
  )
    throws(BackendError)
  {
    guard let device = CoreAudioDevice.deviceID(forName: deviceName, scope: .output) else {
      throw .deviceNotFound("Playback device '\(deviceName ?? "default")' not found")
    }
    try configure(device, rate: sampleRate, chunkSize: chunkSize, scope: .output, role: "Playback")

    let ring = SampleRing(channels: channels, minimumFrames: chunkSize * 8)
    let state = self.state
    self.ring = ring
    self.ioProc = try IOProc(device: device) { output in
      state.render(output, from: ring)
    }
    self.deviceWatcher = DeviceWatcher(
      device: device, expectedRate: Double(sampleRate), onEvent: onDeviceEvent)
  }

  deinit { stop() }

  public func start() throws(BackendError) { try ioProc.start() }

  public func stop() {
    ioProc.stop()
    deviceWatcher.dispose()
  }
}
