// Abstract audio backend interface.
//
// `DSPBackend` is platform-independent so `DSPEngine` can be built and
// tested without linking any OS audio API. A backend processes one output
// device: each IO cycle it hands the engine what is about to be played on
// it and the device's output buffers in the same call (`onCycle`), and the
// engine writes the processed cycle in its place, at the device's own
// format. How it gets there is the backend's business: CoreAudio taps the
// device inside an aggregate whose one IOProc reads the tap and writes the
// device; PipeWire runs a filter node in front of it, where input and
// output arrive in the same graph cycle.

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

/// Non-copyable, zero-allocation view of one IO cycle's output buffers.
///
/// Every sample is silent when the engine gets the view; it writes the
/// channels it plays through `withChannel`. Like `InputBuffers`, it is only
/// lent to callbacks, so it cannot outlive its IO cycle.
@safe
public struct OutputBuffers: ~Copyable {
  public typealias ChannelWriter = (
    _ context: UnsafeMutableRawPointer,
    _ channel: Int,
    _ body: (_ interleaved: inout MutableSpan<Float>, _ stride: Int, _ lane: Int) -> Void
  ) -> Bool

  /// Frames to play this cycle; 0 when there is nowhere to play them.
  public let frames: Int
  private let context: UnsafeMutableRawPointer?
  private let writer: ChannelWriter?

  public init(frames: Int, context: UnsafeMutableRawPointer, writer: @escaping ChannelWriter) {
    self.frames = frames
    unsafe self.context = unsafe context
    unsafe self.writer = unsafe writer
  }

  /// No output: the cycle is processed but not played.
  public init() {
    frames = 0
    unsafe context = nil
    unsafe writer = nil
  }

  /// Call `body` with the samples of `channel` as `(interleaved, stride,
  /// lane)`: frame `i` is `interleaved[i * stride + lane]`, for `i` below
  /// `frames`. Returns `false` (without calling `body`) if the channel does
  /// not exist.
  @discardableResult
  public func withChannel(
    _ channel: Int,
    _ body: (_ interleaved: inout MutableSpan<Float>, _ stride: Int, _ lane: Int) -> Void
  ) -> Bool {
    guard let context = unsafe context, let writer = unsafe writer else { return false }
    return unsafe writer(context, channel, body)
  }
}

/// One output device opened for processing.
///
/// Created stopped. All members are called from the engine's actor; only
/// the closures handed to `AudioBackend.openStream` run on IO threads.
public protocol AudioStream: AnyObject {
  /// The format the stream was opened at, or last moved to with `follow`.
  var format: StreamFormat { get }

  /// The device's current format, if it moved away from `format`. Polled
  /// by the engine; `onEvent` asks for an early poll.
  var formatChange: StreamFormat? { get }

  /// `false` once the device is gone (unplugged, or the node removed).
  var isAlive: Bool { get }

  /// `true` while no IO cycles are expected (e.g. the device is suspended
  /// because nothing plays), so their absence is not a stall.
  var isIdle: Bool { get }

  func start() throws(BackendError)

  /// Stop audio; no IO callback runs once this returns. Idempotent.
  func stop()

  /// Keep running at `newFormat` (from `formatChange`) without reopening
  /// the device, if the backend can. The engine then feeds the stream a
  /// pipeline built for the new rate. Returns `false` if the stream must be
  /// reopened instead.
  func follow(_ newFormat: StreamFormat) -> Bool

  /// The device's volume in the operating system's mixer, or nil if it
  /// has no volume control (then the main fader cannot follow it). Only
  /// read: the engine never sets it. `onEvent` asks for an early poll when
  /// it changes.
  var systemVolume: SystemVolume? { get }
}

extension AudioStream {
  public var isIdle: Bool { false }

  public func follow(_ newFormat: StreamFormat) -> Bool { false }

  public var systemVolume: SystemVolume? { nil }
}

extension AudioBackend {
  public func chunkSize(deviceName: String?, configured: Int?) -> Int {
    configured ?? DeviceSettings.defaultChunkSize
  }
}

/// Opaque handle for a system audio device list change subscription.
public protocol AudioDeviceListWatcher: AnyObject, Sendable {}

/// Platform-specific audio I/O backend used by `SwiftDSPEngine`.
public protocol AudioBackend: Sendable {
  /// Short identifier, for logs (e.g. `"coreaudio"`).
  var name: String { get }

  /// Names of the output devices that can be processed.
  func outputDeviceNames() -> [String]

  /// Channel counts and sample rates `deviceName` supports.
  func describeDevice(name: String) -> AudioDeviceDescriptor?

  /// The format `deviceName` (`nil` = default output) runs at now.
  func currentFormat(deviceName: String?) throws(BackendError) -> StreamFormat

  /// The frames per processing chunk for `deviceName`: the most the
  /// pipeline processes at once, and what it is built for. Every cycle is
  /// processed as it arrives, in pieces of at most this size. `configured`
  /// is the configuration's chunk size, if it sets one; by default, that
  /// size.
  func chunkSize(deviceName: String?, configured: Int?) -> Int

  /// Open `deviceName` for processing at `format` (from `currentFormat`).
  /// `chunkSize` is `chunkSize(deviceName:configured:)`.
  ///
  /// - Parameters:
  ///   - onEvent: called (on any thread) when the device format, liveness
  ///     or system volume may have changed.
  ///   - onCycle: called on the IO thread with each cycle's input and the
  ///     (silent) output buffers that cycle is played from.
  func openStream(
    deviceName: String?,
    format: StreamFormat,
    chunkSize: Int,
    onEvent: @escaping @Sendable () -> Void,
    onCycle: @escaping @Sendable (borrowing InputBuffers, borrowing OutputBuffers) -> Void
  ) throws(BackendError) -> any AudioStream

  func makeDeviceListWatcher(
    _ handler: @escaping @Sendable () -> Void
  ) -> any AudioDeviceListWatcher
}
