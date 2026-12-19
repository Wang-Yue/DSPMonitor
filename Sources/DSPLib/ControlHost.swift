// The engine's side of the shared block, for every host that runs
// `DSPEngine` (the Linux daemon, the macOS app): status and heartbeat every
// 250 ms, telemetry while a viewer watches, and the faders handed back to
// save once the app has stopped moving them.

import DSPShared

public enum ControlHost {
  /// Attach `shared` to `engine` and keep it up to date until the task is
  /// cancelled. `devices` (if any) is asked about once a second for the
  /// devices a configuration may name; `saveFaders` (if any) gets the
  /// faders whenever the app has changed them.
  @discardableResult
  public static func start(
    engine: DSPEngine, shared: SharedState,
    devices: (@Sendable () -> [(name: String, description: String)]?)? = nil,
    saveFaders: (@Sendable ([SharedState.FaderLevel]) -> Void)? = nil
  ) async -> Task<Void, Never> {
    await engine.attach(shared)
    return Task.detached(priority: .utility) {
      var tick = 0
      while !Task.isCancelled {
        // Devices change rarely; once a second is plenty.
        if tick % 4 == 0, let list = devices?() { shared.publishDevices(list) }
        tick &+= 1
        let status = await engine.getStatus()
        let device = await engine.deviceName() ?? "Default output"
        let chunkSize = await engine.chunkSize() ?? 0
        shared.publish(
          SharedState.Status(
            state: status.state, format: status.format, chunkSize: chunkSize, device: device))
        if let faders = shared.housekeep() { saveFaders?(faders) }
        try? await Task.sleep(for: .milliseconds(250))
      }
    }
  }
}
