// PipeWire capture (virtual Audio/Sink) and playback (hardware output) streams.
//
// Both run a `pw_stream` on their own `pw_thread_loop`. The `process`
// callbacks execute on PipeWire's real-time thread and only touch `Sendable`
// state (the caller's `@Sendable` handler, `SampleRing`, and atomics).

import CPipeWire
import DSPAudio
import DSPBackend
import DSPLogging
import Foundation
import Synchronization

private let logger = Logger(label: "dsp.pipewire")

private func setProperty(
  _ props: UnsafeMutablePointer<pw_properties>, _ key: String, _ value: String
) {
  key.withCString { k in
    value.withCString { v in
      _ = unsafe pw_properties_set(props, k, v)
    }
  }
}

// MARK: - Device watcher

@safe
public final class PipeWireDeviceWatcher: AudioDeviceWatcher, Sendable {
  private let alive = Atomic<Bool>(true)
  private let detectedRate = Mutex<Double?>(nil)
  let expectedRate: Int
  private let onEvent: (@Sendable () -> Void)?

  init(expectedRate: Int, onEvent: (@Sendable () -> Void)?) {
    self.expectedRate = expectedRate
    self.onEvent = onEvent
  }

  public var rateChange: Double? {
    detectedRate.withLock { $0 }
  }

  public var isAlive: Bool {
    alive.load(ordering: .acquiring)
  }

  func markDisconnected() {
    let wasAlive = alive.exchange(false, ordering: .releasing)
    if wasAlive {
      onEvent?()
    }
  }

  func reportFormatRate(_ rate: Int) {
    guard rate > 0, rate != expectedRate else { return }
    let changed = detectedRate.withLock { current -> Bool in
      let next = Double(rate)
      if current == next { return false }
      current = next
      return true
    }
    if changed {
      onEvent?()
    }
  }
}

// MARK: - Capture stream

@safe
private struct CaptureContext {
  let channels: Int
  let onInput: @Sendable (borrowing InputBuffers) -> Void
  let watcher: PipeWireDeviceWatcher
  var rateTracker: PipeWireClientRateTracker?
  var stream: OpaquePointer?
}

@safe
private struct PipeWireRawAudioSlice {
  let base: UnsafePointer<Float>
  let sampleCount: Int
  let channels: Int
}

private func readPipeWireChannel(
  context: UnsafeRawPointer,
  channelOffset: Int,
  channel: Int,
  body: (_ interleaved: Span<Float>, _ stride: Int, _ lane: Int) -> Void
) -> Bool {
  let slice = unsafe context.assumingMemoryBound(to: PipeWireRawAudioSlice.self).pointee
  let target = channel + channelOffset
  guard target >= 0, target < slice.channels else { return false }
  let buffer = unsafe UnsafeBufferPointer(start: slice.base, count: slice.sampleCount)
  body(unsafe buffer.span, slice.channels, target)
  return true
}

private let captureStateChanged:
  @convention(c) (
    UnsafeMutableRawPointer?, pw_stream_state, pw_stream_state, UnsafePointer<CChar>?
  ) -> Void = { data, _, state, error in
    guard let data = unsafe data else { return }
    let ctx = unsafe data.assumingMemoryBound(to: CaptureContext.self).pointee
    if state == PW_STREAM_STATE_ERROR {
      let msg = unsafe error.map { unsafe String(cString: $0) } ?? "unknown error"
      logger.error("PipeWire capture stream error: \(msg)")
      ctx.watcher.markDisconnected()
    } else if state == PW_STREAM_STATE_PAUSED || state == PW_STREAM_STATE_STREAMING {
      ctx.rateTracker?.evaluate()
    }
  }

private let captureParamChanged:
  @convention(c) (UnsafeMutableRawPointer?, UInt32, UnsafePointer<spa_pod>?) -> Void = {
    data, id, param in
    guard let data = unsafe data, let param = unsafe param else { return }
    guard id == SPA_PARAM_Format.rawValue else { return }
    let ctx = unsafe data.assumingMemoryBound(to: CaptureContext.self).pointee
    var info = spa_audio_info_raw()
    if unsafe dsp_pw_parse_raw_format(param, &info) >= 0 {
      ctx.watcher.reportFormatRate(Int(info.rate))
    }
  }

