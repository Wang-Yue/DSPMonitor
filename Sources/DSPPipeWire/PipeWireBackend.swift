// PipeWire implementation of `AudioBackend`.
//
// The device is a PipeWire sink (a DAC, usually). DSPMonitor runs as a
// smart filter in front of it (see `PipeWireFilterStream`): the user keeps
// picking the sink in Sound Settings and its own volume control, and
// WirePlumber routes the sink's audio through the filter.

import DSPBackend
import DSPConfig

public struct PipeWireBackend: AudioBackend {
  public let name = "pipewire"

  public init() {}

  /// The sinks DSPMonitor can filter, as `(node.name, node.description)`.
  /// Either may be used as the config's `device.name`.
  public static func sinks() throws(BackendError) -> [(name: String, description: String)] {
    try PipeWireConnection.current().graph.snapshot.orderedSinks.map { ($0.name, $0.description) }
  }

  public func outputDeviceNames() -> [String] {
    guard let graph = try? PipeWireConnection.current().graph.snapshot else { return [] }
    return graph.orderedSinks.map(\.description)
  }

  /// The sink's channel count at the rates the graph may run at.
  public func describeDevice(name: String) -> AudioDeviceDescriptor? {
    guard let graph = try? PipeWireConnection.current().graph.snapshot,
      let sink = graph.sink(named: name)
    else { return nil }
    var rates = graph.allowedRates
    if rates.isEmpty { rates = [graph.rate(of: sink)] }
    let capability = ChannelCapability(
      channels: sink.channels,
      samplerates: rates.map { SamplerateCapability(samplerate: $0, formats: ["F32"]) })
    return AudioDeviceDescriptor(
      name: sink.description,
      capability_sets: [DeviceCapabilitySet(capabilities: [capability])])
  }

  public func currentFormat(deviceName: String?) throws(BackendError) -> StreamFormat {
    let graph = try PipeWireConnection.current().graph.snapshot
    let sink = try Self.sink(deviceName, in: graph)
    return StreamFormat(sampleRate: graph.rate(of: sink), channels: sink.channels)
  }

  /// PipeWire sets the cycle size: every cycle is processed as it
  /// arrives, and the configured chunk size is ignored. The pipeline is
  /// built for the graph's quantum.
  public func chunking(deviceName: String?, configured: Int?) -> Chunking {
    let graph = try? PipeWireConnection.current().graph.snapshot
    let frames = graph?.cycleFrames ?? PipeWireGraphState.defaultQuantum
    let longest = max(graph?.maxQuantum ?? 0, PipeWireGraphState.quantumLimit)
    return .cycles(frames: frames, maxFrames: longest)
  }

  public func openStream(
    deviceName: String?,
    format: StreamFormat,
    chunkSize: Int,
    output: PlaybackQueue,
    onEvent: @escaping @Sendable () -> Void,
    onInput: @escaping @Sendable (borrowing InputBuffers) -> Void
  ) throws(BackendError) -> any AudioStream {
    let connection = try PipeWireConnection.current()
    let sink = try Self.sink(deviceName, in: connection.graph.snapshot)
    guard sink.channels == format.channels else {
      throw .initializationFailed(
        "'\(sink.description)' now has \(sink.channels) channels, not \(format.channels)")
    }
    // Two filters on one sink would each get some of what plays.
    if let other = connection.graph.snapshot.otherFilters.values.first(where: { $0.target == sink.name }) {
      throw .initializationFailed(
        "Another DSPMonitor (pid \(other.pid)) already filters '\(sink.description)'; give this instance another device")
    }
    let followsDefault = deviceName?.isEmpty ?? true
    return PipeWireFilterStream(
      connection: connection, target: sink, followsDefault: followsDefault, format: format,
      output: output, onEvent: onEvent, onInput: onInput)
  }

  public func makeDeviceListWatcher(
    _ handler: @escaping @Sendable () -> Void
  ) -> any AudioDeviceListWatcher {
    PipeWireDeviceListWatcher(connection: try? PipeWireConnection.current(), handler: handler)
  }

  private static func sink(_ name: String?, in graph: PipeWireGraphState) throws(BackendError)
    -> PipeWireSink
  {
    guard let sink = graph.sink(named: name) else {
      throw .deviceNotFound("PipeWire sink '\(name ?? "default")' not found")
    }
    return sink
  }
}

/// Calls its handler whenever the graph changes, until released.
final class PipeWireDeviceListWatcher: AudioDeviceListWatcher {
  private let connection: PipeWireConnection?
  private let token: Int?

  init(connection: PipeWireConnection?, handler: @escaping @Sendable () -> Void) {
    self.connection = connection
    token = connection?.graph.observe(handler)
  }

  deinit {
    if let token { connection?.graph.removeObserver(token) }
  }
}
