// DSPMonitor as a WirePlumber smart filter in front of one sink.
//
// Two streams share a `node.link-group`:
//
//   apps ──▶ [capture: Audio/Sink, filter.smart] ──▶ engine ──▶ [playback] ──▶ sink
//
// The capture stream is an `Audio/Sink` marked `filter.smart` with the sink
// as `filter.smart.target`, so WirePlumber routes everything meant for the
// sink (its default-sink streams and streams that pick it by name) through
// it. The playback stream (`PW_STREAM_FLAG_TRIGGER`) plays to the sink and
// only runs when the capture side triggers it, so input and output happen
// in the same graph cycle: the engine processes each cycle straight into
// the playback buffer, so it adds no latency.
//
// Both streams are planar F32 with the sink's channels and positions and
// no rate, so they run at whatever rate the graph runs at. When the graph
// changes rate the new `Format` arrives in `param_changed`; it is reported
// as `formatChange`, and the engine follows it without reopening.
//
// Thread rules: `process` callbacks run on PipeWire's data thread
// (`PW_STREAM_FLAG_RT_PROCESS`) and only touch the `FilterIO` fields set
// before connecting and atomics. State and
// format callbacks run on the loop thread.

import CPipeWire
import DSPAudio
import DSPBackend
import DSPConfig
import DSPLogging
import Foundation
import Synchronization

private let logger = Logger(label: "dsp.pipewire")

/// What the stream callbacks report to the control side.
final class FilterStatus: Sendable {
  /// Negotiated rate (0 = not negotiated yet).
  let rate = Atomic<Int>(0)
  let streaming = Atomic<Bool>(false)
  let failed = Atomic<Bool>(false)
}

/// Everything the stream callbacks need. Allocated once per stream; the
/// stream pointers are set before connecting and cleared only after
/// `pw_stream_destroy`, which waits for a running `process` to return.
@safe struct FilterIO {
  var capture: OpaquePointer?
  var playback: OpaquePointer?
  let channels: Int
  let status: FilterStatus
  let onCycle: @Sendable (borrowing InputBuffers, borrowing OutputBuffers) -> Void
  let onEvent: @Sendable () -> Void
}

@safe public final class PipeWireFilterStream: AudioStream {
  public private(set) var format: StreamFormat
  private let connection: PipeWireConnection
  private let target: PipeWireSink
  /// Opened as "the default sink": dies when the default moves elsewhere.
  private let followsDefault: Bool
  private let status = FilterStatus()
  private let io: UnsafeMutablePointer<FilterIO>
  private let captureHook: UnsafeMutablePointer<spa_hook> = unsafe .zeroed()
  private let playbackHook: UnsafeMutablePointer<spa_hook> = unsafe .zeroed()
  private let captureEvents = UnsafeMutablePointer<pw_stream_events>.allocate(capacity: 1)
  private let playbackEvents = UnsafeMutablePointer<pw_stream_events>.allocate(capacity: 1)
  private var observer: Int?

  init(
    connection: PipeWireConnection, target: PipeWireSink, followsDefault: Bool,
    format: StreamFormat,
    onEvent: @escaping @Sendable () -> Void,
    onCycle: @escaping @Sendable (borrowing InputBuffers, borrowing OutputBuffers) -> Void
  ) {
    self.connection = connection
    self.target = target
    self.followsDefault = followsDefault
    self.format = format
    unsafe io = .allocate(capacity: 1)
    unsafe io.initialize(
      to: FilterIO(
        capture: nil, playback: nil, channels: format.channels,
        status: status, onCycle: onCycle, onEvent: onEvent))
    unsafe dsp_pw_stream_events_init(captureEvents, streamStateChanged, streamParamChanged, captureProcess)
    unsafe dsp_pw_stream_events_init(playbackEvents, streamStateChanged, streamParamChanged, playbackProcess)
  }

  deinit {
    stop()
    unsafe io.deinitialize(count: 1)
    unsafe io.deallocate()
    unsafe captureHook.deallocate()
    unsafe playbackHook.deallocate()
    unsafe captureEvents.deallocate()
    unsafe playbackEvents.deallocate()
  }

  // MARK: AudioStream

  public var formatChange: StreamFormat? {
    let graph = connection.graph.snapshot
    let channels = graph.sinks[target.id]?.channels ?? format.channels
    let negotiated = status.rate.load(ordering: .relaxed)
    let current = StreamFormat(
      sampleRate: negotiated > 0 ? negotiated : format.sampleRate, channels: channels)
    return current == format ? nil : current
  }

