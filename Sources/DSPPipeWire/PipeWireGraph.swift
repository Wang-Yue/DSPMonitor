// What the PipeWire registry says about the outputs we can process.
//
// `PipeWireConnection` fills this in from its registry and node listeners
// on the PipeWire loop thread; everything else reads snapshots of it.

import Foundation
import Synchronization

/// An output node (media.class `Audio/Sink`) that DSPMonitor can sit in
/// front of: a device sink, or any sink that is not itself a filter.
public struct PipeWireSink: Sendable, Equatable {
  /// Global id; a node recreated (e.g. for a new profile) gets a new one.
  public let id: UInt32
  /// `node.name`, the stable key: what the filter targets.
  public let name: String
  /// `node.description`, the name shown in Sound Settings.
  public let description: String
  public let channels: Int
  /// Channel position names (`FL`, `FR`, ...), from `audio.position`.
  public let positions: [String]
  /// The rate the node runs at, while it runs.
  public var runningRate: Int?
  /// The volume Sound Settings shows for it, from its `Props`.
  public var volume: SinkVolume?

  /// Does `name` (from the config) refer to this sink? Either the node
  /// name or the description is accepted.
  func matches(_ name: String) -> Bool {
    name == self.name || name == description
  }
}

/// A sink's volume: linear gain (the loudest channel) and mute.
public struct SinkVolume: Sendable, Equatable {
  public var linear: Float
  public var muted: Bool

  /// In dB; silence is `-inf`.
  public var decibels: Double { 20 * log10(Double(linear)) }
}

/// A filter another DSPMonitor process runs (by node id in the graph).
struct PipeWireOtherFilter: Sendable, Equatable {
  /// `node.name` of the sink it filters.
  let target: String
  let pid: Int32
}

/// A snapshot of the graph.
struct PipeWireGraphState: Sendable {
  var sinks: [UInt32: PipeWireSink] = [:]
  /// Filters other DSPMonitor processes (named instances) run.
  var otherFilters: [UInt32: PipeWireOtherFilter] = [:]
  /// `node.name` of the session manager's default sink.
  var defaultSinkName: String?
  /// `clock.rate`, `clock.force-rate` (0 = not forced) and
  /// `clock.allowed-rates` from the `settings` metadata.
  var clockRate: Int?
  var forcedRate: Int?
  var allowedRates: [Int] = []
  /// `clock.quantum`, `clock.force-quantum` (0 = not forced) and
  /// `clock.max-quantum`, from the same metadata.
  var quantum: Int?
  var forcedQuantum: Int?
  var maxQuantum: Int?
  /// The daemon went away; every stream on this connection is dead.
  var isBroken = false

  /// Frames per cycle the graph runs at, as far as the settings tell:
  /// the forced quantum, else the default one. Clients that ask for
  /// lower latency can make cycles shorter while they run.
  var cycleFrames: Int {
    if let forcedQuantum, forcedQuantum > 0 { return forcedQuantum }
    if let quantum, quantum > 0 { return quantum }
    return Self.defaultQuantum
  }

  /// PipeWire's own defaults, while the settings say nothing.
  static let defaultQuantum = 1024
  /// The longest cycle PipeWire runs (its default `clock.quantum-limit`).
  static let quantumLimit = 8192

  /// Sinks in a stable order (by id).
  var orderedSinks: [PipeWireSink] { sinks.values.sorted { $0.id < $1.id } }

  /// The sink `name` refers to; `nil` or empty means the default sink.
  func sink(named name: String?) -> PipeWireSink? {
    if let name, !name.isEmpty {
      return orderedSinks.first { $0.name == name } ?? orderedSinks.first { $0.matches(name) }
    }
    if let defaultSinkName, let sink = orderedSinks.first(where: { $0.name == defaultSinkName }) {
      return sink
    }
    return orderedSinks.first
  }

  /// The rate the graph would run `sink` at if it started now.
  func rate(of sink: PipeWireSink) -> Int {
    if let rate = sink.runningRate { return rate }
    if let forcedRate, forcedRate > 0 { return forcedRate }
    return clockRate ?? 48000
  }
}

/// The live graph state plus change observers.
final class PipeWireGraph: Sendable {
  private let state = Mutex(PipeWireGraphState())
  private let observers = Mutex<[Int: @Sendable () -> Void]>([:])
  private let nextToken = Atomic<Int>(0)

  var snapshot: PipeWireGraphState { state.withLock { $0 } }

  /// Change the state and tell observers. Observers run on the calling
  /// thread (usually the PipeWire loop thread) and must return quickly.
  func update(_ body: (inout PipeWireGraphState) -> Void) {
    state.withLock { body(&$0) }
    let handlers = observers.withLock { Array($0.values) }
    for handler in handlers { handler() }
  }

  func observe(_ handler: @escaping @Sendable () -> Void) -> Int {
    let token = nextToken.add(1, ordering: .relaxed).newValue
    observers.withLock { $0[token] = handler }
    return token
  }

  func removeObserver(_ token: Int) {
    _ = observers.withLock { $0.removeValue(forKey: token) }
  }
}
