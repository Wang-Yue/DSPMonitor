// The process's connection to the PipeWire daemon.
//
// One `pw_thread_loop` runs the PipeWire main loop on its own thread. A
// registry listener binds every `Audio/Sink` node (for its properties, its
// running `Format` and its volume `Props`) and the `settings` and `default`
// metadata (for the clock rate and the default sink), and keeps a
// `PipeWireGraph` up to date.
//
// Locking: PipeWire calls back on the loop thread with the loop lock held,
// and any other thread must hold that lock to touch PipeWire objects.
// `LoopState` - every PipeWire pointer, hook and listener this file owns -
// is only ever touched with the loop lock held, either in a callback or
// through `withLoop`. That invariant is what makes the `unsafe` accesses
// below sound. The `Mutex` around the pointer only makes it `Sendable`; it
// is always taken before the loop lock, and callbacks never take it, so
// the two cannot deadlock.

import CPipeWire
import DSPBackend
import DSPLogging
import Foundation
import Synchronization

private let logger = Logger(label: "dsp.pipewire")

/// Link groups of DSPMonitor's own filter nodes start with this.
let dspMonitorLinkGroupPrefix = "dspmonitor."
/// The capture node of a DSPMonitor filter is `dspmonitor.input.<sink>`,
/// and says which process runs it in `dspmonitor.pid`.
let dspMonitorInputPrefix = "dspmonitor.input."
let dspMonitorPIDKey = "dspmonitor.pid"

/// All PipeWire state owned by a connection. Loop lock only.
@safe struct LoopState {
  let loop: OpaquePointer
  let context: OpaquePointer
  let core: OpaquePointer
  let registry: OpaquePointer
  let graph: PipeWireGraph

  let coreHook: UnsafeMutablePointer<spa_hook>
  let registryHook: UnsafeMutablePointer<spa_hook>
  let coreEvents: UnsafeMutablePointer<pw_core_events>
  let registryEvents: UnsafeMutablePointer<pw_registry_events>
  let nodeEvents: UnsafeMutablePointer<pw_node_events>
  let metadataEvents: UnsafeMutablePointer<pw_metadata_events>

  /// Bound nodes and metadata, by global id.
  var proxies: [UInt32: UnsafeMutablePointer<ProxyListener>] = unsafe [:]
  /// Last `done` sequence number from the core.
  var doneSeq: Int32 = -1
}

/// One bound proxy (node or metadata) and its listener. Loop lock only.
@safe struct ProxyListener {
  enum Kind { case node, settings, defaults }

  let id: UInt32
  let kind: Kind
  let proxy: OpaquePointer
  let hook: UnsafeMutablePointer<spa_hook>
  let state: UnsafeMutablePointer<LoopState>
}

@safe private struct LoopHandle: ~Copyable {
  let state: UnsafeMutablePointer<LoopState>
}

final class PipeWireConnection: Sendable {
  let graph: PipeWireGraph
  private let handle: Mutex<LoopHandle>

  // MARK: Shared connection

  private static let shared = Mutex<PipeWireConnection?>(nil)

  /// The process-wide connection, reconnecting if the daemon went away.
  static func current() throws(BackendError) -> PipeWireConnection {
    try shared.withLock { (connection: inout PipeWireConnection?) throws(BackendError) in
      if let connection, !connection.graph.snapshot.isBroken { return connection }
      let fresh = try PipeWireConnection()
      connection = fresh
      return fresh
    }
  }

  // MARK: Lifecycle

