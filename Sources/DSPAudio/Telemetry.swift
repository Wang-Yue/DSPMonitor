// Signal telemetry published by the IO thread for the UI: per-channel
// levels of the latest chunk, and a history of recent samples for the
// spectrum and vector scope.
//
// Both follow `SampleRing`'s rules: storage is `Atomic` cells allocated in
// `init`, the IO thread only stores into them (no allocation, no locking),
// and the control side reads them whenever it likes.

#if canImport(FoundationEssentials)
  // Not Foundation: it would pull ICU into the Windows APO.
  import FoundationEssentials
  #if canImport(ucrt)
    import ucrt
  #elseif canImport(Glibc)
    import Glibc
  #endif
#else
  import Foundation
#endif
import Synchronization

/// RMS and peak (linear) of every channel of the latest chunk.
///
/// The values are those of the last chunk; peak hold and decay are left to
/// the UI.
public final class SignalLevels: Sendable {
  final class Cell: Sendable {
    let rms = Atomic<UInt32>(0)
    let peak = Atomic<UInt32>(0)
  }

  public let channels: Int
  private let cells: ContiguousArray<Cell>

  public init(channels: Int) {
    self.channels = max(channels, 0)
    cells = ContiguousArray((0..<self.channels).map { _ in Cell() })
  }

  @inline(__always)
  private static func borrow<R>(
    _ cells: borrowing ContiguousArray<Cell>, _ body: (Span<Cell>) -> R
  ) -> R {
    body(cells.span)
  }

  /// Record the levels of `chunk`'s valid frames (IO thread).
  public func update(_ chunk: borrowing AudioChunk) {
    let frames = chunk.validFrames
    Self.borrow(cells) { cells in
      for ch in 0..<min(channels, chunk.channels) {
        var sum: PrcFmt = 0
        var peak: PrcFmt = 0
        chunk.withChannel(ch) { samples in
          for i in 0..<frames {
            let x = samples[i]
            sum += x * x
            peak = max(peak, abs(x))
          }
        }
        let rms = frames > 0 ? (sum / PrcFmt(frames)).squareRoot() : 0
        cells[ch].rms.store(Float(rms).bitPattern, ordering: .relaxed)
        cells[ch].peak.store(Float(peak).bitPattern, ordering: .relaxed)
      }
    }
  }

  /// Record silence on every channel (IO thread), e.g. while paused.
  public func clear() {
    Self.borrow(cells) { cells in
      for ch in 0..<channels {
        cells[ch].rms.store(0, ordering: .relaxed)
        cells[ch].peak.store(0, ordering: .relaxed)
      }
    }
  }

  /// Floor for `decibels`: what silence reads as (the UI's meter floor).
  public static let silentDB: Float = -100

  /// The latest levels in dBFS, floored at `silentDB` (control side).
  public func decibels() -> (rms: [Float], peak: [Float]) {
    func db(_ bits: UInt32) -> Float {
      let value = Float(bitPattern: bits)
      guard value > 0, value.isFinite else { return Self.silentDB }
      return max(20 * log10f(value), Self.silentDB)
    }
    var rms: [Float] = []
    var peak: [Float] = []
    rms.reserveCapacity(channels)
    peak.reserveCapacity(channels)
    for cell in cells {
      rms.append(db(cell.rms.load(ordering: .relaxed)))
      peak.append(db(cell.peak.load(ordering: .relaxed)))
    }
    return (rms, peak)
  }
}

/// The most recent `capacity` frames of a multi-channel signal, for the
/// spectrum analyser and vector scope.
///
/// Unlike `SampleRing` it overwrites: the IO thread always writes, and a
/// reader takes a snapshot of the latest frames. Rather than guarding the
/// snapshot with a lock or a retry loop, the reader drops the
/// oldest frames of its copy that the writer may have overwritten meanwhile
/// (the writer publishes at most `maxWriteFrames` at a time), so neither
/// side ever waits.
public final class HistoryRing: Sendable {
  /// 2^18 frames, about 5.5 s at 48 kHz.
  public static let defaultCapacity = 262_144

  public let capacity: Int
  public let channels: Int
  private let mask: Int
  private let maxWriteFrames: Int
  /// Storage is channel-major (`channel * capacity + frame`), so a reader
  /// copies each channel contiguously.
  private let blocks: ContiguousArray<SampleRing.Block>
  /// Total frames ever written; stored by the writer only.
  private let writeIndex = Atomic<Int>(0)

