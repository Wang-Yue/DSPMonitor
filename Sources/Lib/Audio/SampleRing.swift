// Lock-free single-producer / single-consumer sample FIFO, plus a small
// atomic Double.
//
// The ring is built entirely from `Atomic` cells, so it is `Sendable`
// without `@unchecked` and needs no unsafe pointers: the producer stores
// samples with relaxed ordering and publishes them with a releasing store of
// `writeIndex`; the consumer acquires `writeIndex` before reading them back.
// Nothing here locks, allocates, or makes a system call after `init`.

import Synchronization

/// Interleaved multi-channel `Float` FIFO for one producer and one consumer.
///
/// Frames that do not fit are dropped by the producer; the consumer reads
/// whatever is available and is expected to zero-fill the rest.
public final class SampleRing: Sendable {
  /// Cells are grouped in fixed-size blocks so that the storage is a plain
  /// array of class references (an array cannot hold `Atomic` directly).
  final class Block: Sendable {
    static let size = 256
    let cells: InlineArray<256, Atomic<UInt32>>
    init() { cells = InlineArray { _ in Atomic(0) } }
  }

  /// Capacity in frames (a power of two).
  public let capacity: Int
  public let channels: Int
  private let mask: Int
  private let blocks: [Block]
  /// Total frames ever written / read. Each is stored by one side only.
  private let writeIndex = Atomic<Int>(0)
  private let readIndex = Atomic<Int>(0)

  public init(channels: Int, minimumFrames: Int) {
    var capacity = 1
    while capacity < max(minimumFrames, 1) { capacity <<= 1 }
    self.capacity = capacity
    self.channels = max(channels, 1)
    self.mask = capacity - 1
    let cellCount = capacity * self.channels
    let blockCount = (cellCount + Block.size - 1) / Block.size
    self.blocks = (0..<blockCount).map { _ in Block() }
  }

  /// Frames the consumer can read right now.
  public var availableToRead: Int {
    writeIndex.load(ordering: .acquiring) &- readIndex.load(ordering: .relaxed)
  }

  /// Frames the producer can write right now.
  public var availableToWrite: Int {
    capacity &- (writeIndex.load(ordering: .relaxed) &- readIndex.load(ordering: .acquiring))
  }

  @inline(__always)
  private func cell(frame: Int, channel: Int) -> Int {
    (frame & mask) * channels + channel
  }

  @inline(__always)
  private func store(_ value: Float, frame: Int, channel: Int) {
    let i = cell(frame: frame, channel: channel)
    blocks[i >> 8].cells[i & 255].store(value.bitPattern, ordering: .relaxed)
  }

  @inline(__always)
  private func load(frame: Int, channel: Int) -> Float {
    let i = cell(frame: frame, channel: channel)
    return Float(bitPattern: blocks[i >> 8].cells[i & 255].load(ordering: .relaxed))
  }

  // MARK: Producer

  /// Append the valid frames of `chunk` (channels beyond the ring's are
  /// ignored, missing ones are written as silence). Returns the number of
  /// frames that did not fit and were dropped.
  @discardableResult
  public func write(_ chunk: borrowing AudioChunk) -> Int {
    let frames = chunk.validFrames
    let start = writeIndex.load(ordering: .relaxed)
    let space = capacity &- (start &- readIndex.load(ordering: .acquiring))
    let count = min(frames, space)
    for ch in 0..<channels {
      if ch < chunk.channels {
        chunk.withChannel(ch) { samples in
          for i in 0..<count { store(Float(samples[i]), frame: start &+ i, channel: ch) }
        }
      } else {
        for i in 0..<count { store(0, frame: start &+ i, channel: ch) }
      }
    }
    writeIndex.store(start &+ count, ordering: .releasing)
    return frames - count
  }

  /// Producer-side primitive: stage one sample `offset` frames past the
  /// current write position. Make the staged frames visible with `commit`.
  @inline(__always)
  public func stage(_ value: Float, frameOffset: Int, channel: Int) {
    store(value, frame: writeIndex.load(ordering: .relaxed) &+ frameOffset, channel: channel)
  }

  /// Publish `frames` staged frames (must not exceed `availableToWrite`).
  @inline(__always)
  public func commit(_ frames: Int) {
    writeIndex.wrappingAdd(frames, ordering: .releasing)
  }

  // MARK: Consumer

  /// Sample `frameOffset` frames past the current read position. The offset
  /// must be below `availableToRead`.
  @inline(__always)
  public func peek(frameOffset: Int, channel: Int) -> Float {
    load(frame: readIndex.load(ordering: .relaxed) &+ frameOffset, channel: channel)
  }

  /// Release `frames` frames back to the producer.
  @inline(__always)
  public func consume(_ frames: Int) {
    readIndex.wrappingAdd(frames, ordering: .releasing)
  }

  /// Drop everything currently readable (consumer side).
  public func drain() {
    consume(availableToRead)
  }
}

/// A wait-free `Double`, stored as its IEEE-754 bit pattern.
public final class AtomicDouble: Sendable {
  private let bits: Atomic<UInt64>

  public init(_ value: Double) {
    bits = Atomic(value.bitPattern)
  }

  public var value: Double {
    get { Double(bitPattern: bits.load(ordering: .acquiring)) }
    set { bits.store(newValue.bitPattern, ordering: .releasing) }
  }
}