  private init() throws(BackendError) {
    pw_init(nil, nil)
    guard let loop = unsafe pw_thread_loop_new("dspmonitor", nil) else {
      throw .initializationFailed("pw_thread_loop_new failed")
    }
    guard let context = unsafe pw_context_new(pw_thread_loop_get_loop(loop), nil, 0) else {
      unsafe pw_thread_loop_destroy(loop)
      throw .initializationFailed("pw_context_new failed")
    }
    guard unsafe pw_thread_loop_start(loop) == 0 else {
      unsafe pw_context_destroy(context)
      unsafe pw_thread_loop_destroy(loop)
      throw .initializationFailed("pw_thread_loop_start failed")
    }

    unsafe pw_thread_loop_lock(loop)
    guard let core = unsafe pw_context_connect(context, nil, 0) else {
      unsafe pw_thread_loop_unlock(loop)
      unsafe pw_thread_loop_stop(loop)
      unsafe pw_context_destroy(context)
      unsafe pw_thread_loop_destroy(loop)
      throw .initializationFailed("Cannot connect to PipeWire (is it running?)")
    }
    guard let registry = unsafe dsp_pw_core_get_registry(core) else {
      unsafe pw_core_disconnect(core)
      unsafe pw_thread_loop_unlock(loop)
      unsafe pw_thread_loop_stop(loop)
      unsafe pw_context_destroy(context)
      unsafe pw_thread_loop_destroy(loop)
      throw .initializationFailed("pw_core_get_registry failed")
    }

    let graph = PipeWireGraph()
    let state = UnsafeMutablePointer<LoopState>.allocate(capacity: 1)
    unsafe state.initialize(
      to: LoopState(
        loop: loop, context: context, core: core, registry: registry, graph: graph,
        coreHook: .zeroed(), registryHook: .zeroed(),
        coreEvents: .allocate(capacity: 1), registryEvents: .allocate(capacity: 1),
        nodeEvents: .allocate(capacity: 1), metadataEvents: .allocate(capacity: 1)))
    unsafe dsp_pw_core_events_init(state.pointee.coreEvents, coreDone, coreError)
    unsafe dsp_pw_registry_events_init(state.pointee.registryEvents, registryGlobal, registryRemove)
    unsafe dsp_pw_node_events_init(state.pointee.nodeEvents, nodeInfo, nodeParam)
    unsafe dsp_pw_metadata_events_init(state.pointee.metadataEvents, metadataProperty)
    unsafe dsp_pw_core_add_listener(core, state.pointee.coreHook, state.pointee.coreEvents, state)
    unsafe dsp_pw_registry_add_listener(
      registry, state.pointee.registryHook, state.pointee.registryEvents, state)

    // Two round trips: the first delivers the globals (and binds them),
    // the second the bound objects' info, params and properties.
    let synced = unsafe Self.roundTrip(state) && Self.roundTrip(state)
    unsafe pw_thread_loop_unlock(loop)
    if !synced { logger.warning("PipeWire did not answer within 2 s; device list may be incomplete") }

    self.graph = graph
    handle = unsafe Mutex(LoopHandle(state: state))
  }

  deinit {
    handle.withLock { handle in
      let state = unsafe handle.state
      let loop = unsafe state.pointee.loop
      unsafe pw_thread_loop_lock(loop)
      for unsafe listener in unsafe state.pointee.proxies.values { unsafe destroy(listener) }
      unsafe state.pointee.proxies.removeAll()
      unsafe spa_hook_remove(state.pointee.registryHook)
      unsafe spa_hook_remove(state.pointee.coreHook)
      unsafe dsp_pw_proxy_destroy(UnsafeMutableRawPointer(state.pointee.registry))
      unsafe pw_core_disconnect(state.pointee.core)
      unsafe pw_thread_loop_unlock(loop)
      unsafe pw_thread_loop_stop(loop)
      unsafe pw_context_destroy(state.pointee.context)
      unsafe pw_thread_loop_destroy(loop)
      unsafe state.pointee.coreHook.deallocate()
      unsafe state.pointee.registryHook.deallocate()
      unsafe state.pointee.coreEvents.deallocate()
      unsafe state.pointee.registryEvents.deallocate()
      unsafe state.pointee.nodeEvents.deallocate()
      unsafe state.pointee.metadataEvents.deallocate()
      unsafe state.deinitialize(count: 1)
      unsafe state.deallocate()
    }
  }

  /// Run `body` with the loop lock held.
  func withLoop<R, E: Error>(
    _ body: (UnsafeMutablePointer<LoopState>) throws(E) -> sending R
  ) throws(E) -> sending R {
    try handle.withLock { (handle: inout LoopHandle) throws(E) -> sending R in
      let state = unsafe handle.state
      unsafe pw_thread_loop_lock(state.pointee.loop)
      defer { unsafe pw_thread_loop_unlock(state.pointee.loop) }
      return try unsafe body(state)
    }
  }

  /// Wait (loop lock held) until the daemon has handled everything sent so
  /// far. Returns `false` on timeout.
  private static func roundTrip(_ state: UnsafeMutablePointer<LoopState>) -> Bool {
    let seq = unsafe dsp_pw_core_sync(state.pointee.core, 0)
    while unsafe state.pointee.doneSeq != seq {
      if unsafe pw_thread_loop_timed_wait(state.pointee.loop, 2) != 0 { return false }
    }
    return true
  }
}

// MARK: - Spa helpers

extension UnsafeMutablePointer<spa_hook> {
  /// A heap hook, zeroed as `spa_hook_list` expects.
  static func zeroed() -> UnsafeMutablePointer<spa_hook> {
    let hook = UnsafeMutablePointer<spa_hook>.allocate(capacity: 1)
    unsafe hook.initialize(to: spa_hook())
    return unsafe hook
  }
}

/// Copy a `spa_dict` into a Swift dictionary.
func dictionary(_ dict: UnsafePointer<spa_dict>?) -> [String: String] {
  guard let dict = unsafe dict, let items = unsafe dict.pointee.items else { return [:] }
  var result: [String: String] = [:]
  for index in 0..<Int(unsafe dict.pointee.n_items) {
    let item = unsafe items[index]
    guard let key = unsafe item.key, let value = unsafe item.value else { continue }
    unsafe result[String(cString: key)] = unsafe String(cString: value)
  }
  return result
}