  public init(channels: Int, maxWriteFrames: Int, capacity: Int = HistoryRing.defaultCapacity) {
    var size = 1
    while size < max(capacity, 1) { size <<= 1 }
    self.capacity = size
    self.channels = max(channels, 1)
    self.mask = size - 1
    self.maxWriteFrames = min(max(maxWriteFrames, 1), size)
    let cellCount = size * self.channels
    let blockCount = (cellCount + SampleRing.Block.size - 1) / SampleRing.Block.size
    blocks = ContiguousArray((0..<blockCount).map { _ in SampleRing.Block() })
  }

  @inline(__always)
  private static func borrow<R>(
    _ blocks: borrowing ContiguousArray<SampleRing.Block>, _ body: (Span<SampleRing.Block>) -> R
  ) -> R {
    body(blocks.span)
  }

  @inline(__always)
  private func index(frame: Int, channel: Int) -> Int {
    channel &* capacity &+ (frame & mask)
  }

  /// Total frames written so far.
  public var framesWritten: Int { writeIndex.load(ordering: .acquiring) }

  // MARK: Writer (IO thread)

  /// Append `chunk`'s valid frames (at most `maxWriteFrames` of them).
  /// Channels beyond the chunk's are written as silence.
  public func write(_ chunk: borrowing AudioChunk) {
    let frames = min(chunk.validFrames, maxWriteFrames)
    let start = writeIndex.load(ordering: .relaxed)
    Self.borrow(blocks) { blocks in
      for ch in 0..<channels {
        if ch < chunk.channels {
          chunk.withChannel(ch) { samples in
            for i in 0..<frames {
              let at = index(frame: start &+ i, channel: ch)
              blocks[at >> 8].cells[at & 255].store(
                Float(samples[i]).bitPattern, ordering: .relaxed)
            }
          }
        } else {
          for i in 0..<frames {
            let at = index(frame: start &+ i, channel: ch)
            blocks[at >> 8].cells[at & 255].store(0, ordering: .relaxed)
          }
        }
      }
    }
    writeIndex.store(start &+ frames, ordering: .releasing)
  }

  /// Append `frames` frames of silence (at most `maxWriteFrames`).
  public func writeSilence(frames: Int) {
    let frames = min(frames, maxWriteFrames)
    let start = writeIndex.load(ordering: .relaxed)
    Self.borrow(blocks) { blocks in
      for ch in 0..<channels {
        for i in 0..<frames {
          let at = index(frame: start &+ i, channel: ch)
          blocks[at >> 8].cells[at & 255].store(0, ordering: .relaxed)
        }
      }
    }
    writeIndex.store(start &+ frames, ordering: .releasing)
  }

  // MARK: Reader (control side)

  /// Copy up to the latest `count` frames of every channel (oldest first).
  ///
  /// The result is shorter than `count` if fewer frames have been written,
  /// or if the writer overwrote the oldest ones while they were copied.
  public func latest(_ count: Int) -> [[Float]] {
    let end = writeIndex.load(ordering: .acquiring)
    let wanted = min(count, end, capacity)
    guard wanted > 0 else { return Array(repeating: [], count: channels) }
    let start = end &- wanted
    var result: [[Float]] = []
    result.reserveCapacity(channels)
    Self.borrow(blocks) { blocks in
      for ch in 0..<channels {
        var samples = [Float]()
        samples.reserveCapacity(wanted)
        for frame in start..<end {
          let at = index(frame: frame, channel: ch)
          samples.append(Float(bitPattern: blocks[at >> 8].cells[at & 255].load(ordering: .relaxed)))
        }
        result.append(samples)
      }
    }
    // Frames older than `oldestSafe` may have been rewritten by a write that
    // was in flight (or published) after `end` was read.
    let now = writeIndex.load(ordering: .acquiring)
    let oldestSafe = now &+ maxWriteFrames &- capacity
    if start < oldestSafe {
      let drop = min(oldestSafe - start, wanted)
      return result.map { Array($0.dropFirst(drop)) }
    }
    return result
  }

  /// The latest `count` frames of `channel`, or the average of all channels
  /// if `channel` is nil (what the spectrum shows by default). Returns nil if
  /// fewer than `count` consistent frames are available.
  public func latestMono(_ count: Int, channel: Int?) -> [Float]? {
    let all = latest(count)
    if let channel {
      guard channel < all.count, all[channel].count == count else { return nil }
      return all[channel]
    }
    guard let first = all.first, first.count == count else { return nil }
    var mono = first
    for ch in all.dropFirst() {
      for i in 0..<count { mono[i] += ch[i] }
    }
    let scale = 1 / Float(all.count)
    for i in 0..<count { mono[i] *= scale }
    return mono
  }
}
