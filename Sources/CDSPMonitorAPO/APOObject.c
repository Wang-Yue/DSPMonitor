// COM plumbing for the DSPMonitor APO: the object layout, its vtables,
// QueryInterface and reference counting (with aggregation, which the audio
// engine uses), the class factory, and the two COM DLL exports. It holds no
// APO logic: each APO method forwards to a Swift function (the
// `dspapo_swift_*` declarations below) along with the instance's slot.

#include "CDSPMonitorAPO.h"

#define COBJMACROS
#include <mmdeviceapi.h>

#pragma comment(linker, "/EXPORT:DllGetClassObject,PRIVATE")
#pragma comment(linker, "/EXPORT:DllCanUnloadNow,PRIVATE")
// Swift's configuration check, for packaging/windows/check.ps1.
#pragma comment(linker, "/EXPORT:dspmonitor_check_config")

// MARK: Identifiers

// {4E8D9F72-3985-4F5C-A811-5D2D4B937061}. Must match packaging/windows/common.ps1.
static const CLSID kClassID = {
    0x4e8d9f72, 0x3985, 0x4f5c, {0xa8, 0x11, 0x5d, 0x2d, 0x4b, 0x93, 0x70, 0x61}};

static const IID kIUnknown = {
    0x00000000, 0x0000, 0x0000, {0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}};
static const IID kIClassFactory = {
    0x00000001, 0x0000, 0x0000, {0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}};
static const IID kIAudioProcessingObject = {
    0xfd7f2b29, 0x24d0, 0x4b5c, {0xb1, 0x77, 0x59, 0x2c, 0x39, 0xf9, 0xca, 0x10}};
static const IID kIAudioProcessingObjectRT = {
    0x9e1d6a6d, 0xddbc, 0x4e95, {0xa4, 0xc7, 0xad, 0x64, 0xba, 0x37, 0x84, 0x6c}};
static const IID kIAudioProcessingObjectConfiguration = {
    0x0e5ed805, 0xaba6, 0x49c3, {0x8f, 0x9a, 0x2b, 0x8c, 0x88, 0x9c, 0x4f, 0xa8}};
static const IID kIAudioSystemEffects = {
    0x5fa00f27, 0xadd6, 0x499a, {0x8a, 0x9d, 0x6b, 0x98, 0x52, 0x1f, 0xa7, 0x5b}};
static const GUID kSubtypeIEEEFloat = {
    0x00000003, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}};

BOOL dspapo_is_own_clsid(const CLSID *clsid) {
  return clsid != NULL && IsEqualGUID(clsid, &kClassID);
}

BOOL dspapo_is_float_subtype(const GUID *subtype) {
  return subtype != NULL && IsEqualGUID(subtype, &kSubtypeIEEEFloat);
}

// MARK: The endpoint

// APOInitSystemEffects and, extending it, APOInitSystemEffects2
// (audioenginebaseapo.h).
typedef struct InitSystemEffects {
  APOInitBaseStruct base;
  IPropertyStore *endpointProperties;
  IPropertyStore *effectsProperties;
  void *reserved;
  /// The last device in the collection is the endpoint.
  IMMDeviceCollection *devices;
} InitSystemEffects;

// PKEY_Device_FriendlyName and PKEY_AudioEndpoint_GUID.
static const PROPERTYKEY kFriendlyName = {
    {0xa45c254e, 0xdf1c, 0x4efd, {0x80, 0x20, 0x67, 0xd1, 0x46, 0xa8, 0x50, 0xe0}}, 14};
static const PROPERTYKEY kEndpointGUID = {
    {0x1da5d803, 0xd492, 0x4edd, {0x8c, 0x23, 0xe0, 0xc0, 0xff, 0xee, 0x7f, 0x0e}}, 4};

static void copy_text(WCHAR *out, UINT32 length, const WCHAR *text) {
  if (out != NULL && length > 0 && text != NULL) lstrcpynW(out, text, (int)length);
}

/// A string property of `store` into `out`, if it has one.
static void read_string(IPropertyStore *store, const PROPERTYKEY *key, WCHAR *out, UINT32 length) {
  if (store == NULL || out == NULL || length == 0 || out[0] != 0) return;
  PROPVARIANT value;
  PropVariantInit(&value);
  if (SUCCEEDED(IPropertyStore_GetValue(store, key, &value)) && value.vt == VT_LPWSTR) {
    copy_text(out, length, value.pwszVal);
  }
  PropVariantClear(&value);
}

