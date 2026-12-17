// A device IOProc, plus span-based views of the buffer lists it receives.
//
// The HAL hands IOProcs raw `AudioBufferList` pointers. They are wrapped
// here, once, in non-copyable views that expose each buffer as a bounds-
// checked `Span` / `MutableSpan` of `Float`. Because the views are
// `~Copyable` and only ever lent to callbacks (`borrowing`), they cannot
// outlive the IO cycle that produced them. This file is the only place in
// the backend that touches the buffer pointers.

import CoreAudio
import DSPBackend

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

/// Read `channel` from a CoreAudio `AudioBufferList` passed via `context`.
/// Static function so `InputBuffers` holds no capturing closure (zero allocation).
private func readCoreAudioChannel(
  context: UnsafeRawPointer,
  channelOffset: Int,
  channel: Int,
  body: (_ interleaved: Span<Float>, _ stride: Int, _ lane: Int) -> Void
) -> Bool {
  let rawList = unsafe context.assumingMemoryBound(to: AudioBufferList.self)
  let list = unsafe UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: rawList))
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

private func makeInputBuffers(_ list: UnsafePointer<AudioBufferList>, channelOffset: Int) -> InputBuffers {
  let mutableList = unsafe UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
  let frames = frameCount(mutableList)
  return unsafe InputBuffers(
    frames: frames,
    context: UnsafeRawPointer(list),
    channelOffset: channelOffset,
    reader: readCoreAudioChannel)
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
      unsafe input(makeInputBuffers(inputList, channelOffset: channelOffset))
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
