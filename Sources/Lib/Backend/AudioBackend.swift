// Abstract audio backend interface.
//
// `DSPBackend` is platform-independent so `DSPEngine` can be built and
// tested without linking Apple's `CoreAudio` or `AudioToolbox`. Concrete
// backends (such as `DSPCoreAudio`) implement these protocols for a
// specific OS audio API.

import DSPAudio
import DSPConfig

/// Non-copyable, zero-allocation view of one capture IO cycle's input buffers.
///
/// Every channel is exposed as interleaved `Float` samples via `withChannel`.
/// Because the view is `~Copyable` and only ever lent to callbacks
/// (`borrowing`), it cannot outlive the IO cycle that produced it.
@safe
public struct InputBuffers: ~Copyable {
  public typealias ChannelReader = (
    _ context: UnsafeRawPointer,
    _ channelOffset: Int,
    _ channel: Int,
    _ body: (_ interleaved: Span<Float>, _ stride: Int, _ lane: Int) -> Void
  ) -> Bool

  public let frames: Int
  private let context: UnsafeRawPointer
  private let channelOffset: Int
  private let reader: ChannelReader

  public init(
    frames: Int,
    context: UnsafeRawPointer,
    channelOffset: Int = 0,
    reader: @escaping ChannelReader
  ) {
    self.frames = frames
    unsafe self.context = unsafe context
    self.channelOffset = channelOffset
    unsafe self.reader = unsafe reader
  }

  /// Call `body` with the samples of `channel` as `(interleaved, stride,
  /// lane)`: frame `i` is `interleaved[i * stride + lane]`. Returns `false`
  /// (without calling `body`) if the channel does not exist.
  @discardableResult
  public func withChannel(
    _ channel: Int, _ body: (_ interleaved: Span<Float>, _ stride: Int, _ lane: Int) -> Void
  ) -> Bool {
    unsafe reader(context, channelOffset, channel, body)
  }
}

/// Shared state between the engine and the playback IO thread.
public protocol AudioPlaybackState: AnyObject, Sendable {
  /// While paused the device plays silence and queued audio is dropped.
  var isPaused: Bool { get set }

  /// Underruns since the last call.
  func takeUnderruns() -> Int
}

/// Watches a running audio device for sample-rate changes or disconnects.
public protocol AudioDeviceWatcher: AnyObject {
  /// New sample rate if the device switched away from its expected rate.
  var rateChange: Double? { get }

  /// `false` once the device has been disconnected.
  var isAlive: Bool { get }
}

/// Captures audio from an output/loopback device and delivers each cycle's
/// frames to an IO callback.
public protocol AudioCaptureStream: AnyObject {
  var watcher: any AudioDeviceWatcher { get }
  func start() throws(BackendError)
  func stop()
}

/// Plays processed audio from `ring` onto an output device.
public protocol AudioPlaybackStream: AnyObject {
  var watcher: any AudioDeviceWatcher { get }
  var ring: SampleRing { get }
  var playbackState: any AudioPlaybackState { get }
  func start() throws(BackendError)
  func stop()
}

/// Opaque handle for a system audio device list change subscription.
public protocol AudioDeviceListWatcher: AnyObject, Sendable {}

/// Platform-specific audio I/O backend used by `SwiftDSPEngine`.
public protocol AudioBackend: Sendable {
  /// Identifier matched against configuration backend names (e.g. `"coreaudio"`).
  var name: String { get }

  /// Names of available output devices.
  func outputDeviceNames() -> [String]

  /// Capabilities (channel count, supported sample rates) of `deviceName`.
  func describeDevice(name: String, isCapture: Bool) -> AudioDeviceDescriptor?

  func makeCaptureStream(
    deviceName: String?,
    channels: Int,
    sampleRate: Int,
    autoSampleRate: Bool,
    chunkSize: Int,
    onDeviceEvent: (@Sendable () -> Void)?,
    onInput: @escaping @Sendable (borrowing InputBuffers) -> Void
  ) throws(BackendError) -> any AudioCaptureStream

  func makePlaybackStream(
    deviceName: String?,
    channels: Int,
    sampleRate: Int,
    chunkSize: Int,
    onDeviceEvent: (@Sendable () -> Void)?
  ) throws(BackendError) -> any AudioPlaybackStream

  func makeDeviceListWatcher(
    _ handler: @escaping @Sendable () -> Void
  ) -> any AudioDeviceListWatcher
}
