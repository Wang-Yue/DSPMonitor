// Capture (system-audio tap) and playback streams.
//
// Both run a block-based IOProc directly on the HAL's real-time IO thread.
// The IO blocks only touch `Sendable` state — the caller's `@Sendable`
// handler, a lock-free `SampleRing`, and atomics — and never allocate, lock,
// log, or make system calls.

import CoreAudio
import DSPAudio
import DSPBackend
import DSPConfig
import DSPLogging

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

/// Ask for `chunkSize`-frame IO buffers; the device may pick another size,
/// which only changes latency.
private func requestBufferSize(_ device: AudioDeviceID, _ chunkSize: Int, scope: CoreAudioScope) {
  if !CoreAudioDevice.setBufferFrameSize(device, chunkSize, scope: scope) {
    logger.warning("Device refused a buffer size of \(chunkSize) frames")
  }
}

/// The format an output device runs at.
func deviceFormat(of device: AudioDeviceID) -> StreamFormat? {
  guard let rate = CoreAudioDevice.nominalSampleRate(device) else { return nil }
  let format = StreamFormat(
    sampleRate: Int(rate.rounded()),
    channels: CoreAudioDevice.channelCount(of: device, scope: .output))
  return format.isValid ? format : nil
}

// MARK: - Stream

/// An output device processed in place. A process tap captures what the
/// system plays to it, inside a private aggregate device whose main
/// sub-device is the output device itself. One IOProc on the aggregate
/// gets the tapped audio and the device's output buffers in the same call:
/// the engine processes the cycle, and the result is played in that cycle.
/// The tap mutes the original, so only the processed signal is heard.
///
/// It runs at the device's own format; nothing here changes it.
public final class CoreAudioStream: AudioStream {
  public let format: StreamFormat
  private let watcher: DeviceWatcher
  // Declared before `tap` so it is torn down first.
  private let ioProc: IOProc
  private let tap: CoreAudioTap

  init(
    deviceName: String?, format: StreamFormat, chunkSize: Int, output: PlaybackQueue,
    onEvent: @escaping @Sendable () -> Void,
    onInput: @escaping @Sendable (borrowing InputBuffers) -> Void
  ) throws(BackendError) {
    guard let device = CoreAudioDevice.deviceID(forName: deviceName, scope: .output) else {
      throw .deviceNotFound("Output device '\(deviceName ?? "default")' not found")
    }
    self.format = format
    // Watch first, so a change during setup is not missed.
    watcher = DeviceWatcher(device: device, onEvent: onEvent)
    let tap = try CoreAudioTap(deviceName: deviceName, channels: format.channels)
    let aggregate = tap.aggregateDeviceID
    // The aggregate takes the tapped device's rate; the pipeline was built
    // for `format`, so they must agree.
    let rate = Double(format.sampleRate)
    let rateMatches = CoreAudioDevice.waitFor(seconds: 0.5) {
      CoreAudioDevice.nominalSampleRate(aggregate).map { abs($0 - rate) < 0.5 } ?? false
    }
    guard rateMatches else {
      throw .initializationFailed("Tap aggregate device did not run at \(format.sampleRate) Hz")
    }
    requestBufferSize(aggregate, chunkSize, scope: .output)
    ioProc = try IOProc(device: aggregate, channelOffset: tap.channelOffset) { input, buffers in
      onInput(input)
      Self.play(buffers, from: output)
    }
    self.tap = tap
  }

  deinit { stop() }

  public var formatChange: StreamFormat? {
    guard let current = watcher.currentFormat, current != format else { return nil }
    return current
  }

  public var isAlive: Bool { watcher.isAlive }

  public var systemVolume: SystemVolume? { watcher.volume?.reading }

  public func start() throws(BackendError) { try ioProc.start() }

  public func stop() {
    ioProc.stop()
    watcher.dispose()
  }

  /// IO thread: copy the cycle the engine just queued into the device's
  /// buffers, or silence if there is none.
  private static func play(_ output: borrowing OutputBuffers, from queue: PlaybackQueue) {
    let frames = output.frames
    guard queue.beginCycle(frames: frames) else {
      output.silence()
      return
    }
    let ring = queue.ring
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
