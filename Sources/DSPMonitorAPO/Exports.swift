// The APO methods, called from APOObject.c with the instance's slot.
// These functions are the whole unsafe boundary: they check the counts
// and pointers the audio engine passes, copy what they need out of its
// structures, and hand plain Swift values to `APOInstance`.

import CDSPMonitorAPO
import DSPConfig
import DSPWindowsAPO
import WinSDK

@_cdecl("dspapo_swift_claim")
func claim() -> Int32 {
  APOInstance.claim().map { Int32($0.slot) } ?? -1
}

@_cdecl("dspapo_swift_relinquish")
func relinquish(_ slot: Int32) {
  APOInstance.at(slot)?.relinquish()
}

@_cdecl("dspapo_swift_reset")
func reset(_ slot: Int32) -> HRESULT {
  // Nothing to flush: a format change always goes through Unlock/Lock.
  APOInstance.at(slot) == nil ? DSPAPO_E_FAIL : DSPAPO_S_OK
}

@_cdecl("dspapo_swift_initialize")
func initialize(_ slot: Int32, _ size: UInt32, _ data: UnsafeMutablePointer<BYTE>?) -> HRESULT {
  guard let instance = APOInstance.at(slot) else { return DSPAPO_E_FAIL }
  var endpoint: Endpoint?
  if let data = unsafe data {
    // An APOInitSystemEffects* structure, which starts with APOInitBaseStruct.
    guard Int(size) >= MemoryLayout<APOInitBaseStruct>.size else { return DSPAPO_E_INVALIDARG }
    var base = unsafe UnsafeRawPointer(data).loadUnaligned(as: APOInitBaseStruct.self)
    guard base.cbSize == size else { return DSPAPO_E_INVALIDARG }
    let ownClass = unsafe dspapo_is_own_clsid(&base.clsid)
    if !ownClass {
      APOLog.write("[\(slot)] Initialized with another class ID; continuing")
    }
    var guid = [WCHAR](repeating: 0, count: 64)
    var name = [WCHAR](repeating: 0, count: 256)
    let found = unsafe dspapo_endpoint_identity(
      data, size, &guid, UInt32(guid.count), &name, UInt32(name.count))
    if found {
      let text = { (chars: [WCHAR]) in String(decoding: chars.prefix { $0 != 0 }, as: UTF16.self) }
      endpoint = Endpoint(id: text(guid).lowercased(), name: text(name))
    }
  } else if size != 0 {
    return DSPAPO_E_POINTER
  }
  return instance.initialize(endpoint: endpoint)
}

/// The endpoint's volume: the loudest channel in dB, and mute. From a
/// volume notification, or (`initial`) read once after `Initialize`.
@_cdecl("dspapo_swift_volume")
func volume(_ slot: Int32, _ decibels: Float, _ muted: Int32, _ initial: Int32) {
  APOInstance.at(slot)?.noteSystemVolume(
    SystemVolume(volume: Double(decibels), muted: muted != 0), initial: initial != 0)
}

@_cdecl("dspapo_swift_volume_unreadable")
func volumeUnreadable(_ slot: Int32, _ result: HRESULT) {
  let code = String(UInt32(bitPattern: result), radix: 16, uppercase: true)
  APOLog.write("[\(slot)] Cannot read the device's volume (0x\(code)); it is known after it next changes")
}

@_cdecl("dspapo_swift_is_format_supported")
func isFormatSupported(
  _ slot: Int32, _ opposite: OpaquePointer?, _ requested: OpaquePointer?,
  _ supported: UnsafeMutablePointer<OpaquePointer?>?
) -> HRESULT {
  guard let instance = APOInstance.at(slot) else { return DSPAPO_E_FAIL }
  guard let supported = unsafe supported, let requested = unsafe requested else {
    return DSPAPO_E_POINTER
  }
  unsafe supported.pointee = nil
  let accepted = instance.supports(
    unsafe format(of: requested), opposite: unsafe opposite.flatMap { unsafe format(of: $0) },
    hasOpposite: unsafe opposite != nil)
  guard accepted else { return DSPAPO_ERR_FORMAT_NOT_SUPPORTED }
  unsafe dspapo_media_type_retain(requested)
  unsafe supported.pointee = requested
  return DSPAPO_S_OK
}