/// `audio.position` values look like `FL,FR` or `[ FL FR ]`.
func parsePositions(_ value: String?) -> [String] {
  guard let value else { return [] }
  return value.split(whereSeparator: { ", []".contains($0) }).map(String.init)
}

private func destroy(_ listener: UnsafeMutablePointer<ProxyListener>) {
  unsafe spa_hook_remove(listener.pointee.hook)
  unsafe dsp_pw_proxy_destroy(UnsafeMutableRawPointer(listener.pointee.proxy))
  unsafe listener.pointee.hook.deallocate()
  unsafe listener.deinitialize(count: 1)
  unsafe listener.deallocate()
}

// MARK: - Callbacks (loop thread, loop lock held)

private let coreDone: @convention(c) (UnsafeMutableRawPointer?, UInt32, Int32) -> Void = {
  data, id, seq in
  guard let state = unsafe data?.assumingMemoryBound(to: LoopState.self),
    id == PW_ID_CORE
  else { return }
  unsafe state.pointee.doneSeq = seq
  unsafe pw_thread_loop_signal(state.pointee.loop, false)
}

private let coreError:
  @convention(c) (UnsafeMutableRawPointer?, UInt32, Int32, Int32, UnsafePointer<CChar>?) -> Void = {
    data, id, _, res, message in
    guard let state = unsafe data?.assumingMemoryBound(to: LoopState.self) else { return }
    let text = unsafe message.map { unsafe String(cString: $0) } ?? "unknown"
    guard id == PW_ID_CORE else {
      logger.debug("PipeWire error on object \(id): \(text) (\(res))")
      return
    }
    logger.error("PipeWire connection error: \(text) (\(res))")
    if res == -EPIPE {
      unsafe state.pointee.graph.update { $0.isBroken = true }
    }
  }

private let registryGlobal:
  @convention(c) (
    UnsafeMutableRawPointer?, UInt32, UInt32, UnsafePointer<CChar>?, UInt32,
    UnsafePointer<spa_dict>?
  ) -> Void = { data, id, _, type, _, props in
    guard let state = unsafe data?.assumingMemoryBound(to: LoopState.self),
      let type = unsafe type
    else { return }
    let props = unsafe dictionary(props)
    let kind: ProxyListener.Kind
    let proxy: OpaquePointer?
    switch unsafe String(cString: type) {
    case "PipeWire:Interface:Node" where props["media.class"] == "Audio/Sink":
      kind = .node
      unsafe proxy = dsp_pw_registry_bind_node(state.pointee.registry, id)
    case "PipeWire:Interface:Metadata" where props["metadata.name"] == "settings":
      kind = .settings
      unsafe proxy = dsp_pw_registry_bind_metadata(state.pointee.registry, id)
    case "PipeWire:Interface:Metadata" where props["metadata.name"] == "default":
      kind = .defaults
      unsafe proxy = dsp_pw_registry_bind_metadata(state.pointee.registry, id)
    default:
      return
    }
    guard let proxy = unsafe proxy else { return }

    let listener = UnsafeMutablePointer<ProxyListener>.allocate(capacity: 1)
    unsafe listener.initialize(
      to: ProxyListener(id: id, kind: kind, proxy: proxy, hook: .zeroed(), state: state))
    unsafe state.pointee.proxies[id] = listener
    switch kind {
    case .node:
      unsafe dsp_pw_node_watch(proxy, listener.pointee.hook, state.pointee.nodeEvents, listener)
    case .settings, .defaults:
      unsafe dsp_pw_metadata_add_listener(
        proxy, listener.pointee.hook, state.pointee.metadataEvents, listener)
    }
  }

private let registryRemove: @convention(c) (UnsafeMutableRawPointer?, UInt32) -> Void = {
  data, id in
  guard let state = unsafe data?.assumingMemoryBound(to: LoopState.self),
    let listener = unsafe state.pointee.proxies.removeValue(forKey: id)
  else { return }
  unsafe destroy(listener)
  unsafe state.pointee.graph.update {
    $0.sinks[id] = nil
    $0.otherFilters[id] = nil
  }
}

/// `PW_NODE_CHANGE_MASK_PROPS` and `PW_NODE_CHANGE_MASK_PARAMS`.
private let nodeChangeProps: UInt64 = 1 << 3
private let nodeChangeParams: UInt64 = 1 << 4

