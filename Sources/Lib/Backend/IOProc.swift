// A device IOProc, plus span-based views of the buffer lists it receives.
//
// The HAL hands IOProcs raw `AudioBufferList` pointers. They are wrapped
// here, once, in non-copyable views that expose each buffer as a bounds-
// checked `Span` / `MutableSpan` of `Float`. Because the views are
// `~Copyable` and only ever lent to callbacks (`borrowing`), they cannot
// outlive the IO cycle that produced them. This file is the only place in
// the backend that touches the buffer pointers.

import CoreAudio

/// Frames in a buffer list, from its first non-empty buffer.
private func frameCount(_ list: UnsafeMutableAudioBufferListPointer) -> Int {
  for unsafe buffer in list {
    let channels = Int(unsafe buffer.mNumberChannels)
    if channels > 0 {
      return Int(unsafe buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels)
    }
  }
  return 0
}

/// The input of one IO cycle: a device's input streams in order. Each
/// buffer is interleaved Float32 (the HAL's IOProc format) and the buffers'
/// channels are numbered consecutively across the list.
@safe
public struct InputBuffers: ~Copyable {
  private let list: UnsafeMutableAudioBufferListPointer
  /// Device channel exposed as channel 0 of this view.
  private let channelOffset: Int
  /// Frames in this cycle.
  public let frames: Int

  fileprivate init(_ list: UnsafePointer<AudioBufferList>, channelOffset: Int) {
    let list = unsafe UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
    self.list = list
    self.channelOffset = channelOffset
    self.frames = frameCount(list)
  }

  /// Call `body` with the samples of `channel` as `(interleaved, stride,
  /// lane)`: frame `i` is `interleaved[i * stride + lane]`. Returns `false`
  /// (without calling `body`) if the channel does not exist.
  @discardableResult
  public func withChannel(
    _ channel: Int, _ body: (_ interleaved: Span<Float>, _ stride: Int, _ lane: Int) -> Void
  ) -> Bool {
    var first = -channelOffset
    for unsafe buffer in list {
      let count = Int(unsafe buffer.mNumberChannels)
      if channel >= first, channel < first + count {
        guard let data = unsafe buffer.mData else { return false }
        let samples = unsafe UnsafeBufferPointer(
          start: data.assumingMemoryBound(to: Float.self),
          count: Int(buffer.mDataByteSize) / MemoryLayout<Float>.size)
        body(unsafe samples.span, count, channel - first)
        return true
      }
      first += count
    }
    return false
  }
}

/// The output of one IO cycle. Every buffer is interleaved Float32.
@safe
public struct OutputBuffers: ~Copyable {
  private let list: UnsafeMutableAudioBufferListPointer
  /// Frames in this cycle.
  public let frames: Int

  fileprivate init(_ list: UnsafeMutablePointer<AudioBufferList>) {
    let list = unsafe UnsafeMutableAudioBufferListPointer(list)
    self.list = list
    self.frames = frameCount(list)
  }

  /// Visit every buffer as `(samples, channels, firstChannel)`, where
  /// `firstChannel` is the device channel of the buffer's first lane.
  public func forEach(
    _ body: (_ samples: inout MutableSpan<Float>, _ channels: Int, _ firstChannel: Int) -> Void
  ) {
    var first = 0
    for unsafe buffer in list {
      let count = Int(unsafe buffer.mNumberChannels)
      if let data = unsafe buffer.mData, count > 0 {
        let samples = unsafe UnsafeMutableBufferPointer(
          start: data.assumingMemoryBound(to: Float.self),
          count: Int(buffer.mDataByteSize) / MemoryLayout<Float>.size)
        var span = unsafe samples.mutableSpan
        body(&span, count, first)
      }
      first += count
    }
  }

  /// Fill every buffer with silence.
  public func silence() {
    forEach { samples, _, _ in samples.update(repeating: 0) }
  }
}

/// Owns one block-based IOProc registration on a device.
@safe
final class IOProc {
  let device: AudioDeviceID
  private let procID: AudioDeviceIOProcID
  private var running = false

  /// An IOProc that reads the device's input. `channelOffset` is the device
  /// channel exposed as channel 0 of `InputBuffers`.
  convenience init(
    device: AudioDeviceID, channelOffset: Int,
    input: @escaping @Sendable (borrowing InputBuffers) -> Void
  ) throws(BackendError) {
    try unsafe self.init(device: device) { _, inputList, _, _, _ in
      unsafe input(InputBuffers(inputList, channelOffset: channelOffset))
    }
  }

  /// An IOProc that fills the device's output.
  convenience init(
    device: AudioDeviceID, output: @escaping @Sendable (borrowing OutputBuffers) -> Void
  ) throws(BackendError) {
    try unsafe self.init(device: device) { _, _, _, outputList, _ in
      unsafe output(OutputBuffers(outputList))
    }
  }

  private init(device: AudioDeviceID, block: @escaping AudioDeviceIOBlock) throws(BackendError) {
    self.device = device
    var procID: AudioDeviceIOProcID?
    // A nil queue makes the HAL call the block directly on the device's
    // real-time IO thread.
    let status = unsafe AudioDeviceCreateIOProcIDWithBlock(&procID, device, nil, block)
    guard status == noErr, let procID = unsafe procID else {
      throw .initializationFailed("AudioDeviceCreateIOProcIDWithBlock failed: \(status)")
    }
    unsafe self.procID = procID
  }

  deinit {
    stop()
    _ = unsafe AudioDeviceDestroyIOProcID(device, procID)
  }

  func start() throws(BackendError) {
    guard !running else { return }
    let status = unsafe AudioDeviceStart(device, procID)
    guard status == noErr else {
      throw .initializationFailed("AudioDeviceStart failed: \(status)")
    }
    running = true
  }

  /// Stop the IOProc. Called off the IO thread, `AudioDeviceStop` returns
  /// only once the block is no longer running.
  func stop() {
    guard running else { return }
    _ = unsafe AudioDeviceStop(device, procID)
    running = false
  }
}