private let captureProcess: @convention(c) (UnsafeMutableRawPointer?) -> Void = { data in
  guard let data = unsafe data else { return }
  let ctx = unsafe data.assumingMemoryBound(to: CaptureContext.self).pointee
  guard let stream = unsafe ctx.stream else { return }
  guard let buf = unsafe pw_stream_dequeue_buffer(stream) else { return }
  defer { unsafe pw_stream_queue_buffer(stream, buf) }

  guard let spaBuf = unsafe buf.pointee.buffer, unsafe spaBuf.pointee.n_datas > 0 else { return }
  let data0 = unsafe spaBuf.pointee.datas[0]
  guard let rawData = unsafe data0.data, let chunk = unsafe data0.chunk else { return }
  let byteCount = Int(unsafe chunk.pointee.size)
  let bytesPerFrame = ctx.channels * MemoryLayout<Float>.size
  guard byteCount > 0, bytesPerFrame > 0 else { return }

  let frames = byteCount / bytesPerFrame
  guard frames > 0 else { return }
  let floatPtr = unsafe rawData.advanced(by: Int(unsafe chunk.pointee.offset))
    .assumingMemoryBound(to: Float.self)
  var slice = unsafe PipeWireRawAudioSlice(
    base: floatPtr, sampleCount: frames * ctx.channels, channels: ctx.channels)
  withUnsafePointer(to: &slice) { slicePtr in
    let input = unsafe InputBuffers(
      frames: frames,
      context: UnsafeRawPointer(slicePtr),
      channelOffset: 0,
      reader: readPipeWireChannel)
    ctx.onInput(input)
  }
}

@safe
public final class PipeWireCaptureStream: AudioCaptureStream {
  public let deviceWatcher: PipeWireDeviceWatcher
  public var watcher: any AudioDeviceWatcher { deviceWatcher }

  private var threadLoop: OpaquePointer?
  private var stream: OpaquePointer?
  private var hook = unsafe spa_hook()
  private var events = pw_stream_events()
  private var contextPtr: UnsafeMutablePointer<CaptureContext>?
  private var rateTracker: PipeWireClientRateTracker?
  private var running = false

  public init(
    deviceName: String?,
    channels: Int,
    sampleRate: Int,
    autoSampleRate: Bool = false,
    chunkSize: Int,
    onDeviceEvent: (@Sendable () -> Void)? = nil,
    onInput: @escaping @Sendable (borrowing InputBuffers) -> Void
  ) throws(BackendError) {
    PipeWireRuntime.ensureInitialized()

    let watcher = PipeWireDeviceWatcher(expectedRate: sampleRate, onEvent: onDeviceEvent)
    self.deviceWatcher = watcher

    guard let tl = unsafe pw_thread_loop_new("dspmonitor-capture", nil) else {
      throw .initializationFailed("Failed to create PipeWire capture thread loop")
    }
    unsafe self.threadLoop = tl

    guard let props = unsafe dsp_pw_properties_new_empty() else {
      unsafe pw_thread_loop_destroy(tl)
      unsafe self.threadLoop = nil
      throw .initializationFailed("Failed to allocate PipeWire capture properties")
    }
    let sinkName =
      if let deviceName, !deviceName.isEmpty, deviceName != "default" {
        deviceName
      } else {
        "dspmonitor"
      }
    unsafe setProperty(props, PW_KEY_MEDIA_TYPE, "Audio")
    unsafe setProperty(props, PW_KEY_MEDIA_CATEGORY, "Sink")
    unsafe setProperty(props, PW_KEY_MEDIA_ROLE, "DSP")
    unsafe setProperty(props, PW_KEY_MEDIA_CLASS, "Audio/Sink")
    unsafe setProperty(props, PW_KEY_NODE_NAME, sinkName)
    unsafe setProperty(props, PW_KEY_NODE_DESCRIPTION, "DSPMonitor")
    unsafe setProperty(props, PW_KEY_NODE_VIRTUAL, "true")
    unsafe setProperty(props, PW_KEY_NODE_LATENCY, "\(chunkSize)/\(sampleRate)")

    let ctx = UnsafeMutablePointer<CaptureContext>.allocate(capacity: 1)
    unsafe ctx.initialize(
      to: CaptureContext(
        channels: channels, onInput: onInput, watcher: watcher, rateTracker: nil, stream: nil))
    unsafe self.contextPtr = ctx

    unsafe dsp_pw_stream_events_init(
      &events, captureStateChanged, captureParamChanged, captureProcess)

    guard let loop = unsafe pw_thread_loop_get_loop(tl),
      let stream = unsafe pw_stream_new_simple(loop, "dspmonitor-capture", props, &events, ctx)
    else {
      unsafe ctx.deinitialize(count: 1)
      unsafe ctx.deallocate()
      unsafe self.contextPtr = nil
      unsafe pw_thread_loop_destroy(tl)
      unsafe self.threadLoop = nil
      throw .initializationFailed("Failed to create PipeWire capture stream (is PipeWire running?)")
    }
    unsafe self.stream = stream
    unsafe ctx.pointee.stream = stream

    var podBuf = [UInt8](repeating: 0, count: 1024)
    let formatRate = autoSampleRate ? 0 : sampleRate
    let param = podBuf.withUnsafeMutableBytes { raw -> UnsafePointer<spa_pod>? in
      guard let base = unsafe raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
        return nil
      }
      return unsafe dsp_pw_build_f32_format(
        base, UInt32(raw.count), UInt32(formatRate), UInt32(channels))
    }
    guard let pod = unsafe param else {
      cleanup()
      throw .initializationFailed("Failed to build PipeWire capture audio format")
    }

