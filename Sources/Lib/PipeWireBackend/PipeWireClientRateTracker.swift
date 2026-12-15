// Watches PipeWire client streams linked to our virtual sink and reports
// their native sample rate so auto-rate mode can adapt even when the graph
// is already running at another rate and PipeWire would otherwise resample.

import CPipeWire
import Foundation

private struct LinkInfo {
  let outputNode: UInt32
  let inputNode: UInt32
}

@safe
private final class ClientNodeState {
  let id: UInt32
  weak var tracker: PipeWireClientRateTracker?
  var proxy: OpaquePointer?
  var listener = unsafe spa_hook()
  var events = pw_node_events()
  var state: pw_node_state = PW_NODE_STATE_CREATING
  var propRate: Int?
  var enumRates: Set<Int> = []

  init(id: UInt32, tracker: PipeWireClientRateTracker, propRate: Int?) {
    self.id = id
    self.tracker = tracker
    self.propRate = propRate
  }

  var effectiveRate: Int? {
    if let propRate, propRate > 0 { return propRate }
    if enumRates.count == 1, let rate = enumRates.first, rate > 0 { return rate }
    return nil
  }

  func updateProps(_ props: UnsafePointer<spa_dict>?) {
    if let rateStr = unsafe pipeWireDictValue(props, key: PW_KEY_NODE_RATE),
      let parsed = PipeWireClientRateTracker.parseNodeRate(rateStr)
    {
      propRate = parsed
    } else if let rateStr = unsafe pipeWireDictValue(props, key: PW_KEY_AUDIO_RATE),
      let parsed = PipeWireClientRateTracker.parseNodeRate(rateStr)
    {
      propRate = parsed
    }
  }
}

private let trackerRegistryGlobal:
  @convention(c) (
    UnsafeMutableRawPointer?, UInt32, UInt32, UnsafePointer<CChar>?, UInt32,
    UnsafePointer<spa_dict>?
  ) -> Void = { data, id, _, type, version, props in
    guard let data = unsafe data, let type = unsafe type else { return }
    let tracker = unsafe Unmanaged<PipeWireClientRateTracker>.fromOpaque(data).takeUnretainedValue()
    let typeStr = unsafe String(cString: type)
    if typeStr == "PipeWire:Interface:Link" {
      unsafe tracker.handleLinkAdded(id: id, props: props)
    } else if typeStr == "PipeWire:Interface:Node" {
      unsafe tracker.handleNodeAdded(id: id, version: version, props: props)
    }
  }

private let trackerRegistryRemove: @convention(c) (UnsafeMutableRawPointer?, UInt32) -> Void = {
  data, id in
  guard let data = unsafe data else { return }
  let tracker = unsafe Unmanaged<PipeWireClientRateTracker>.fromOpaque(data).takeUnretainedValue()
  tracker.handleRemoved(id: id)
}

private let trackerNodeInfo:
  @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<pw_node_info>?) -> Void = { data, info in
    guard let data = unsafe data, let info = unsafe info else { return }
    let nodeState = unsafe Unmanaged<ClientNodeState>.fromOpaque(data).takeUnretainedValue()
    guard let tracker = nodeState.tracker else { return }
    unsafe tracker.handleNodeInfo(nodeState, info: info)
  }

private let trackerNodeParam:
  @convention(c) (
    UnsafeMutableRawPointer?, Int32, UInt32, UInt32, UInt32, UnsafePointer<spa_pod>?
  ) -> Void = { data, _, id, _, _, param in
    guard let data = unsafe data, let param = unsafe param else { return }
    guard id == SPA_PARAM_EnumFormat.rawValue else { return }
    let nodeState = unsafe Unmanaged<ClientNodeState>.fromOpaque(data).takeUnretainedValue()
    guard let tracker = nodeState.tracker else { return }
    unsafe tracker.handleNodeEnumFormat(nodeState, param: param)
  }

/// Tracks PipeWire `Stream/Output/Audio` nodes linked to our virtual sink.
/// Runs exclusively on the capture stream's `pw_thread_loop` thread.
@safe
final class PipeWireClientRateTracker: @unchecked Sendable {
  private let stream: OpaquePointer
  private let watcher: PipeWireDeviceWatcher
  private var registry: OpaquePointer?
  private var regListener = unsafe spa_hook()
  private var regEvents = pw_registry_events()
  private var sinkNodeId: UInt32?
  private var links: [UInt32: LinkInfo] = [:]
  private var clientNodes: [UInt32: ClientNodeState] = [:]
  private var stopped = false

  init?(stream: OpaquePointer, watcher: PipeWireDeviceWatcher) {
    guard let core = unsafe pw_stream_get_core(stream) else { return nil }
    guard let reg = unsafe pw_core_get_registry(core, UInt32(PW_VERSION_REGISTRY), 0) else {
      return nil
    }
    unsafe self.stream = stream
    self.watcher = watcher
    unsafe self.registry = reg

    let selfPtr = unsafe Unmanaged.passUnretained(self).toOpaque()
    unsafe dsp_pw_registry_events_init(&regEvents, trackerRegistryGlobal, trackerRegistryRemove)
    unsafe pw_registry_add_listener(reg, &regListener, &regEvents, selfPtr)
  }

