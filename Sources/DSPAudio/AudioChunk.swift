// Planar audio storage for DSP processing.

/// A chunk of non-interleaved audio.
///
/// `AudioChunk` is a plain value type: all channels live in a single
/// contiguous array (channel `c` occupies `c * frames ..< (c + 1) * frames`).
/// Samples are reached through `Span` / `MutableSpan` views, so every access
/// is bounds-checked and no pointers escape.
///
/// Real-time use: mutating a chunk that is uniquely referenced never
/// allocates. Avoid copying a chunk on the audio thread and then mutating
/// one of the copies, which would trigger a copy-on-write allocation.
public struct AudioChunk: Sendable {
  /// Per-channel sample capacity.
  public let frames: Int
  /// Number of channels.
  public let channels: Int
  @usableFromInline var storage: [Sample]
  @usableFromInline var valid: Int

  /// Number of valid frames per channel, always clamped to `0...frames`.
  public var validFrames: Int {
    get { valid }
    set { valid = min(max(newValue, 0), frames) }
  }

  /// An empty chunk (no channels, no storage). Never allocates. Useful as
  /// a placeholder when temporarily swapping a chunk out of a container.
  @inlinable
  public init() {
    self.frames = 0
    self.channels = 0
    self.storage = []
    self.valid = 0
  }

  /// A silent chunk with every frame valid.
  public init(frames: Int, channels: Int) {
    self.frames = frames
    self.channels = channels
    self.storage = [Sample](repeating: 0, count: frames * channels)
    self.valid = frames
  }

  /// A chunk holding a copy of `waveforms`. Capacity is the longest
  /// channel; shorter channels are zero-padded. Not for the audio thread.
  public init(waveforms: [[Sample]], validFrames: Int? = nil) {
    let frames = max(waveforms.map(\.count).max() ?? 0, 1)
    self.init(frames: frames, channels: max(waveforms.count, 1))
    for (ch, wave) in waveforms.enumerated() {
      for (i, sample) in wave.enumerated() { self[ch, i] = sample }
    }
    self.validFrames = validFrames ?? frames
  }

  /// Snapshot of every channel at full capacity. Allocates; not for the
  /// audio thread.
  public var waveforms: [[Sample]] {
    (0..<channels).map { ch in Array(storage[ch * frames..<(ch + 1) * frames]) }
  }

  /// Sample access by channel and frame (frame may be up to `frames`).
  @inlinable
  public subscript(channel: Int, frame: Int) -> Sample {
    get {
      precondition(channel < channels && frame < frames, "AudioChunk index out of range")
      return storage[channel * frames + frame]
    }
    set {
      precondition(channel < channels && frame < frames, "AudioChunk index out of range")
      storage[channel * frames + frame] = newValue
    }
  }

  /// Read-only view of the valid frames of one channel.
  @inlinable
  public func withChannel<R, E: Error>(
    _ channel: Int, _ body: (Span<Sample>) throws(E) -> R
  ) throws(E) -> R {
    precondition(channel < channels, "AudioChunk channel out of range")
    let start = channel * frames
    return try body(storage.span.extracting(start..<start + valid))
  }

  /// Mutable view of the valid frames of one channel.
  @inlinable
  public mutating func withMutableChannel<R, E: Error>(
    _ channel: Int, _ body: (inout MutableSpan<Sample>) throws(E) -> R
  ) throws(E) -> R {
    precondition(channel < channels, "AudioChunk channel out of range")
    let start = channel * frames
    let end = start + valid
    var all = storage.mutableSpan
    var span = all._mutatingExtracting(start..<end)
    return try body(&span)
  }

  /// Mutable view of every channel at once, for kernels that walk several
  /// channels together. Channel `c` starts at `c * frames`; only its first
  /// `validFrames` samples are valid.
  @inlinable
  public mutating func withMutableChannels<R, E: Error>(
    _ body: (inout MutableSpan<Sample>) throws(E) -> R
  ) throws(E) -> R {
    var all = storage.mutableSpan
    return try body(&all)
  }

  /// Copy the valid frames of `source`'s channel `from` into this chunk's
  /// channel `to`, and adopt the source's frame count.
  public mutating func copyChannel(from source: borrowing AudioChunk, _ from: Int, to: Int) {
    precondition(source.validFrames <= frames, "AudioChunk too small for copy")
    precondition(from < source.channels && to < channels, "AudioChunk channel out of range")
    validFrames = source.validFrames
    let srcStart = from * source.frames
    let dstStart = to * frames
    let count = valid
    let src = source.storage.span
    var dst = storage.mutableSpan
    for i in 0..<count { dst[dstStart + i] = src[srcStart + i] }
  }

  /// Zero every sample (capacity, not just valid frames).
  public mutating func clear() {
    var all = storage.mutableSpan
    all.update(repeating: 0)
  }

  /// Loudest absolute sample across all channels, in dB (`-.infinity` for silence).
  public func peakDB() -> Sample {
    var peak: Sample = 0
    for ch in 0..<channels {
      peak = max(peak, withChannel(ch) { DSPOps.peakAbsolute($0) })
    }
    return Sample.toDB(peak)
  }
}
