// PipeWire device enumeration, capability inspection, and hotplug watching.

import CPipeWire
import DSPBackend
import DSPConfig
import Foundation
import Synchronization

struct PipeWireSinkInfo: Sendable {
  let id: UInt32
  let name: String
  let description: String
  let version: UInt32
}

private let virtualSinkNodeName = "dspmonitor"

// MARK: - Synchronous registry snapshot

@safe
private final class RegistryScanState {
  var mainLoop: OpaquePointer?
  var syncSeq: Int32 = 0
  var sinks: [PipeWireSinkInfo] = []
}

private let scanRegistryGlobal:
  @convention(c) (
    UnsafeMutableRawPointer?, UInt32, UInt32, UnsafePointer<CChar>?, UInt32,
    UnsafePointer<spa_dict>?
  ) -> Void = { data, id, _, type, version, props in
    guard let data = unsafe data, let type = unsafe type else { return }
    let state = unsafe Unmanaged<RegistryScanState>.fromOpaque(data).takeUnretainedValue()
    let typeStr = unsafe String(cString: type)
    guard typeStr == "PipeWire:Interface:Node" else { return }
    guard let mediaClass = unsafe pipeWireDictValue(props, key: "media.class"),
      mediaClass == "Audio/Sink"
    else { return }
    guard let nodeName = unsafe pipeWireDictValue(props, key: "node.name"),
      nodeName != virtualSinkNodeName
    else { return }
    let desc = unsafe pipeWireDictValue(props, key: "node.description") ?? nodeName
    state.sinks.append(
      PipeWireSinkInfo(id: id, name: nodeName, description: desc, version: version))
  }

private let scanRegistryRemove: @convention(c) (UnsafeMutableRawPointer?, UInt32) -> Void = {
  _, _ in
}

private let scanCoreDone: @convention(c) (UnsafeMutableRawPointer?, UInt32, Int32) -> Void = {
  data, id, seq in
  guard let data = unsafe data else { return }
  let state = unsafe Unmanaged<RegistryScanState>.fromOpaque(data).takeUnretainedValue()
  if id == PW_ID_CORE && seq == state.syncSeq {
    if let loop = unsafe state.mainLoop {
      unsafe pw_main_loop_quit(loop)
    }
  }
}

// MARK: - Node capability inspection

@safe
private final class NodeProbeState {
  var mainLoop: OpaquePointer?
  var syncSeq: Int32 = 0
  var channels: Int = 2
  var rates: Set<Int> = []
}

private let probeNodeInfo:
  @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<pw_node_info>?) -> Void = { _, _ in }

private let probeNodeParam:
  @convention(c) (
    UnsafeMutableRawPointer?, Int32, UInt32, UInt32, UInt32, UnsafePointer<spa_pod>?
  ) -> Void = { data, _, _, _, _, param in
    guard let data = unsafe data, let param = unsafe param else { return }
    let state = unsafe Unmanaged<NodeProbeState>.fromOpaque(data).takeUnretainedValue()
    var info = spa_audio_info_raw()
    if unsafe dsp_pw_parse_raw_format(param, &info) >= 0 {
      if info.channels > 0 {
        state.channels = max(state.channels, Int(info.channels))
      }
      if info.rate > 0 {
        state.rates.insert(Int(info.rate))
      }
    }
  }

private let probeCoreDone: @convention(c) (UnsafeMutableRawPointer?, UInt32, Int32) -> Void = {
  data, id, seq in
  guard let data = unsafe data else { return }
  let state = unsafe Unmanaged<NodeProbeState>.fromOpaque(data).takeUnretainedValue()
  if id == PW_ID_CORE && seq == state.syncSeq {
    if let loop = unsafe state.mainLoop {
      unsafe pw_main_loop_quit(loop)
    }
  }
}

enum PipeWireDeviceDiscovery {
  static let standardRates = [44100, 48000, 88200, 96000, 176400, 192000]