  /// Must be called after `pw_thread_loop_stop` and before `pw_stream_destroy`.
  func stop() {
    guard !stopped else { return }
    stopped = true

    for nodeState in clientNodes.values {
      unsafe spa_hook_remove(&nodeState.listener)
      if let proxy = unsafe nodeState.proxy {
        unsafe dsp_pw_proxy_destroy(UnsafeMutableRawPointer(proxy))
        unsafe nodeState.proxy = nil
      }
    }
    clientNodes.removeAll()
    links.removeAll()

    unsafe spa_hook_remove(&regListener)
    if let reg = unsafe registry {
      unsafe dsp_pw_proxy_destroy(UnsafeMutableRawPointer(reg))
      unsafe self.registry = nil
    }
  }

  static func parseNodeRate(_ value: String) -> Int? {
    let trimmed = value.trimmingCharacters(in: .whitespaces)
    if let slash = trimmed.firstIndex(of: "/") {
      let numStr = trimmed[..<slash]
      let denStr = trimmed[trimmed.index(after: slash)...]
      guard let num = Int(numStr), let den = Int(denStr), num > 0, den > 0 else { return nil }
      return den / num
    }
    if let rate = Int(trimmed), rate > 0 {
      return rate
    }
    return nil
  }

  fileprivate func handleLinkAdded(id: UInt32, props: UnsafePointer<spa_dict>?) {
    guard !stopped else { return }
    guard let outStr = unsafe pipeWireDictValue(props, key: PW_KEY_LINK_OUTPUT_NODE),
      let inStr = unsafe pipeWireDictValue(props, key: PW_KEY_LINK_INPUT_NODE),
      let outNode = UInt32(outStr),
      let inNode = UInt32(inStr)
    else { return }
    links[id] = LinkInfo(outputNode: outNode, inputNode: inNode)
    evaluate()
  }

  fileprivate func handleNodeAdded(id: UInt32, version: UInt32, props: UnsafePointer<spa_dict>?) {
    guard !stopped, let reg = unsafe registry else { return }
    guard let mediaClass = unsafe pipeWireDictValue(props, key: PW_KEY_MEDIA_CLASS),
      mediaClass == "Stream/Output/Audio"
    else { return }

    let nodeState = ClientNodeState(id: id, tracker: self, propRate: nil)
    unsafe nodeState.updateProps(props)

    guard let proxy = unsafe dsp_pw_registry_bind_node(reg, id, version) else { return }
    unsafe nodeState.proxy = proxy
    let nodePtr = unsafe Unmanaged.passUnretained(nodeState).toOpaque()
    unsafe dsp_pw_node_events_init(&nodeState.events, trackerNodeInfo, trackerNodeParam)
    unsafe pw_node_add_listener(proxy, &nodeState.listener, &nodeState.events, nodePtr)
    _ = unsafe dsp_pw_node_enum_params(proxy, 0, SPA_PARAM_EnumFormat.rawValue, 0, 16)

    clientNodes[id] = nodeState
    evaluate()
  }

  fileprivate func handleRemoved(id: UInt32) {
    guard !stopped else { return }
    var changed = false
    if links.removeValue(forKey: id) != nil {
      changed = true
    }
    if let nodeState = clientNodes.removeValue(forKey: id) {
      unsafe spa_hook_remove(&nodeState.listener)
      if let proxy = unsafe nodeState.proxy {
        unsafe dsp_pw_proxy_destroy(UnsafeMutableRawPointer(proxy))
        unsafe nodeState.proxy = nil
      }
      changed = true
    }
    if changed {
      evaluate()
    }
  }

  fileprivate func handleNodeInfo(_ nodeState: ClientNodeState, info: UnsafePointer<pw_node_info>) {
    guard !stopped else { return }
    unsafe nodeState.state = info.pointee.state
    if let props = unsafe info.pointee.props {
      unsafe nodeState.updateProps(props)
    }
    if (unsafe info.pointee.change_mask & UInt64(PW_NODE_CHANGE_MASK_PARAMS)) != 0,
      let proxy = unsafe nodeState.proxy
    {
      nodeState.enumRates.removeAll()
      _ = unsafe dsp_pw_node_enum_params(proxy, 0, SPA_PARAM_EnumFormat.rawValue, 0, 16)
    }
    evaluate()
  }

  fileprivate func handleNodeEnumFormat(
    _ nodeState: ClientNodeState, param: UnsafePointer<spa_pod>
  ) {
    guard !stopped else { return }
    var audioInfo = spa_audio_info_raw()
    if unsafe dsp_pw_parse_raw_format(param, &audioInfo) >= 0, audioInfo.rate > 0 {
      nodeState.enumRates.insert(Int(audioInfo.rate))
      evaluate()
    }
  }

  func evaluate() {
    guard !stopped else { return }
    if sinkNodeId == nil {
      let id = unsafe pw_stream_get_node_id(stream)
      if id != UInt32.max {
        sinkNodeId = id
      }
    }
    guard let sinkId = sinkNodeId else { return }

    var runningRates: [Int] = []
    for link in links.values where link.inputNode == sinkId {
      guard let client = clientNodes[link.outputNode] else { continue }
      guard client.state == PW_NODE_STATE_RUNNING else { continue }
      if let rate = client.effectiveRate, rate > 0 {
        runningRates.append(rate)
      }
    }

    guard !runningRates.isEmpty else { return }
    // Keep the current rate when any active linked client already uses it,
    // preventing ping-ponging if two different-rate streams play at once.
    if runningRates.contains(watcher.expectedRate) {
      return
    }
    if let targetRate = runningRates.max() {
      watcher.reportFormatRate(targetRate)
    }
  }
}
