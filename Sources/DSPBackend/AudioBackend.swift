// Abstract audio backend interface.
//
// `DSPBackend` is platform-independent so `DSPEngine` can be built and
// tested without linking any OS audio API. A backend processes one output
// device: it delivers what is about to be played on it to the engine
// (`onInput`) and plays what the engine queued (`PlaybackQueue`) in its
// place, at the device's own format. How it gets there is the backend's
// business: CoreAudio taps the device and plays to it from a second IOProc;
// PipeWire runs a filter node in front of it, where input and output
// arrive in the same graph cycle.

import DSPAudio
import DSPConfig
import Synchronization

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

/// Processed audio waiting to be played, and the playback flags the
/// engine shares with the device's IO thread.
///
/// The engine's render thread writes `ring`; the backend's output callback
/// calls `beginCycle(frames:)` and, when it returns `true`, reads exactly
/// `frames` frames of every channel and consumes them.
public final class PlaybackQueue: Sendable {
  public let ring: SampleRing
  private let paused = Atomic<Bool>(false)
  private let primed = Atomic<Bool>(false)
  private let underruns = Atomic<Int>(0)

  /// Room for 8 chunks: a full chunk can land while the device is still
  /// playing the previous ones.
  public init(channels: Int, chunkSize: Int) {
    ring = SampleRing(channels: channels, minimumFrames: chunkSize * 8)
  }

  /// While paused the device plays silence and queued audio is dropped.
  public var isPaused: Bool {
    get { paused.load(ordering: .relaxed) }
    set { paused.store(newValue, ordering: .relaxed) }
  }

  /// Underruns since the last call.
  public func takeUnderruns() -> Int { underruns.exchange(0, ordering: .relaxed) }

  /// IO thread: whether this cycle can be played from the ring. `false`
  /// means play silence. Whole cycles only: a partial cycle would chop the
  /// waveform. An empty ring before the first full cycle is the queue
  /// filling up, not an underrun.
  public func beginCycle(frames: Int) -> Bool {
    if isPaused {
      ring.drain()
      return false
    }
    guard ring.availableToRead >= frames else {
      if primed.load(ordering: .relaxed) { underruns.wrappingAdd(1, ordering: .relaxed) }
      return false
    }
    primed.store(true, ordering: .relaxed)
    return true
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

/// How the engine cuts the device's IO cycles into processing chunks.
public enum Chunking: Equatable, Sendable {
  /// Gather the input into chunks of exactly this many frames. The backend
  /// asks the device for cycles of that size.
  case fixed(Int)
  /// Process every cycle as it arrives, in pieces of at most `frames`:
  /// the size the audio system says it runs at. Cycles up to `maxFrames`
  /// must fit the playback queue.
  case cycles(frames: Int, maxFrames: Int)

  /// Frames per processing chunk: what the pipeline is built for.
  public var frames: Int {
    switch self {
    case .fixed(let frames), .cycles(let frames, _): frames
    }
  }

  /// For a backend that asked the device for `requested`-frame cycles:
  /// fixed chunks if it `granted` that size (or won't say), else its
  /// cycles, with room in the playback queue for either size.
  public static func requested(_ requested: Int, granted: Int?) -> Chunking {
    guard let granted, granted != requested else { return .fixed(requested) }
    return .cycles(frames: granted, maxFrames: max(requested, granted))
  }

  /// The longest cycle the playback queue must hold.
  public var maxFrames: Int {
    switch self {
    case .fixed(let frames): frames
    case .cycles(let frames, let maxFrames): max(frames, maxFrames)
    }
  }
}

extension AudioBackend {
  public func chunking(deviceName: String?, configured: Int?) -> Chunking {
    .fixed(configured ?? DeviceSettings.defaultChunkSize)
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

  /// How to chunk `deviceName`'s cycles; `configured` is the
  /// configuration's chunk size, if it sets one. By default, fixed chunks
  /// of that size.
  func chunking(deviceName: String?, configured: Int?) -> Chunking

  /// Open `deviceName` for processing at `format` (from `currentFormat`).
  /// `chunkSize` is `chunking(...).frames`.
  ///
  /// - Parameters:
  ///   - output: where the engine queues processed audio.
  ///   - onEvent: called (on any thread) when the device format, liveness
  ///     or system volume may have changed.
  ///   - onInput: called on the IO thread with each cycle's input, before
  ///     that cycle's output is taken from `output`.
  func openStream(
    deviceName: String?,
    format: StreamFormat,
    chunkSize: Int,
    output: PlaybackQueue,
    onEvent: @escaping @Sendable () -> Void,
    onInput: @escaping @Sendable (borrowing InputBuffers) -> Void
  ) throws(BackendError) -> any AudioStream

  func makeDeviceListWatcher(
    _ handler: @escaping @Sendable () -> Void
  ) -> any AudioDeviceListWatcher
}