BOOL dspapo_endpoint_identity(
    const BYTE *data, UINT32 size, WCHAR *guid, UINT32 guidLength, WCHAR *name, UINT32 nameLength) {
  if (guid != NULL && guidLength > 0) guid[0] = 0;
  if (name != NULL && nameLength > 0) name[0] = 0;
  if (data == NULL || size < sizeof(InitSystemEffects)) return FALSE;
  InitSystemEffects init;
  CopyMemory(&init, data, sizeof init);

  UINT count = 0;
  if (init.devices != NULL && SUCCEEDED(IMMDeviceCollection_GetCount(init.devices, &count)) &&
      count > 0) {
    IMMDevice *device = NULL;
    if (SUCCEEDED(IMMDeviceCollection_Item(init.devices, count - 1, &device)) && device != NULL) {
      // An endpoint ID reads "{0.0.0.00000000}.{guid}".
      LPWSTR id = NULL;
      if (SUCCEEDED(IMMDevice_GetId(device, &id)) && id != NULL) {
        const WCHAR *brace = wcsrchr(id, L'{');
        if (brace != NULL && brace != id) copy_text(guid, guidLength, brace);
        CoTaskMemFree(id);
      }
      IPropertyStore *store = NULL;
      if (SUCCEEDED(IMMDevice_OpenPropertyStore(device, STGM_READ, &store)) && store != NULL) {
        read_string(store, &kFriendlyName, name, nameLength);
        IPropertyStore_Release(store);
      }
      IMMDevice_Release(device);
    }
  }
  read_string(init.endpointProperties, &kEndpointGUID, guid, guidLength);
  read_string(init.endpointProperties, &kFriendlyName, name, nameLength);
  return guid != NULL && guidLength > 0 && guid[0] == L'{';
}

// MARK: IAudioMediaType (only called, never implemented)

typedef struct IAudioMediaTypeVtbl {
  HRESULT(STDMETHODCALLTYPE *QueryInterface)(IAudioMediaType *, REFIID, void **);
  ULONG(STDMETHODCALLTYPE *AddRef)(IAudioMediaType *);
  ULONG(STDMETHODCALLTYPE *Release)(IAudioMediaType *);
  HRESULT(STDMETHODCALLTYPE *IsCompressedFormat)(IAudioMediaType *, BOOL *);
  HRESULT(STDMETHODCALLTYPE *IsEqual)(IAudioMediaType *, IAudioMediaType *, DWORD *);
  const void *(STDMETHODCALLTYPE *GetAudioFormat)(IAudioMediaType *);
  HRESULT(STDMETHODCALLTYPE *GetUncompressedAudioFormat)(
      IAudioMediaType *, UNCOMPRESSEDAUDIOFORMAT *);
} IAudioMediaTypeVtbl;

struct IAudioMediaType {
  const IAudioMediaTypeVtbl *lpVtbl;
};

HRESULT dspapo_media_type_format(IAudioMediaType *type, UNCOMPRESSEDAUDIOFORMAT *format) {
  if (type == NULL || format == NULL) return DSPAPO_E_POINTER;
  return type->lpVtbl->GetUncompressedAudioFormat(type, format);
}

void dspapo_media_type_retain(IAudioMediaType *type) {
  if (type != NULL) type->lpVtbl->AddRef(type);
}

// MARK: Swift side

INT32 dspapo_swift_claim(void);
void dspapo_swift_relinquish(INT32 slot);
HRESULT dspapo_swift_reset(INT32 slot);
HRESULT dspapo_swift_initialize(INT32 slot, UINT32 size, BYTE *data);
HRESULT dspapo_swift_is_format_supported(
    INT32 slot, IAudioMediaType *opposite, IAudioMediaType *requested,
    IAudioMediaType **supported);
HRESULT dspapo_swift_input_channel_count(INT32 slot, UINT32 *count);
HRESULT dspapo_swift_lock(
    INT32 slot, UINT32 inputCount, APO_CONNECTION_DESCRIPTOR **inputs, UINT32 outputCount,
    APO_CONNECTION_DESCRIPTOR **outputs);
HRESULT dspapo_swift_unlock(INT32 slot);
void dspapo_swift_process(
    INT32 slot, UINT32 inputCount, APO_CONNECTION_PROPERTY **inputs, UINT32 outputCount,
    APO_CONNECTION_PROPERTY **outputs);