  static func listOutputSinks() -> [PipeWireSinkInfo] {
    PipeWireRuntime.ensureInitialized()
    guard let mainLoop = unsafe pw_main_loop_new(nil) else { return [] }
    defer { unsafe pw_main_loop_destroy(mainLoop) }

    guard let loop = unsafe pw_main_loop_get_loop(mainLoop) else { return [] }
    guard let context = unsafe pw_context_new(loop, nil, 0) else { return [] }
    defer { unsafe pw_context_destroy(context) }

    guard let core = unsafe pw_context_connect(context, nil, 0) else { return [] }
    defer { unsafe pw_core_disconnect(core) }

    guard let registry = unsafe pw_core_get_registry(core, UInt32(PW_VERSION_REGISTRY), 0) else {
      return []
    }
    defer { unsafe dsp_pw_proxy_destroy(UnsafeMutableRawPointer(registry)) }

    let state = RegistryScanState()
    unsafe state.mainLoop = mainLoop
    let statePtr = unsafe Unmanaged.passUnretained(state).toOpaque()

    var regEvents = pw_registry_events()
    var regListener = unsafe spa_hook()
    unsafe dsp_pw_registry_events_init(&regEvents, scanRegistryGlobal, scanRegistryRemove)
    unsafe pw_registry_add_listener(registry, &regListener, &regEvents, statePtr)

    var coreEvents = pw_core_events()
    var coreListener = unsafe spa_hook()
    unsafe dsp_pw_core_events_init(&coreEvents, scanCoreDone)
    unsafe pw_core_add_listener(core, &coreListener, &coreEvents, statePtr)

    state.syncSeq = unsafe dsp_pw_core_sync(core, 0)
    unsafe pw_main_loop_run(mainLoop)

    unsafe spa_hook_remove(&regListener)
    unsafe spa_hook_remove(&coreListener)
    return state.sinks
  }

  static func outputDeviceNames() -> [String] {
    listOutputSinks().map(\.name)
  }

  static func resolveOutputSinkTarget(requestedName: String?) -> String? {
    let sinks = listOutputSinks()
    if let requested = requestedName, !requested.isEmpty, requested != "default",
      requested != virtualSinkNodeName
    {
      if let match = sinks.first(where: { $0.name == requested || $0.description == requested }) {
        return match.name
      }
      return requested
    }
    return sinks.first?.name
  }

  static func describeDevice(name: String, isCapture: Bool) -> AudioDeviceDescriptor? {
    let sinks = listOutputSinks()
    guard let target = sinks.first(where: { $0.name == name || $0.description == name }) else {
      return nil
    }

    PipeWireRuntime.ensureInitialized()
    guard let mainLoop = unsafe pw_main_loop_new(nil) else { return nil }
    defer { unsafe pw_main_loop_destroy(mainLoop) }

    guard let loop = unsafe pw_main_loop_get_loop(mainLoop) else { return nil }
    guard let context = unsafe pw_context_new(loop, nil, 0) else { return nil }
    defer { unsafe pw_context_destroy(context) }

    guard let core = unsafe pw_context_connect(context, nil, 0) else { return nil }
    defer { unsafe pw_core_disconnect(core) }

    guard let registry = unsafe pw_core_get_registry(core, UInt32(PW_VERSION_REGISTRY), 0) else {
      return nil
    }
    defer { unsafe dsp_pw_proxy_destroy(UnsafeMutableRawPointer(registry)) }

    guard let node = unsafe dsp_pw_registry_bind_node(registry, target.id, target.version) else {
      return nil
    }
    defer { unsafe dsp_pw_proxy_destroy(UnsafeMutableRawPointer(node)) }

    let state = NodeProbeState()
    unsafe state.mainLoop = mainLoop
    let statePtr = unsafe Unmanaged.passUnretained(state).toOpaque()

    var nodeEvents = pw_node_events()
    var nodeListener = unsafe spa_hook()
    unsafe dsp_pw_node_events_init(&nodeEvents, probeNodeInfo, probeNodeParam)
    unsafe pw_node_add_listener(node, &nodeListener, &nodeEvents, statePtr)

    var coreEvents = pw_core_events()
    var coreListener = unsafe spa_hook()
    unsafe dsp_pw_core_events_init(&coreEvents, probeCoreDone)
    unsafe pw_core_add_listener(core, &coreListener, &coreEvents, statePtr)

    _ = unsafe dsp_pw_node_enum_params(node, 0, SPA_PARAM_EnumFormat.rawValue, 0, 16)
    state.syncSeq = unsafe dsp_pw_core_sync(core, 0)
    unsafe pw_main_loop_run(mainLoop)

    unsafe spa_hook_remove(&nodeListener)
    unsafe spa_hook_remove(&coreListener)

    let rates = state.rates.isEmpty ? standardRates : state.rates.sorted()
    let cap = ChannelCapability(
      channels: state.channels,
      samplerates: rates.map {
        SamplerateCapability(samplerate: $0, formats: [SampleFormat.f32.rawValue])
      })
    return AudioDeviceDescriptor(
      name: target.name, capability_sets: [DeviceCapabilitySet(capabilities: [cap])])
  }
}

// MARK: - Device list watcher

