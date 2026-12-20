// Storage the IO thread can share without locks: fixed blocks of atomic
// cells, and a small atomic Double.
//
// Built entirely from `Atomic`, so it is `Sendable` without `@unchecked`
// and needs no unsafe pointers. Nothing here locks, allocates, or makes a
// system call after `init`.

import Synchronization

/// A fixed block of atomic 32-bit cells (a `Float` is stored as its bit
/// pattern). Storage that needs more cells is a `ContiguousArray` of
/// blocks, since an array cannot hold `Atomic` directly; `ContiguousArray`,
/// not `Array`, so its `span` has no NSArray-bridging path to check.
public final class AtomicBlock: Sendable {
  public static let size = 256
  public let cells: InlineArray<256, Atomic<UInt32>>
  public init() { cells = InlineArray { _ in Atomic(0) } }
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