  public var isAlive: Bool {
    if status.failed.load(ordering: .relaxed) { return false }
    let graph = connection.graph.snapshot
    if graph.isBroken { return false }
    guard let sink = graph.sinks[target.id], sink.name == target.name else { return false }
    if followsDefault, let name = graph.defaultSinkName, name != target.name,
      graph.sinks.values.contains(where: { $0.name == name })
    {
      return false
    }
    return true
  }

  /// The target sink's volume, as Sound Settings sets it. Read only.
  public var systemVolume: SystemVolume? {
    guard let volume = connection.graph.snapshot.sinks[target.id]?.volume else { return nil }
    return SystemVolume(volume: volume.decibels, muted: volume.muted)
  }

  /// Idle while nothing plays to the sink: the graph is suspended and no
  /// cycles run. That is not a stall.
  public var isIdle: Bool { !status.streaming.load(ordering: .relaxed) }

  public func start() throws(BackendError) {
    guard unsafe io.pointee.capture == nil else { return }
    let onEvent = unsafe io.pointee.onEvent
    observer = connection.graph.observe(onEvent)
    do {
      try connect()
    } catch {
      stop()
      throw error
    }
    logger.info("Filtering '\(target.description)' (\(target.name)), \(format.channels) channels")
  }

  public func stop() {
    if let observer {
      connection.graph.removeObserver(observer)
      self.observer = nil
    }
    unsafe connection.withLoop { _ in
      // Capture first: it triggers playback.
      if let capture = unsafe io.pointee.capture {
        unsafe spa_hook_remove(captureHook)
        unsafe pw_stream_destroy(capture)
        unsafe io.pointee.capture = nil
      }
      if let playback = unsafe io.pointee.playback {
        unsafe spa_hook_remove(playbackHook)
        unsafe pw_stream_destroy(playback)
        unsafe io.pointee.playback = nil
      }
    }
    status.streaming.store(false, ordering: .relaxed)
  }

  /// Only the rate can change under a running stream; the channel count
  /// is part of the nodes, which must be rebuilt.
  public func follow(_ newFormat: StreamFormat) -> Bool {
    guard newFormat.channels == format.channels else { return false }
    format = newFormat
    return true
  }

  // MARK: Setup

  private func connect() throws(BackendError) {
    let linkGroup = "\(dspMonitorLinkGroupPrefix)\(target.name)"
    let targetRule = Self.json(["node.name": target.name])
    let description = "DSPMonitor (\(target.description))"
    let capture: [(String, String)] = [
      ("media.class", "Audio/Sink"),
      ("media.type", "Audio"),
      ("node.name", "dspmonitor.input.\(target.name)"),
      ("node.description", description),
      ("node.link-group", linkGroup),
      ("node.virtual", "true"),
      ("filter.smart", "true"),
      ("filter.smart.name", "dspmonitor"),
      ("filter.smart.target", targetRule),
      (dspMonitorPIDKey, "\(getpid())"),
    ]
    let playback: [(String, String)] = [
      ("media.class", "Stream/Output/Audio"),
      ("media.type", "Audio"),
      ("node.name", "dspmonitor.output.\(target.name)"),
      ("node.description", description),
      ("node.link-group", linkGroup),
      // Let the sink suspend when nothing plays into the filter.
      ("node.passive", "true"),
      ("target.object", target.name),
      // Stay on this sink: if it goes away, the engine reopens.
      ("node.dont-reconnect", "true"),
      ("node.dont-fallback", "true"),
      ("stream.dont-remix", "true"),
    ]

    let positions = target.positions.map { unsafe dsp_pw_channel_position($0) }
    let positioned =
      positions.count == format.channels && !positions.contains(SPA_AUDIO_CHANNEL_UNKNOWN.rawValue)
    let common =
      PW_STREAM_FLAG_AUTOCONNECT.rawValue | PW_STREAM_FLAG_MAP_BUFFERS.rawValue
      | PW_STREAM_FLAG_RT_PROCESS.rawValue
    let channels = UInt32(format.channels)

    try unsafe connection.withLoop { (state) throws(BackendError) in
      let core = unsafe state.pointee.core
      guard let playbackStream = unsafe Self.makeStream(core, "dspmonitor-output", playback),
        let captureStream = unsafe Self.makeStream(core, "dspmonitor-input", capture)
      else { throw .initializationFailed("pw_stream_new failed") }
      unsafe io.pointee.playback = playbackStream
      unsafe io.pointee.capture = captureStream
      unsafe pw_stream_add_listener(playbackStream, playbackHook, playbackEvents, io)
      unsafe pw_stream_add_listener(captureStream, captureHook, captureEvents, io)

      var buffer = [UInt8](repeating: 0, count: 1024)
      let result: (Int32, Int32) = buffer.withUnsafeMutableBufferPointer { bytes in
        let pod = positions.withUnsafeBufferPointer { ids in
          unsafe dsp_pw_build_planar_format(
            bytes.baseAddress, UInt32(bytes.count), channels, positioned ? ids.baseAddress : nil)
        }
        // The capture side's buffers are dequeued in the playback side's
        // callback, not its own: that is what `ASYNC` declares.
        let input = unsafe dsp_pw_stream_connect(
          captureStream, 0, common | PW_STREAM_FLAG_ASYNC.rawValue, pod)
        let output = unsafe dsp_pw_stream_connect(
          playbackStream, 1, common | PW_STREAM_FLAG_TRIGGER.rawValue, pod)
        return (output, input)
      }
      guard result.0 >= 0, result.1 >= 0 else {
        throw .initializationFailed("pw_stream_connect failed: \(result.0), \(result.1)")
      }
    }
  }