// MARK: The object

typedef struct APOObject APOObject;

// Each interface is a pointer to its vtable at a fixed offset in the
// object, as COM's C binding lays them out.
typedef struct IAudioProcessingObject {
  const struct IAudioProcessingObjectVtbl *lpVtbl;
} IAudioProcessingObject;
typedef struct IAudioProcessingObjectRT {
  const struct IAudioProcessingObjectRTVtbl *lpVtbl;
} IAudioProcessingObjectRT;
typedef struct IAudioProcessingObjectConfiguration {
  const struct IAudioProcessingObjectConfigurationVtbl *lpVtbl;
} IAudioProcessingObjectConfiguration;
typedef struct IAudioSystemEffects {
  const struct IAudioSystemEffectsVtbl *lpVtbl;
} IAudioSystemEffects;

struct APOObject {
  /// The non-delegating IUnknown: the object's identity when aggregated.
  IUnknown inner;
  IAudioProcessingObject apo;
  IAudioProcessingObjectRT rt;
  IAudioProcessingObjectConfiguration configuration;
  IAudioSystemEffects effects;
  /// Where the interfaces' IUnknown methods go: the aggregating object, or
  /// `inner` when not aggregated.
  IUnknown *outer;
  volatile LONG references;
  INT32 slot;
};

#define OBJECT_OF(pointer, field) \
  ((APOObject *)((BYTE *)(pointer) - offsetof(APOObject, field)))

// MARK: Non-delegating IUnknown

static HRESULT STDMETHODCALLTYPE InnerQueryInterface(IUnknown *self, REFIID iid, void **out) {
  if (out == NULL) return DSPAPO_E_POINTER;
  APOObject *object = OBJECT_OF(self, inner);
  void *found = NULL;
  if (IsEqualIID(iid, &kIUnknown)) {
    found = &object->inner;
  } else if (IsEqualIID(iid, &kIAudioProcessingObject)) {
    found = &object->apo;
  } else if (IsEqualIID(iid, &kIAudioProcessingObjectRT)) {
    found = &object->rt;
  } else if (IsEqualIID(iid, &kIAudioProcessingObjectConfiguration)) {
    found = &object->configuration;
  } else if (IsEqualIID(iid, &kIAudioSystemEffects)) {
    found = &object->effects;
  }
  *out = found;
  if (found == NULL) return E_NOINTERFACE;
  ((IUnknown *)found)->lpVtbl->AddRef((IUnknown *)found);
  return DSPAPO_S_OK;
}

static ULONG STDMETHODCALLTYPE InnerAddRef(IUnknown *self) {
  return (ULONG)InterlockedIncrement(&OBJECT_OF(self, inner)->references);
}

static ULONG STDMETHODCALLTYPE InnerRelease(IUnknown *self) {
  APOObject *object = OBJECT_OF(self, inner);
  LONG remaining = InterlockedDecrement(&object->references);
  if (remaining == 0) {
    dspapo_swift_relinquish(object->slot);
    CoTaskMemFree(object);
  }
  return (ULONG)remaining;
}

static const IUnknownVtbl kInnerVtbl = {InnerQueryInterface, InnerAddRef, InnerRelease};

// MARK: Delegating IUnknown, one set per interface

#define DELEGATING_UNKNOWN(Interface, field)                                              \
  static HRESULT STDMETHODCALLTYPE field##QueryInterface(                                 \
      Interface *self, REFIID iid, void **out) {                                          \
    IUnknown *outer = OBJECT_OF(self, field)->outer;                                      \
    return outer->lpVtbl->QueryInterface(outer, iid, out);                                \
  }                                                                                       \
  static ULONG STDMETHODCALLTYPE field##AddRef(Interface *self) {                         \
    IUnknown *outer = OBJECT_OF(self, field)->outer;                                      \
    return outer->lpVtbl->AddRef(outer);                                                  \
  }                                                                                       \
  static ULONG STDMETHODCALLTYPE field##Release(Interface *self) {                        \
    IUnknown *outer = OBJECT_OF(self, field)->outer;                                      \
    return outer->lpVtbl->Release(outer);                                                 \
  }