@_cdecl("dspapo_swift_input_channel_count")
func inputChannelCount(_ slot: Int32, _ count: UnsafeMutablePointer<UInt32>?) -> HRESULT {
  guard let instance = APOInstance.at(slot) else { return DSPAPO_E_FAIL }
  guard let count = unsafe count else { return DSPAPO_E_POINTER }
  guard let channels = instance.channelCount() else { return DSPAPO_ERR_NOT_INITIALIZED }
  unsafe count.pointee = channels
  return DSPAPO_S_OK
}

@_cdecl("dspapo_swift_lock")
func lock(
  _ slot: Int32, _ inputCount: UInt32,
  _ inputs: UnsafeMutablePointer<UnsafeMutablePointer<APO_CONNECTION_DESCRIPTOR>?>?,
  _ outputCount: UInt32,
  _ outputs: UnsafeMutablePointer<UnsafeMutablePointer<APO_CONNECTION_DESCRIPTOR>?>?
) -> HRESULT {
  guard let instance = APOInstance.at(slot) else { return DSPAPO_E_FAIL }
  guard inputCount == 1, outputCount == 1 else { return DSPAPO_ERR_NUM_CONNECTIONS_INVALID }
  guard let input = unsafe inputs?.pointee?.pointee, let output = unsafe outputs?.pointee?.pointee
  else { return DSPAPO_E_POINTER }
  return instance.lock(
    input: unsafe input.pFormat.flatMap { unsafe format(of: $0) },
    output: unsafe output.pFormat.flatMap { unsafe format(of: $0) },
    maxFrames: unsafe Int(output.u32MaxFrameCount))
}

@_cdecl("dspapo_swift_unlock")
func unlock(_ slot: Int32) -> HRESULT {
  APOInstance.at(slot)?.unlock() ?? DSPAPO_E_FAIL
}

/// `APOProcess`, on the audio engine's real-time thread: no locks that can
/// block, no allocation, no logging.
@_cdecl("dspapo_swift_process")
func process(
  _ slot: Int32, _ inputCount: UInt32,
  _ inputs: UnsafeMutablePointer<UnsafeMutablePointer<APO_CONNECTION_PROPERTY>?>?,
  _ outputCount: UInt32,
  _ outputs: UnsafeMutablePointer<UnsafeMutablePointer<APO_CONNECTION_PROPERTY>?>?
) {
  guard let instance = APOInstance.at(slot), inputCount == 1, outputCount == 1,
    let input = unsafe inputs?.pointee, let output = unsafe outputs?.pointee,
    let buffer = unsafe UnsafeMutablePointer<Float>(bitPattern: UInt(output.pointee.pBuffer))
  else { return }
  let frames = unsafe input.pointee.u32ValidFrameCount
  let flags = unsafe input.pointee.u32BufferFlags
  let sourceAddress = unsafe input.pointee.pBuffer
  let source =
    unsafe sourceAddress == output.pointee.pBuffer
    ? nil : unsafe UnsafePointer<Float>(bitPattern: UInt(sourceAddress))
  let processed = unsafe instance.process(
    buffer, from: source, frames: Int(frames), silent: flags == Int32(DSPAPO_BUFFER_SILENT))
  unsafe output.pointee.u32ValidFrameCount = frames
  unsafe output.pointee.u32BufferFlags = processed ? Int32(DSPAPO_BUFFER_VALID) : flags
}

/// What an IAudioMediaType describes, or nil if it will not say.
private func format(of type: OpaquePointer) -> APOFormat? {
  var format = UNCOMPRESSEDAUDIOFORMAT()
  guard unsafe dspapo_media_type_format(type, &format) == DSPAPO_S_OK else { return nil }
  return APOFormat(
    isFloat: unsafe dspapo_is_float_subtype(&format.guidFormatType),
    bytesPerSample: Int(format.dwBytesPerSampleContainer),
    validBits: Int(format.dwValidBitsPerSample),
    channels: Int(format.dwSamplesPerFrame),
    sampleRate: Double(format.fFramesPerSecond),
    channelMask: format.dwChannelMask)
}