    let flags =
      PW_STREAM_FLAG_AUTOCONNECT.rawValue | PW_STREAM_FLAG_MAP_BUFFERS.rawValue
      | PW_STREAM_FLAG_RT_PROCESS.rawValue
    let res = unsafe dsp_pw_stream_connect(stream, 0, flags, pod)
    guard res >= 0 else {
      cleanup()
      throw .initializationFailed("PipeWire capture stream connect failed (error \(res))")
    }

    if autoSampleRate,
      let tracker = unsafe PipeWireClientRateTracker(stream: stream, watcher: watcher)
    {
      self.rateTracker = tracker
      unsafe ctx.pointee.rateTracker = tracker
    }
  }

  deinit {
    stop()
    cleanup()
  }

  public func start() throws(BackendError) {
    guard !running, let tl = unsafe threadLoop else { return }
    let res = unsafe pw_thread_loop_start(tl)
    guard res == 0 else {
      throw .initializationFailed("Failed to start PipeWire capture thread loop (error \(res))")
    }
    running = true
  }

  public func stop() {
    guard running, let tl = unsafe threadLoop else { return }
    unsafe pw_thread_loop_stop(tl)
    running = false
  }

  private func cleanup() {
    rateTracker?.stop()
    rateTracker = nil
    if let ctx = unsafe contextPtr {
      unsafe ctx.pointee.rateTracker = nil
    }
    if let stream = unsafe stream {
      unsafe pw_stream_destroy(stream)
      unsafe self.stream = nil
    }
    if let tl = unsafe threadLoop {
      unsafe pw_thread_loop_destroy(tl)
      unsafe self.threadLoop = nil
    }
    if let ctx = unsafe contextPtr {
      unsafe ctx.deinitialize(count: 1)
      unsafe ctx.deallocate()
      unsafe self.contextPtr = nil
    }
  }
}

// MARK: - Playback stream

public final class PipeWirePlaybackState: AudioPlaybackState {
  private let paused = Atomic<Bool>(false)
  private let primed = Atomic<Bool>(false)
  private let underruns = Atomic<Int>(0)

  public init() {}

  public var isPaused: Bool {
    get { paused.load(ordering: .relaxed) }
    set { paused.store(newValue, ordering: .relaxed) }
  }

  public func takeUnderruns() -> Int { underruns.exchange(0, ordering: .relaxed) }

  fileprivate func render(
    into span: inout MutableSpan<Float>, frames: Int, channels: Int, from ring: SampleRing
  ) {
    if isPaused {
      ring.drain()
      span.update(repeating: 0)
      return
    }
    guard ring.availableToRead >= frames else {
      if primed.load(ordering: .relaxed) { underruns.wrappingAdd(1, ordering: .relaxed) }
      span.update(repeating: 0)
      return
    }
    primed.store(true, ordering: .relaxed)
    let ringChannels = ring.channels
    for lane in 0..<channels {
      if lane < ringChannels {
        ring.read(channel: lane, frames: frames, into: &span, stride: channels, lane: lane)
      } else {
        for frame in 0..<frames { span[frame * channels + lane] = 0 }
      }
    }
    ring.consume(frames)
  }
}