DELEGATING_UNKNOWN(IAudioProcessingObject, apo)
DELEGATING_UNKNOWN(IAudioProcessingObjectRT, rt)
DELEGATING_UNKNOWN(IAudioProcessingObjectConfiguration, configuration)
DELEGATING_UNKNOWN(IAudioSystemEffects, effects)

#define SLOT(self, field) (OBJECT_OF(self, field)->slot)

// MARK: IAudioProcessingObject

typedef struct IAudioProcessingObjectVtbl {
  HRESULT(STDMETHODCALLTYPE *QueryInterface)(IAudioProcessingObject *, REFIID, void **);
  ULONG(STDMETHODCALLTYPE *AddRef)(IAudioProcessingObject *);
  ULONG(STDMETHODCALLTYPE *Release)(IAudioProcessingObject *);
  HRESULT(STDMETHODCALLTYPE *Reset)(IAudioProcessingObject *);
  HRESULT(STDMETHODCALLTYPE *GetLatency)(IAudioProcessingObject *, LONGLONG *);
  HRESULT(STDMETHODCALLTYPE *GetRegistrationProperties)(IAudioProcessingObject *, void **);
  HRESULT(STDMETHODCALLTYPE *Initialize)(IAudioProcessingObject *, UINT32, BYTE *);
  HRESULT(STDMETHODCALLTYPE *IsInputFormatSupported)(
      IAudioProcessingObject *, IAudioMediaType *, IAudioMediaType *, IAudioMediaType **);
  HRESULT(STDMETHODCALLTYPE *IsOutputFormatSupported)(
      IAudioProcessingObject *, IAudioMediaType *, IAudioMediaType *, IAudioMediaType **);
  HRESULT(STDMETHODCALLTYPE *GetInputChannelCount)(IAudioProcessingObject *, UINT32 *);
} IAudioProcessingObjectVtbl;

/// APO_REG_PROPERTIES with room for one interface.
typedef struct RegistrationProperties {
  CLSID clsid;
  INT32 flags;
  WCHAR friendlyName[256];
  WCHAR copyright[256];
  UINT32 majorVersion;
  UINT32 minorVersion;
  UINT32 minInputConnections;
  UINT32 maxInputConnections;
  UINT32 minOutputConnections;
  UINT32 maxOutputConnections;
  UINT32 maxInstances;
  UINT32 interfaceCount;
  IID interfaces[1];
} RegistrationProperties;

// APO_FLAG_INPLACE | APO_FLAG_DEFAULT (rate, channels and sample size
// must match across input and output). Keep in step with packaging/windows/install.ps1.
enum { kRegistrationFlags = 0x1 | 0x2 | 0x4 | 0x8 };

static HRESULT STDMETHODCALLTYPE APOReset(IAudioProcessingObject *self) {
  return dspapo_swift_reset(SLOT(self, apo));
}

static HRESULT STDMETHODCALLTYPE APOGetLatency(IAudioProcessingObject *self, LONGLONG *latency) {
  (void)self;
  if (latency == NULL) return DSPAPO_E_POINTER;
  *latency = 0;
  return DSPAPO_S_OK;
}

static HRESULT STDMETHODCALLTYPE APOGetRegistrationProperties(
    IAudioProcessingObject *self, void **out) {
  (void)self;
  if (out == NULL) return DSPAPO_E_POINTER;
  RegistrationProperties *properties = CoTaskMemAlloc(sizeof *properties);
  *out = properties;
  if (properties == NULL) return DSPAPO_E_OUTOFMEMORY;
  ZeroMemory(properties, sizeof *properties);
  properties->clsid = kClassID;
  properties->flags = kRegistrationFlags;
  lstrcpynW(properties->friendlyName, L"DSPMonitor", 256);
  lstrcpynW(properties->copyright, L"Copyright (c) 2026 Yue Wang", 256);
  properties->majorVersion = 1;
  properties->minorVersion = 0;
  properties->minInputConnections = 1;
  properties->maxInputConnections = 1;
  properties->minOutputConnections = 1;
  properties->maxOutputConnections = 1;
  properties->maxInstances = 0xffffffff;
  properties->interfaceCount = 1;
  properties->interfaces[0] = kIAudioSystemEffects;
  return DSPAPO_S_OK;
}

static HRESULT STDMETHODCALLTYPE APOInitialize(
    IAudioProcessingObject *self, UINT32 size, BYTE *data) {
  return dspapo_swift_initialize(SLOT(self, apo), size, data);
}