private let nodeInfo:
  @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<pw_node_info>?) -> Void = {
    data, info in
    guard let listener = unsafe data?.assumingMemoryBound(to: ProxyListener.self),
      let info = unsafe info
    else { return }
    let id = unsafe listener.pointee.id
    let graph = unsafe listener.pointee.state.pointee.graph
    let mask = unsafe info.pointee.change_mask

    if mask & nodeChangeProps != 0 {
      let props = unsafe dictionary(info.pointee.props)
      // Filters (ours or anyone's smart filters) are not targets.
      let isFilter =
        props["filter.smart"] == "true"
        || props["node.link-group"]?.hasPrefix(dspMonitorLinkGroupPrefix) == true
      // Another process's DSPMonitor filter: no second one on its sink.
      if let name = props["node.name"], name.hasPrefix(dspMonitorInputPrefix),
        let pid = props[dspMonitorPIDKey].flatMap({ Int32($0) }), pid != getpid()
      {
        let target = String(name.dropFirst(dspMonitorInputPrefix.count))
        graph.update { $0.otherFilters[id] = PipeWireOtherFilter(target: target, pid: pid) }
      } else {
        graph.update { $0.otherFilters[id] = nil }
      }
      let channels = props["audio.channels"].flatMap { Int($0) } ?? 0
      guard !isFilter, let name = props["node.name"], channels > 0 else {
        graph.update { $0.sinks[id] = nil }
        return
      }
      let positions = parsePositions(props["audio.position"])
      graph.update { state in
        let old = state.sinks[id]
        state.sinks[id] = PipeWireSink(
          id: id, name: name, description: props["node.description"] ?? name,
          channels: channels, positions: positions.count == channels ? positions : [],
          runningRate: old?.runningRate, volume: old?.volume)
      }
    }
    if mask & nodeChangeParams != 0 {
      // The subscribed `Format` follows if the node still has one.
      graph.update { $0.sinks[id]?.runningRate = nil }
    }
  }

private let nodeParam:
  @convention(c) (UnsafeMutableRawPointer?, Int32, UInt32, UInt32, UInt32, UnsafePointer<spa_pod>?)
    -> Void = { data, _, paramID, _, _, param in
    guard let listener = unsafe data?.assumingMemoryBound(to: ProxyListener.self) else { return }
    let id = unsafe listener.pointee.id
    let graph = unsafe listener.pointee.state.pointee.graph
    if paramID == SPA_PARAM_Props.rawValue {
      var linear: Float = -1
      var muted = false
      guard unsafe dsp_pw_parse_volume(param, &linear, &muted) > 0, linear >= 0 else { return }
      let volume = SinkVolume(linear: linear, muted: muted)
      // Only a change wakes the observers.
      guard graph.snapshot.sinks[id].map({ $0.volume != volume }) == true else { return }
      graph.update { $0.sinks[id]?.volume = volume }
      return
    }
    guard paramID == SPA_PARAM_Format.rawValue else { return }
    var rate: UInt32 = 0
    var channels: UInt32 = 0
    guard unsafe dsp_pw_parse_rate_channels(param, &rate, &channels) == 0, rate > 0 else { return }
    graph.update { $0.sinks[id]?.runningRate = Int(rate) }
  }

private struct DefaultNode: Decodable { let name: String }

private let metadataProperty:
  @convention(c) (
    UnsafeMutableRawPointer?, UInt32, UnsafePointer<CChar>?, UnsafePointer<CChar>?,
    UnsafePointer<CChar>?
  ) -> Int32 = { data, subject, key, _, value in
    guard let listener = unsafe data?.assumingMemoryBound(to: ProxyListener.self), subject == 0
    else { return 0 }
    let graph = unsafe listener.pointee.state.pointee.graph
    let value = unsafe value.map { unsafe String(cString: $0) }
    // A nil key clears every property.
    let key = unsafe key.map { unsafe String(cString: $0) }

    switch unsafe listener.pointee.kind {
    case .settings:
      graph.update { state in
        if key == nil || key == "clock.rate" { state.clockRate = value.flatMap { Int($0) } }
        if key == nil || key == "clock.force-rate" { state.forcedRate = value.flatMap { Int($0) } }
        if key == nil || key == "clock.quantum" { state.quantum = value.flatMap { Int($0) } }
        if key == nil || key == "clock.force-quantum" {
          state.forcedQuantum = value.flatMap { Int($0) }
        }
        if key == nil || key == "clock.max-quantum" {
          state.maxQuantum = value.flatMap { Int($0) }
        }
        if key == nil || key == "clock.allowed-rates" {
          state.allowedRates = parsePositions(value).compactMap { Int($0) }
        }
      }
    case .defaults:
      guard key == nil || key == "default.audio.sink" else { return 0 }
      let name = value.flatMap {
        try? JSONDecoder().decode(DefaultNode.self, from: Data($0.utf8)).name
      }
      graph.update { $0.defaultSinkName = name }
    case .node:
      break
    }
    return 0
  }