private final class WatcherState: @unchecked Sendable {
  let handler: @Sendable () -> Void
  var syncSeq: Int32 = 0
  var initialSyncDone = false
  var sinkIds: Set<UInt32> = []

  init(handler: @escaping @Sendable () -> Void) {
    self.handler = handler
  }
}

private let watcherRegistryGlobal:
  @convention(c) (
    UnsafeMutableRawPointer?, UInt32, UInt32, UnsafePointer<CChar>?, UInt32,
    UnsafePointer<spa_dict>?
  ) -> Void = { data, id, _, type, _, props in
    guard let data = unsafe data, let type = unsafe type else { return }
    let state = unsafe Unmanaged<WatcherState>.fromOpaque(data).takeUnretainedValue()
    guard unsafe String(cString: type) == "PipeWire:Interface:Node" else { return }
    guard let mediaClass = unsafe pipeWireDictValue(props, key: "media.class"),
      mediaClass == "Audio/Sink"
    else { return }
    guard let nodeName = unsafe pipeWireDictValue(props, key: "node.name"),
      nodeName != virtualSinkNodeName
    else { return }
    state.sinkIds.insert(id)
    if state.initialSyncDone {
      state.handler()
    }
  }

private let watcherRegistryRemove: @convention(c) (UnsafeMutableRawPointer?, UInt32) -> Void = {
  data, id in
  guard let data = unsafe data else { return }
  let state = unsafe Unmanaged<WatcherState>.fromOpaque(data).takeUnretainedValue()
  if state.sinkIds.remove(id) != nil && state.initialSyncDone {
    state.handler()
  }
}

private let watcherCoreDone: @convention(c) (UnsafeMutableRawPointer?, UInt32, Int32) -> Void = {
  data, id, seq in
  guard let data = unsafe data else { return }
  let state = unsafe Unmanaged<WatcherState>.fromOpaque(data).takeUnretainedValue()
  if id == PW_ID_CORE && seq == state.syncSeq {
    state.initialSyncDone = true
  }
}

@safe
public final class PipeWireDeviceListWatcher: AudioDeviceListWatcher, @unchecked Sendable {
  private var threadLoop: OpaquePointer?
  private var context: OpaquePointer?
  private var core: OpaquePointer?
  private var registry: OpaquePointer?
  private var regListener = unsafe spa_hook()
  private var coreListener = unsafe spa_hook()
  private var regEvents = pw_registry_events()
  private var coreEvents = pw_core_events()
  private let state: WatcherState

  public init(_ handler: @escaping @Sendable () -> Void) {
    PipeWireRuntime.ensureInitialized()
    self.state = WatcherState(handler: handler)
    guard let tl = unsafe pw_thread_loop_new("dspmonitor-watcher", nil) else { return }
    unsafe self.threadLoop = tl
    guard let loop = unsafe pw_thread_loop_get_loop(tl) else { return }
    guard let ctx = unsafe pw_context_new(loop, nil, 0) else { return }
    unsafe self.context = ctx
    guard let core = unsafe pw_context_connect(ctx, nil, 0) else { return }
    unsafe self.core = core
    guard let reg = unsafe pw_core_get_registry(core, UInt32(PW_VERSION_REGISTRY), 0) else {
      return
    }
    unsafe self.registry = reg

    let statePtr = unsafe Unmanaged.passUnretained(state).toOpaque()
    unsafe dsp_pw_registry_events_init(&regEvents, watcherRegistryGlobal, watcherRegistryRemove)
    unsafe pw_registry_add_listener(reg, &regListener, &regEvents, statePtr)

    unsafe dsp_pw_core_events_init(&coreEvents, watcherCoreDone)
    unsafe pw_core_add_listener(core, &coreListener, &coreEvents, statePtr)

    state.syncSeq = unsafe dsp_pw_core_sync(core, 0)
    unsafe pw_thread_loop_start(tl)
  }

  deinit {
    if let tl = unsafe threadLoop {
      unsafe pw_thread_loop_stop(tl)
    }
    unsafe spa_hook_remove(&regListener)
    unsafe spa_hook_remove(&coreListener)
    if let reg = unsafe registry {
      unsafe dsp_pw_proxy_destroy(UnsafeMutableRawPointer(reg))
    }
    if let core = unsafe core {
      unsafe pw_core_disconnect(core)
    }
    if let ctx = unsafe context {
      unsafe pw_context_destroy(ctx)
    }
    if let tl = unsafe threadLoop {
      unsafe pw_thread_loop_destroy(tl)
    }
  }
}