static HRESULT STDMETHODCALLTYPE APOIsInputFormatSupported(
    IAudioProcessingObject *self, IAudioMediaType *output, IAudioMediaType *requested,
    IAudioMediaType **supported) {
  return dspapo_swift_is_format_supported(SLOT(self, apo), output, requested, supported);
}

static HRESULT STDMETHODCALLTYPE APOIsOutputFormatSupported(
    IAudioProcessingObject *self, IAudioMediaType *input, IAudioMediaType *requested,
    IAudioMediaType **supported) {
  return dspapo_swift_is_format_supported(SLOT(self, apo), input, requested, supported);
}

static HRESULT STDMETHODCALLTYPE APOGetInputChannelCount(
    IAudioProcessingObject *self, UINT32 *count) {
  return dspapo_swift_input_channel_count(SLOT(self, apo), count);
}

static const IAudioProcessingObjectVtbl kAPOVtbl = {
    apoQueryInterface,
    apoAddRef,
    apoRelease,
    APOReset,
    APOGetLatency,
    APOGetRegistrationProperties,
    APOInitialize,
    APOIsInputFormatSupported,
    APOIsOutputFormatSupported,
    APOGetInputChannelCount,
};

// MARK: IAudioProcessingObjectRT

typedef struct IAudioProcessingObjectRTVtbl {
  HRESULT(STDMETHODCALLTYPE *QueryInterface)(IAudioProcessingObjectRT *, REFIID, void **);
  ULONG(STDMETHODCALLTYPE *AddRef)(IAudioProcessingObjectRT *);
  ULONG(STDMETHODCALLTYPE *Release)(IAudioProcessingObjectRT *);
  void(STDMETHODCALLTYPE *APOProcess)(
      IAudioProcessingObjectRT *, UINT32, APO_CONNECTION_PROPERTY **, UINT32,
      APO_CONNECTION_PROPERTY **);
  UINT32(STDMETHODCALLTYPE *CalcInputFrames)(IAudioProcessingObjectRT *, UINT32);
  UINT32(STDMETHODCALLTYPE *CalcOutputFrames)(IAudioProcessingObjectRT *, UINT32);
} IAudioProcessingObjectRTVtbl;

static void STDMETHODCALLTYPE RTProcess(
    IAudioProcessingObjectRT *self, UINT32 inputCount, APO_CONNECTION_PROPERTY **inputs,
    UINT32 outputCount, APO_CONNECTION_PROPERTY **outputs) {
  dspapo_swift_process(SLOT(self, rt), inputCount, inputs, outputCount, outputs);
}

// Frames in equal frames out: the APO neither resamples nor buffers.
static UINT32 STDMETHODCALLTYPE RTCalcFrames(IAudioProcessingObjectRT *self, UINT32 frames) {
  (void)self;
  return frames;
}

static const IAudioProcessingObjectRTVtbl kRTVtbl = {
    rtQueryInterface, rtAddRef, rtRelease, RTProcess, RTCalcFrames, RTCalcFrames,
};

// MARK: IAudioProcessingObjectConfiguration

typedef struct IAudioProcessingObjectConfigurationVtbl {
  HRESULT(STDMETHODCALLTYPE *QueryInterface)(
      IAudioProcessingObjectConfiguration *, REFIID, void **);
  ULONG(STDMETHODCALLTYPE *AddRef)(IAudioProcessingObjectConfiguration *);
  ULONG(STDMETHODCALLTYPE *Release)(IAudioProcessingObjectConfiguration *);
  HRESULT(STDMETHODCALLTYPE *LockForProcess)(
      IAudioProcessingObjectConfiguration *, UINT32, APO_CONNECTION_DESCRIPTOR **, UINT32,
      APO_CONNECTION_DESCRIPTOR **);
  HRESULT(STDMETHODCALLTYPE *UnlockForProcess)(IAudioProcessingObjectConfiguration *);
} IAudioProcessingObjectConfigurationVtbl;

static HRESULT STDMETHODCALLTYPE ConfigurationLock(
    IAudioProcessingObjectConfiguration *self, UINT32 inputCount,
    APO_CONNECTION_DESCRIPTOR **inputs, UINT32 outputCount,
    APO_CONNECTION_DESCRIPTOR **outputs) {
  return dspapo_swift_lock(SLOT(self, configuration), inputCount, inputs, outputCount, outputs);
}

