// The part of the Windows audio processing object (APO) ABI the Swift
// side touches. COM plumbing (object layout, vtables, QueryInterface,
// reference counts, the class factory and the DLL exports) lives in
// APOObject.c; every APO method is forwarded to Swift with the instance's
// slot number, so Swift never handles a COM object pointer.
//
// The types mirror audioapotypes.h, audioenginebaseapo.h and
// audiomediatype.h from the Windows SDK. Those headers do not import into
// Swift through the SDK's clang module map, and only these few
// declarations are needed.

#pragma once

#include <windows.h>

// MARK: Results

static const HRESULT DSPAPO_S_OK = 0;
static const HRESULT DSPAPO_E_POINTER = (HRESULT)0x80004003L;
static const HRESULT DSPAPO_E_INVALIDARG = (HRESULT)0x80070057L;
static const HRESULT DSPAPO_E_OUTOFMEMORY = (HRESULT)0x8007000EL;
static const HRESULT DSPAPO_E_FAIL = (HRESULT)0x80004005L;

static const HRESULT DSPAPO_ERR_ALREADY_INITIALIZED = (HRESULT)0x887D0001L;
static const HRESULT DSPAPO_ERR_NOT_INITIALIZED = (HRESULT)0x887D0002L;
static const HRESULT DSPAPO_ERR_FORMAT_NOT_SUPPORTED = (HRESULT)0x887D0003L;
static const HRESULT DSPAPO_ERR_INVALID_APO_CLSID = (HRESULT)0x887D0004L;
static const HRESULT DSPAPO_ERR_ALREADY_UNLOCKED = (HRESULT)0x887D0006L;
static const HRESULT DSPAPO_ERR_NUM_CONNECTIONS_INVALID = (HRESULT)0x887D0007L;
static const HRESULT DSPAPO_ERR_INVALID_OUTPUT_MAXFRAMECOUNT = (HRESULT)0x887D0008L;
static const HRESULT DSPAPO_ERR_INVALID_CONNECTION_FORMAT = (HRESULT)0x887D0009L;
static const HRESULT DSPAPO_ERR_APO_LOCKED = (HRESULT)0x887D000AL;

// MARK: Formats

typedef struct IAudioMediaType IAudioMediaType;

typedef struct UNCOMPRESSEDAUDIOFORMAT {
  GUID guidFormatType;
  DWORD dwSamplesPerFrame;
  DWORD dwBytesPerSampleContainer;
  DWORD dwValidBitsPerSample;
  FLOAT fFramesPerSecond;
  DWORD dwChannelMask;
} UNCOMPRESSEDAUDIOFORMAT;

/// `IAudioMediaType::GetUncompressedAudioFormat`.
HRESULT dspapo_media_type_format(IAudioMediaType *type, UNCOMPRESSEDAUDIOFORMAT *format);
/// `IUnknown::AddRef` on a media type handed back to the engine.
void dspapo_media_type_retain(IAudioMediaType *type);
/// Whether `subtype` is KSDATAFORMAT_SUBTYPE_IEEE_FLOAT.
BOOL dspapo_is_float_subtype(const GUID *subtype);

// MARK: Connections

/// APO_BUFFER_FLAGS
enum {
  DSPAPO_BUFFER_INVALID = 0,
  DSPAPO_BUFFER_VALID = 1,
  DSPAPO_BUFFER_SILENT = 2,
};

typedef struct APO_CONNECTION_DESCRIPTOR {
  INT32 Type;
  UINT_PTR pBuffer;
  UINT32 u32MaxFrameCount;
  IAudioMediaType *pFormat;
  UINT32 u32Signature;
} APO_CONNECTION_DESCRIPTOR;

typedef struct APO_CONNECTION_PROPERTY {
  UINT_PTR pBuffer;
  UINT32 u32ValidFrameCount;
  INT32 u32BufferFlags;
  UINT32 u32Signature;
} APO_CONNECTION_PROPERTY;

/// The head of every APO initialization structure.
typedef struct APOInitBaseStruct {
  UINT32 cbSize;
  CLSID clsid;
} APOInitBaseStruct;

/// Whether `clsid` is DSPMonitor's APO class.
BOOL dspapo_is_own_clsid(const CLSID *clsid);

/// The playback device an APO serves, from the APOInitSystemEffects or
/// APOInitSystemEffects2/3 structure `Initialize` received: the GUID part of
/// its endpoint ID (`{...}`, as under the registry's MMDevices\Audio\Render
/// key) and its friendly name, both NUL-terminated and cut to fit. Either
/// may come back empty; returns whether the GUID was found.
BOOL dspapo_endpoint_identity(
    const BYTE *data, UINT32 size, WCHAR *guid, UINT32 guidLength, WCHAR *name, UINT32 nameLength);

/// Number of instance slots; `dspapo_swift_claim` hands out 0..<this.
enum { DSPAPO_MAX_INSTANCES = 64 };
