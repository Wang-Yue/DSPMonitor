// DSPLib is the one module an app or daemon imports: it re-exports the
// library modules and this platform's audio backend.

@_exported import DSPAudio
@_exported import DSPBackend
@_exported import DSPConfig
@_exported import DSPEngine
@_exported import DSPFFT
@_exported import DSPFilters
@_exported import DSPLogging
@_exported import DSPMixer
@_exported import DSPPipeline
@_exported import DSPRoomCorrection
@_exported import DSPShared

#if canImport(DSPCoreAudio)
  @_exported import DSPCoreAudio
#elseif canImport(DSPPipeWire)
  @_exported import DSPPipeWire
#endif