  private static func makeStream(
    _ core: OpaquePointer, _ name: String, _ properties: [(String, String)]
  ) -> OpaquePointer? {
    guard let props = unsafe dsp_pw_properties_new_empty() else { return nil }
    for (key, value) in properties { unsafe pw_properties_set(props, key, value) }
    // `pw_stream_new` takes ownership of `props`, even on failure.
    return unsafe pw_stream_new(core, name, props)
  }

  private static func json(_ object: [String: String]) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    else { return "{}" }
    return String(decoding: data, as: UTF8.self)
  }
}

// MARK: - Callbacks

private let streamStateChanged:
  @convention(c) (UnsafeMutableRawPointer?, pw_stream_state, pw_stream_state, UnsafePointer<CChar>?)
    -> Void = { data, _, state, error in
    guard let io = unsafe data?.assumingMemoryBound(to: FilterIO.self) else { return }
    let status = unsafe io.pointee.status
    if state == PW_STREAM_STATE_ERROR {
      let message = unsafe error.map { unsafe String(cString: $0) } ?? "unknown error"
      logger.error("PipeWire stream error: \(message)")
      status.failed.store(true, ordering: .relaxed)
    }
    status.streaming.store(state == PW_STREAM_STATE_STREAMING, ordering: .relaxed)
    unsafe io.pointee.onEvent()
  }

private let streamParamChanged:
  @convention(c) (UnsafeMutableRawPointer?, UInt32, UnsafePointer<spa_pod>?) -> Void = {
    data, id, param in
    guard let io = unsafe data?.assumingMemoryBound(to: FilterIO.self),
      id == SPA_PARAM_Format.rawValue
    else { return }
    var rate: UInt32 = 0
    var channels: UInt32 = 0
    guard unsafe dsp_pw_parse_rate_channels(param, &rate, &channels) == 0, rate > 0 else { return }
    let status = unsafe io.pointee.status
    if status.rate.exchange(Int(rate), ordering: .relaxed) != Int(rate) {
      unsafe io.pointee.onEvent()
    }
  }

/// Capture side: start the playback side of this cycle, which does the work.
/// If it cannot run, recycle the input so the capture side does not stall.
private let captureProcess: @convention(c) (UnsafeMutableRawPointer?) -> Void = { data in
  guard let io = unsafe data?.assumingMemoryBound(to: FilterIO.self),
    let capture = unsafe io.pointee.capture, let playback = unsafe io.pointee.playback
  else { return }
  if unsafe pw_stream_trigger_process(playback) < 0 {
    while let buffer = unsafe pw_stream_dequeue_buffer(capture) {
      unsafe pw_stream_queue_buffer(capture, buffer)
    }
  }
}

