import DSPAudio

/// The pipeline's implicit master volume. Applies the requested volume (or
/// silence when muted) and publishes the applied volume as
/// `currentVolume`, which loudness compensation follows.
public struct VolumeFilter: Filter {
  public let processingParameters: ProcessingParameters

  public init(processingParameters: ProcessingParameters) {
    self.processingParameters = processingParameters
  }

  /// Read the current gain once per chunk and publish it.
  public func currentGain() -> PrcFmt {
    let params = processingParameters
    let volume = params.targetVolume
    if params.currentVolume != volume { params.currentVolume = volume }
    return params.isMuted ? 0.0 : PrcFmt.fromDB(volume)
  }

  public mutating func process(_ samples: inout MutableSpan<PrcFmt>) {
    Self.apply(gain: currentGain(), to: &samples)
  }

  public static func apply(gain: PrcFmt, to samples: inout MutableSpan<PrcFmt>) {
    if gain == 0.0 {
      DSPOps.clear(&samples)
    } else if gain != 1.0 {
      DSPOps.scalarMultiply(&samples, by: gain)
    }
  }
}