@safe
private struct PlaybackContext {
  let channels: Int
  let chunkSize: Int
  let ring: SampleRing
  let state: PipeWirePlaybackState
  let watcher: PipeWireDeviceWatcher
  var stream: OpaquePointer?
}

private let playbackStateChanged:
  @convention(c) (
    UnsafeMutableRawPointer?, pw_stream_state, pw_stream_state, UnsafePointer<CChar>?
  ) -> Void = { data, _, state, error in
    guard let data = unsafe data else { return }
    let ctx = unsafe data.assumingMemoryBound(to: PlaybackContext.self).pointee
    if state == PW_STREAM_STATE_ERROR {
      let msg = unsafe error.map { unsafe String(cString: $0) } ?? "unknown error"
      logger.error("PipeWire playback stream error: \(msg)")
      ctx.watcher.markDisconnected()
    }
  }

private let playbackParamChanged:
  @convention(c) (UnsafeMutableRawPointer?, UInt32, UnsafePointer<spa_pod>?) -> Void = {
    data, id, param in
    guard let data = unsafe data, let param = unsafe param else { return }
    guard id == SPA_PARAM_Format.rawValue else { return }
    let ctx = unsafe data.assumingMemoryBound(to: PlaybackContext.self).pointee
    var info = spa_audio_info_raw()
    if unsafe dsp_pw_parse_raw_format(param, &info) >= 0 {
      ctx.watcher.reportFormatRate(Int(info.rate))
    }
  }

private let playbackProcess: @convention(c) (UnsafeMutableRawPointer?) -> Void = { data in
  guard let data = unsafe data else { return }
  let ctx = unsafe data.assumingMemoryBound(to: PlaybackContext.self).pointee
  guard let stream = unsafe ctx.stream else { return }
  guard let buf = unsafe pw_stream_dequeue_buffer(stream) else { return }
  defer { unsafe pw_stream_queue_buffer(stream, buf) }

  guard let spaBuf = unsafe buf.pointee.buffer, unsafe spaBuf.pointee.n_datas > 0 else { return }
  let data0 = unsafe spaBuf.pointee.datas[0]
  guard let rawData = unsafe data0.data, let chunk = unsafe data0.chunk else { return }

  let stride = ctx.channels * MemoryLayout<Float>.size
  guard stride > 0 else { return }
  let maxFrames = Int(unsafe data0.maxsize) / stride
  let requested = Int(unsafe buf.pointee.requested)
  let frames = min(requested > 0 ? requested : ctx.chunkSize, maxFrames)
  guard frames > 0 else { return }

  let sampleCount = frames * ctx.channels
  let floatPtr = unsafe rawData.assumingMemoryBound(to: Float.self)
  let mutableBuf = unsafe UnsafeMutableBufferPointer(start: floatPtr, count: sampleCount)
  var span = unsafe mutableBuf.mutableSpan
  ctx.state.render(into: &span, frames: frames, channels: ctx.channels, from: ctx.ring)

  unsafe chunk.pointee.offset = 0
  unsafe chunk.pointee.stride = Int32(stride)
  unsafe chunk.pointee.size = UInt32(frames * stride)
}

@safe
public final class PipeWirePlaybackStream: AudioPlaybackStream {
  public let deviceWatcher: PipeWireDeviceWatcher
  public var watcher: any AudioDeviceWatcher { deviceWatcher }
  public let ring: SampleRing
  public let state = PipeWirePlaybackState()
  public var playbackState: any AudioPlaybackState { state }

  private var threadLoop: OpaquePointer?
  private var stream: OpaquePointer?
  private var events = pw_stream_events()
  private var contextPtr: UnsafeMutablePointer<PlaybackContext>?
  private var running = false

