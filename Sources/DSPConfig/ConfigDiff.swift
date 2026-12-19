// Classifies the difference between the running configuration and a new one,
// so the engine can apply a change with the least disruption.
//
// The checks run from the most to the least disruptive kind of change, and
// the first match wins:
//
//   1. Device settings differ (other than the
//      system volume link)                     -> `.device`
//   2. Pipeline steps differ, or a filter
//      keeps its name but changes type         -> `.pipeline`
//   3. A mixer was added, removed or changed   -> `.mixerParameters`
//   4. A filter was added, removed or changed  -> `.filterParameters`
//   5. Otherwise                               -> `.none`

/// How a new configuration differs from the running one, ordered from the
/// least to the most disruptive.
public enum ConfigChange: Int, Comparable, Sendable, CustomStringConvertible {
  /// Identical: nothing to do.
  case none
  /// Only filter definitions changed (parameters, or filters that no step
  /// uses yet). The pipeline is rebuilt and every filter keeps its state.
  case filterParameters
  /// A mixer definition changed (and possibly filters too).
  case mixerParameters
  /// The step list changed, or a filter changed type.
  case pipeline
  /// The device settings changed: the session must restart.
  case device

  public static func < (lhs: ConfigChange, rhs: ConfigChange) -> Bool {
    lhs.rawValue < rhs.rawValue
  }

  public var description: String {
    switch self {
    case .none: "none"
    case .filterParameters: "filter parameters"
    case .mixerParameters: "mixer parameters"
    case .pipeline: "pipeline"
    case .device: "device"
    }
  }

  /// Classify the change from `current` to `new`.
  public static func between(_ current: DSPConfiguration, _ new: DSPConfiguration)
    -> ConfigChange
  {
    if current.device.restartRelevant != new.device.restartRelevant { return .device }
    if (current.pipeline ?? []) != (new.pipeline ?? []) { return .pipeline }

    let oldFilters = current.filters ?? [:]
    let newFilters = new.filters ?? [:]
    // A filter that keeps its name but changes type is structural, so it is
    // checked before mixers and `.pipeline` takes precedence.
    for (name, filter) in newFilters {
      if let old = oldFilters[name], old.type != filter.type { return .pipeline }
    }

    if (current.mixers ?? [:]) != (new.mixers ?? [:]) { return .mixerParameters }
    if oldFilters != newFilters { return .filterParameters }
    return .none
  }
}