/// Playback side, triggered by the capture side: process this cycle's
/// input straight into the playback buffer.
private let playbackProcess: @convention(c) (UnsafeMutableRawPointer?) -> Void = { data in
  guard let io = unsafe data?.assumingMemoryBound(to: FilterIO.self),
    let capture = unsafe io.pointee.capture, let playback = unsafe io.pointee.playback
  else { return }
  let channels = unsafe io.pointee.channels
  let outBuffer = unsafe pw_stream_dequeue_buffer(playback)
  let out = unsafe outBuffer?.pointee.buffer
  let requested = unsafe outBuffer.map { unsafe Int($0.pointee.requested) } ?? 0

  // Normally one input buffer. Any further one is processed, to keep the
  // filters continuous, but has nowhere to play.
  var played = false
  while let buffer = unsafe pw_stream_dequeue_buffer(capture) {
    if let spa = unsafe buffer.pointee.buffer {
      let input = unsafe makeInputBuffers(spa, channels: channels)
      if input.frames > 0 {
        if !played, let out = unsafe out {
          let frames = unsafe silence(out, channels: channels, frames: requested > 0 ? requested : input.frames)
          unsafe io.pointee.onCycle(input, makeOutputBuffers(out, frames: frames))
          played = true
        } else {
          unsafe io.pointee.onCycle(input, OutputBuffers())
        }
      }
    }
    unsafe pw_stream_queue_buffer(capture, buffer)
  }

  guard let outBuffer = unsafe outBuffer else { return }
  if !played, let out = unsafe out { _ = unsafe silence(out, channels: channels, frames: requested) }
  unsafe pw_stream_queue_buffer(playback, outBuffer)
}

// MARK: - Buffers

/// Read planar channel `channel` of the `spa_buffer` passed as `context`.
private func readPlanarChannel(
  context: UnsafeRawPointer,
  channelOffset: Int,
  channel: Int,
  body: (_ interleaved: Span<Float>, _ stride: Int, _ lane: Int) -> Void
) -> Bool {
  let buffer = unsafe context.assumingMemoryBound(to: spa_buffer.self)
  let index = UInt32(channel + channelOffset)
  guard let samples = unsafe dsp_pw_buffer_samples(buffer, index) else { return false }
  let count = Int(unsafe dsp_pw_buffer_frames(buffer, index))
  body(unsafe UnsafeBufferPointer(start: samples, count: count).span, 1, 0)
  return true
}

/// A view of a planar capture buffer. Its frame count is that of the
/// shortest channel, so every channel span covers it.
private func makeInputBuffers(_ buffer: UnsafeMutablePointer<spa_buffer>, channels: Int)
  -> InputBuffers
{
  let planes = min(channels, Int(unsafe buffer.pointee.n_datas))
  var frames = planes > 0 ? Int.max : 0
  for index in 0..<planes {
    frames = min(frames, Int(unsafe dsp_pw_buffer_frames(buffer, UInt32(index))))
  }
  return unsafe InputBuffers(
    frames: frames, context: UnsafeRawPointer(buffer), reader: readPlanarChannel)
}

/// Silence the first `frames` frames (as many as fit) of every plane of a
/// playback buffer and mark them written. Returns the frames that fit.
private func silence(_ buffer: UnsafeMutablePointer<spa_buffer>, channels: Int, frames: Int) -> Int {
  let planes = min(channels, Int(unsafe buffer.pointee.n_datas))
  var count = max(frames, 0)
  for index in 0..<planes {
    count = min(count, Int(unsafe dsp_pw_buffer_capacity(buffer, UInt32(index))))
  }
  for index in 0..<planes {
    guard let data = unsafe dsp_pw_buffer_output(buffer, UInt32(index)) else { continue }
    unsafe data.initialize(repeating: 0, count: count)
    unsafe dsp_pw_buffer_set_written(buffer, UInt32(index), UInt32(count))
  }
  return count
}

/// Write planar channel `channel` of the `spa_buffer` passed as `context`.
private func writePlanarChannel(
  context: UnsafeMutableRawPointer,
  channel: Int,
  body: (_ interleaved: inout MutableSpan<Float>, _ stride: Int, _ lane: Int) -> Void
) -> Bool {
  let buffer = unsafe context.assumingMemoryBound(to: spa_buffer.self)
  let index = UInt32(channel)
  guard let data = unsafe dsp_pw_buffer_output(buffer, index) else { return false }
  let count = Int(unsafe dsp_pw_buffer_capacity(buffer, index))
  var samples = unsafe UnsafeMutableBufferPointer(start: data, count: count).mutableSpan
  body(&samples, 1, 0)
  return true
}

/// A view of a planar playback buffer whose first `frames` frames are
/// silenced (see `silence`).
private func makeOutputBuffers(_ buffer: UnsafeMutablePointer<spa_buffer>, frames: Int) -> OutputBuffers {
  unsafe OutputBuffers(frames: frames, context: UnsafeMutableRawPointer(buffer), writer: writePlanarChannel)
}