  public init(
    deviceName: String?,
    channels: Int,
    sampleRate: Int,
    chunkSize: Int,
    onDeviceEvent: (@Sendable () -> Void)? = nil
  ) throws(BackendError) {
    PipeWireRuntime.ensureInitialized()

    let watcher = PipeWireDeviceWatcher(expectedRate: sampleRate, onEvent: onDeviceEvent)
    self.deviceWatcher = watcher
    let ring = SampleRing(channels: channels, minimumFrames: chunkSize * 8)
    self.ring = ring

    let target = PipeWireDeviceDiscovery.resolveOutputSinkTarget(requestedName: deviceName)
    if let deviceName, !deviceName.isEmpty, deviceName != "default", target == nil {
      throw .deviceNotFound("Playback device '\(deviceName)' not found")
    }

    guard let tl = unsafe pw_thread_loop_new("dspmonitor-playback", nil) else {
      throw .initializationFailed("Failed to create PipeWire playback thread loop")
    }
    unsafe self.threadLoop = tl

    guard let props = unsafe dsp_pw_properties_new_empty() else {
      unsafe pw_thread_loop_destroy(tl)
      unsafe self.threadLoop = nil
      throw .initializationFailed("Failed to allocate PipeWire playback properties")
    }
    unsafe setProperty(props, PW_KEY_MEDIA_TYPE, "Audio")
    unsafe setProperty(props, PW_KEY_MEDIA_CATEGORY, "Playback")
    unsafe setProperty(props, PW_KEY_MEDIA_ROLE, "DSP")
    unsafe setProperty(props, PW_KEY_NODE_NAME, "dspmonitor-playback")
    unsafe setProperty(props, PW_KEY_NODE_DESCRIPTION, "DSPMonitor Output")
    unsafe setProperty(props, PW_KEY_NODE_LATENCY, "\(chunkSize)/\(sampleRate)")
    if let target {
      unsafe setProperty(props, PW_KEY_TARGET_OBJECT, target)
      unsafe setProperty(props, PW_KEY_NODE_DONT_RECONNECT, "true")
    }

    let ctx = UnsafeMutablePointer<PlaybackContext>.allocate(capacity: 1)
    unsafe ctx.initialize(
      to: PlaybackContext(
        channels: channels, chunkSize: chunkSize, ring: ring, state: state, watcher: watcher,
        stream: nil))
    unsafe self.contextPtr = ctx

    unsafe dsp_pw_stream_events_init(
      &events, playbackStateChanged, playbackParamChanged, playbackProcess)

    guard let loop = unsafe pw_thread_loop_get_loop(tl),
      let stream = unsafe pw_stream_new_simple(loop, "dspmonitor-playback", props, &events, ctx)
    else {
      unsafe ctx.deinitialize(count: 1)
      unsafe ctx.deallocate()
      unsafe self.contextPtr = nil
      unsafe pw_thread_loop_destroy(tl)
      unsafe self.threadLoop = nil
      throw .initializationFailed("Failed to create PipeWire playback stream (is PipeWire running?)")
    }
    unsafe self.stream = stream
    unsafe ctx.pointee.stream = stream

    var podBuf = [UInt8](repeating: 0, count: 1024)
    let param = podBuf.withUnsafeMutableBytes { raw -> UnsafePointer<spa_pod>? in
      guard let base = unsafe raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
        return nil
      }
      return unsafe dsp_pw_build_f32_format(
        base, UInt32(raw.count), UInt32(sampleRate), UInt32(channels))
    }
    guard let pod = unsafe param else {
      cleanup()
      throw .initializationFailed("Failed to build PipeWire playback audio format")
    }

    let flags =
      PW_STREAM_FLAG_AUTOCONNECT.rawValue | PW_STREAM_FLAG_MAP_BUFFERS.rawValue
      | PW_STREAM_FLAG_RT_PROCESS.rawValue
    let res = unsafe dsp_pw_stream_connect(stream, 1, flags, pod)
    guard res >= 0 else {
      cleanup()
      throw .initializationFailed("PipeWire playback stream connect failed (error \(res))")
    }
  }

  deinit {
    stop()
    cleanup()
  }

  public func start() throws(BackendError) {
    guard !running, let tl = unsafe threadLoop else { return }
    let res = unsafe pw_thread_loop_start(tl)
    guard res == 0 else {
      throw .initializationFailed("Failed to start PipeWire playback thread loop (error \(res))")
    }
    running = true
  }

  public func stop() {
    guard running, let tl = unsafe threadLoop else { return }
    unsafe pw_thread_loop_stop(tl)
    running = false
  }

  private func cleanup() {
    if let stream = unsafe stream {
      unsafe pw_stream_destroy(stream)
      unsafe self.stream = nil
    }
    if let tl = unsafe threadLoop {
      unsafe pw_thread_loop_destroy(tl)
      unsafe self.threadLoop = nil
    }
    if let ctx = unsafe contextPtr {
      unsafe ctx.deinitialize(count: 1)
      unsafe ctx.deallocate()
      unsafe self.contextPtr = nil
    }
  }
}
