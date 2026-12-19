// Builds the pipelines of one engine run (a session, or an APO lock), shared
// by every engine host.
//
// Every pipeline it builds shares the run's fader parameters and filter
// identities, so a rebuilt pipeline can take over the running one's filter
// state (see `Pipeline.inheritsState`) instead of restarting from silence.

import DSPAudio
import DSPConfig

public struct PipelineBuilder: Sendable {
  public let processingParams: ProcessingParameters
  private var registry = FilterSlotRegistry()

  public init(processingParams: ProcessingParameters) {
    self.processingParams = processingParams
  }

  /// A pipeline for `config` at `format`. `config` must already be
  /// validated for `format`. With `inheritingState`, it continues from the
  /// state of the pipeline it replaces: right for any configuration edit,
  /// wrong after a rate change (the old state belongs to the old rate).
  public mutating func build(
    _ config: DSPConfiguration, format: StreamFormat, inheritingState: Bool
  ) throws -> Pipeline {
    var pipeline = try Pipeline(
      config: config, format: format, processingParams: processingParams, registry: &registry)
    pipeline.inheritsState = inheritingState
    return pipeline
  }
}