static HRESULT STDMETHODCALLTYPE ConfigurationUnlock(IAudioProcessingObjectConfiguration *self) {
  return dspapo_swift_unlock(SLOT(self, configuration));
}

static const IAudioProcessingObjectConfigurationVtbl kConfigurationVtbl = {
    configurationQueryInterface, configurationAddRef, configurationRelease,
    ConfigurationLock, ConfigurationUnlock,
};

// MARK: IAudioSystemEffects (a marker: no methods of its own)

typedef struct IAudioSystemEffectsVtbl {
  HRESULT(STDMETHODCALLTYPE *QueryInterface)(IAudioSystemEffects *, REFIID, void **);
  ULONG(STDMETHODCALLTYPE *AddRef)(IAudioSystemEffects *);
  ULONG(STDMETHODCALLTYPE *Release)(IAudioSystemEffects *);
} IAudioSystemEffectsVtbl;

static const IAudioSystemEffectsVtbl kEffectsVtbl = {
    effectsQueryInterface, effectsAddRef, effectsRelease,
};

// MARK: Class factory

static HRESULT STDMETHODCALLTYPE FactoryQueryInterface(
    IClassFactory *self, REFIID iid, void **out) {
  if (out == NULL) return DSPAPO_E_POINTER;
  if (IsEqualIID(iid, &kIUnknown) || IsEqualIID(iid, &kIClassFactory)) {
    *out = self;
    return DSPAPO_S_OK;
  }
  *out = NULL;
  return E_NOINTERFACE;
}

// The factory is static, and the DLL never unloads (see DllCanUnloadNow).
static ULONG STDMETHODCALLTYPE FactoryAddRef(IClassFactory *self) {
  (void)self;
  return 2;
}

static ULONG STDMETHODCALLTYPE FactoryRelease(IClassFactory *self) {
  (void)self;
  return 1;
}

static HRESULT STDMETHODCALLTYPE FactoryCreateInstance(
    IClassFactory *self, IUnknown *outer, REFIID iid, void **out) {
  (void)self;
  if (out == NULL) return DSPAPO_E_POINTER;
  *out = NULL;
  // An aggregating caller must ask for the inner IUnknown.
  if (outer != NULL && !IsEqualIID(iid, &kIUnknown)) return CLASS_E_NOAGGREGATION;

  INT32 slot = dspapo_swift_claim();
  if (slot < 0) return DSPAPO_E_OUTOFMEMORY;
  APOObject *object = CoTaskMemAlloc(sizeof *object);
  if (object == NULL) {
    dspapo_swift_relinquish(slot);
    return DSPAPO_E_OUTOFMEMORY;
  }
  object->inner.lpVtbl = (IUnknownVtbl *)&kInnerVtbl;
  object->apo.lpVtbl = &kAPOVtbl;
  object->rt.lpVtbl = &kRTVtbl;
  object->configuration.lpVtbl = &kConfigurationVtbl;
  object->effects.lpVtbl = &kEffectsVtbl;
  object->outer = outer != NULL ? outer : &object->inner;
  object->references = 1;
  object->slot = slot;

  HRESULT result = InnerQueryInterface(&object->inner, iid, out);
  InnerRelease(&object->inner);
  return result;
}

static HRESULT STDMETHODCALLTYPE FactoryLockServer(IClassFactory *self, BOOL lock) {
  (void)self;
  (void)lock;
  return DSPAPO_S_OK;
}

static const IClassFactoryVtbl kFactoryVtbl = {
    FactoryQueryInterface, FactoryAddRef, FactoryRelease, FactoryCreateInstance,
    FactoryLockServer,
};

static IClassFactory gFactory = {(IClassFactoryVtbl *)&kFactoryVtbl};

// MARK: DLL exports

HRESULT STDAPICALLTYPE DllGetClassObject(REFCLSID clsid, REFIID iid, LPVOID *out) {
  if (out == NULL) return DSPAPO_E_POINTER;
  *out = NULL;
  if (!IsEqualCLSID(clsid, &kClassID)) return CLASS_E_CLASSNOTAVAILABLE;
  return FactoryQueryInterface(&gFactory, iid, out);
}

// Never: instances are tracked in Swift, and a thread watching the
// configuration file runs for the life of the process.
HRESULT STDAPICALLTYPE DllCanUnloadNow(void) { return S_FALSE; }
