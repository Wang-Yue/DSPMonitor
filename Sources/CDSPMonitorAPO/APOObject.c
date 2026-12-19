// COM plumbing for the DSPMonitor APO: the object layout, its vtables,
// QueryInterface and reference counting (with aggregation, which the audio
// engine uses), the class factory, and the two COM DLL exports. It holds no
// APO logic: each APO method forwards to a Swift function (the
// `dspapo_swift_*` declarations below) along with the instance's slot.
//
// It also reads the endpoint's volume for Swift, which never sets it: from
// the engine's volume notifications (IAudioProcessingObjectNotifications,
// which Windows 11 offers only to an APO with IAudioSystemEffects3), and
// once after Initialize on a thread of its own, so the level is known
// before the first notification (and on Windows 10, which sends none).

#include "CDSPMonitorAPO.h"

#define COBJMACROS
#include <mmdeviceapi.h>
#include <endpointvolume.h>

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
static const IID kIAudioSystemEffects2 = {
    0xbafe99d2, 0x7436, 0x44ce, {0x9e, 0x0e, 0x4d, 0x89, 0xaf, 0xbf, 0xff, 0x56}};
static const IID kIAudioSystemEffects3 = {
    0xc58b31cd, 0xfc6a, 0x4255, {0xbc, 0x1f, 0xad, 0x29, 0xbb, 0x0a, 0x4a, 0x17}};
static const IID kIAudioProcessingObjectNotifications = {
    0x56b0c76f, 0x02fd, 0x4b21, {0xa5, 0x2e, 0x9f, 0x82, 0x19, 0xfc, 0x86, 0xe4}};
static const IID kIAudioEndpointVolume = {
    0x5cdf2c82, 0x841e, 0x4546, {0x97, 0x22, 0x0c, 0xf7, 0x40, 0x78, 0x22, 0x9a}};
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

// APOInitSystemEffects3 (audioengineextensionapo.h), which Windows 11
// passes to an APO with IAudioSystemEffects3: its device collection sits
// one pointer earlier.
typedef struct InitSystemEffects3 {
  APOInitBaseStruct base;
  IPropertyStore *endpointProperties;
  IUnknown *serviceProvider;
  IMMDeviceCollection *devices;
  UINT softwareIoDevice;
  UINT softwareIoConnector;
  GUID processingMode;
  BOOL discoveryOnly;
} InitSystemEffects3;

/// The device collection in an APOInitSystemEffects(2/3), or NULL, and
/// (when `properties` is given) the endpoint's property store.
static IMMDeviceCollection *init_devices(const BYTE *data, UINT32 size, IPropertyStore **properties) {
  if (properties != NULL) *properties = NULL;
  if (data == NULL) return NULL;
  if (size == sizeof(InitSystemEffects3)) {
    InitSystemEffects3 init;
    CopyMemory(&init, data, sizeof init);
    if (properties != NULL) *properties = init.endpointProperties;
    return init.devices;
  }
  if (size < sizeof(InitSystemEffects)) return NULL;
  InitSystemEffects init;
  CopyMemory(&init, data, sizeof init);
  if (properties != NULL) *properties = init.endpointProperties;
  return init.devices;
}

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

/// The endpoint device, AddRef'd, or NULL.
static IMMDevice *copy_endpoint_device(const BYTE *data, UINT32 size) {
  IMMDeviceCollection *devices = init_devices(data, size, NULL);
  UINT count = 0;
  IMMDevice *device = NULL;
  if (devices != NULL && SUCCEEDED(IMMDeviceCollection_GetCount(devices, &count)) &&
      count > 0 && SUCCEEDED(IMMDeviceCollection_Item(devices, count - 1, &device))) {
    return device;
  }
  return NULL;
}

BOOL dspapo_endpoint_identity(
    const BYTE *data, UINT32 size, WCHAR *guid, UINT32 guidLength, WCHAR *name, UINT32 nameLength) {
  if (guid != NULL && guidLength > 0) guid[0] = 0;
  if (name != NULL && nameLength > 0) name[0] = 0;
  IPropertyStore *properties = NULL;
  IMMDeviceCollection *devices = init_devices(data, size, &properties);

  UINT count = 0;
  if (devices != NULL && SUCCEEDED(IMMDeviceCollection_GetCount(devices, &count)) && count > 0) {
    IMMDevice *device = NULL;
    if (SUCCEEDED(IMMDeviceCollection_Item(devices, count - 1, &device)) && device != NULL) {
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
  read_string(properties, &kEndpointGUID, guid, guidLength);
  read_string(properties, &kFriendlyName, name, nameLength);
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
void dspapo_swift_volume(INT32 slot, float decibels, BOOL muted, BOOL initial);
void dspapo_swift_volume_unreadable(INT32 slot, HRESULT result);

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
typedef struct IAudioProcessingObjectNotifications {
  const struct IAudioProcessingObjectNotificationsVtbl *lpVtbl;
} IAudioProcessingObjectNotifications;

struct APOObject {
  /// The non-delegating IUnknown: the object's identity when aggregated.
  IUnknown inner;
  IAudioProcessingObject apo;
  IAudioProcessingObjectRT rt;
  IAudioProcessingObjectConfiguration configuration;
  IAudioSystemEffects effects;
  IAudioProcessingObjectNotifications notifications;
  /// Where the interfaces' IUnknown methods go: the aggregating object, or
  /// `inner` when not aggregated.
  IUnknown *outer;
  volatile LONG references;
  INT32 slot;
  /// The endpoint (AddRef'd), from Initialize.
  IMMDevice *endpoint;
  /// A thread reading the endpoint volume runs; read once more.
  volatile LONG reading;
  volatile LONG readAgain;
  BOOL readInitial;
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
  } else if (IsEqualIID(iid, &kIAudioSystemEffects) || IsEqualIID(iid, &kIAudioSystemEffects2) ||
             IsEqualIID(iid, &kIAudioSystemEffects3)) {
    found = &object->effects;
  } else if (IsEqualIID(iid, &kIAudioProcessingObjectNotifications)) {
    found = &object->notifications;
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
    if (object->endpoint != NULL) IMMDevice_Release(object->endpoint);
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
DELEGATING_UNKNOWN(IAudioProcessingObjectNotifications, notifications)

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

/// APO_REG_PROPERTIES with room for three interfaces.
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
  IID interfaces[3];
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
  properties->interfaceCount = 3;
  properties->interfaces[0] = kIAudioSystemEffects;
  properties->interfaces[1] = kIAudioSystemEffects3;
  properties->interfaces[2] = kIAudioProcessingObjectNotifications;
  return DSPAPO_S_OK;
}

static void request_volume_read(APOObject *object, BOOL initial);

static HRESULT STDMETHODCALLTYPE APOInitialize(
    IAudioProcessingObject *self, UINT32 size, BYTE *data) {
  HRESULT result = dspapo_swift_initialize(SLOT(self, apo), size, data);
  APOObject *object = OBJECT_OF(self, apo);
  if (SUCCEEDED(result) && object->endpoint == NULL) {
    object->endpoint = copy_endpoint_device(data, size);
    if (object->endpoint != NULL) request_volume_read(object, TRUE);
  }
  return result;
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

// MARK: IAudioSystemEffects3 (and the IAudioSystemEffects2 and
// IAudioSystemEffects it extends)
//
// Implementing it is what has Windows 11 offer the APO notifications
// (IAudioProcessingObjectNotifications), and initialize it with
// APOInitSystemEffects3. It lists no effects, and none the user can turn
// off.

typedef struct IAudioSystemEffectsVtbl {
  HRESULT(STDMETHODCALLTYPE *QueryInterface)(IAudioSystemEffects *, REFIID, void **);
  ULONG(STDMETHODCALLTYPE *AddRef)(IAudioSystemEffects *);
  ULONG(STDMETHODCALLTYPE *Release)(IAudioSystemEffects *);
  // IAudioSystemEffects2
  HRESULT(STDMETHODCALLTYPE *GetEffectsList)(IAudioSystemEffects *, GUID **, UINT *, HANDLE);
  // IAudioSystemEffects3
  HRESULT(STDMETHODCALLTYPE *GetControllableSystemEffectsList)(
      IAudioSystemEffects *, void **, UINT *, HANDLE);
  HRESULT(STDMETHODCALLTYPE *SetAudioSystemEffectState)(IAudioSystemEffects *, GUID, INT32);
} IAudioSystemEffectsVtbl;

static HRESULT STDMETHODCALLTYPE EffectsGetEffectsList(
    IAudioSystemEffects *self, GUID **effects, UINT *count, HANDLE event) {
  (void)self;
  (void)event;
  if (effects == NULL || count == NULL) return DSPAPO_E_POINTER;
  *effects = NULL;
  *count = 0;
  return DSPAPO_S_OK;
}

static HRESULT STDMETHODCALLTYPE EffectsGetControllableList(
    IAudioSystemEffects *self, void **effects, UINT *count, HANDLE event) {
  (void)self;
  (void)event;
  if (effects == NULL || count == NULL) return DSPAPO_E_POINTER;
  *effects = NULL;
  *count = 0;
  return DSPAPO_S_OK;
}

static HRESULT STDMETHODCALLTYPE EffectsSetState(IAudioSystemEffects *self, GUID effect, INT32 state) {
  (void)self;
  (void)effect;
  (void)state;
  return DSPAPO_E_INVALIDARG;
}

static const IAudioSystemEffectsVtbl kEffectsVtbl = {
    effectsQueryInterface, effectsAddRef, effectsRelease,
    EffectsGetEffectsList, EffectsGetControllableList, EffectsSetState,
};

// MARK: IAudioProcessingObjectNotifications (audioengineextensionapo.h)

enum {
  kNotificationEndpointVolume = 1,
  /// With the volume in dB; Windows 11 22H2 (build 22621) and later.
  kNotificationEndpointVolume2 = 4,
};

/// AUDIO_VOLUME_NOTIFICATION_DATA2.
typedef struct VolumeData2 {
  AUDIO_VOLUME_NOTIFICATION_DATA *notificationData;
  float masterVolumeInDb;
  float volumeMinInDb;
  float volumeMaxInDb;
  float volumeIncrementInDb;
  UINT step;
  UINT stepCount;
  float channelVolumesInDb[1];
} VolumeData2;

/// APO_NOTIFICATION, as far as the volume members go (the union's other
/// members are larger; only these are read).
typedef struct Notification {
  INT32 type;
  union {
    /// AUDIO_ENDPOINT_VOLUME_CHANGE_NOTIFICATION(2): the endpoint, then the
    /// data.
    struct {
      IMMDevice *endpoint;
      void *volume;
    } volumeChange;
  };
} Notification;

/// APO_NOTIFICATION_DESCRIPTOR: its largest member is an IMMDevice* and a
/// GUID.
typedef struct NotificationDescriptor {
  INT32 type;
  union {
    IMMDevice *device;
    struct {
      IMMDevice *device;
      GUID context;
    } largest;
  };
} NotificationDescriptor;

typedef struct IAudioProcessingObjectNotificationsVtbl {
  HRESULT(STDMETHODCALLTYPE *QueryInterface)(IAudioProcessingObjectNotifications *, REFIID, void **);
  ULONG(STDMETHODCALLTYPE *AddRef)(IAudioProcessingObjectNotifications *);
  ULONG(STDMETHODCALLTYPE *Release)(IAudioProcessingObjectNotifications *);
  HRESULT(STDMETHODCALLTYPE *GetApoNotificationRegistrationInfo)(
      IAudioProcessingObjectNotifications *, NotificationDescriptor **, DWORD *);
  void(STDMETHODCALLTYPE *HandleNotification)(IAudioProcessingObjectNotifications *, Notification *);
} IAudioProcessingObjectNotificationsVtbl;

/// Whether the engine sends volumes in dB (build 22621 and later).
static BOOL has_volume_in_db(void) {
  typedef LONG(WINAPI * GetVersion)(OSVERSIONINFOW *);
  HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
  GetVersion get = ntdll != NULL ? (GetVersion)(void *)GetProcAddress(ntdll, "RtlGetVersion") : NULL;
  OSVERSIONINFOW version;
  ZeroMemory(&version, sizeof version);
  version.dwOSVersionInfoSize = sizeof version;
  return get != NULL && get(&version) == 0 && version.dwBuildNumber >= 22621;
}

/// The loudest of `count` channel levels, else `master`.
static float loudest(float master, const float *channels, UINT count) {
  if (count == 0) return master;
  float level = channels[0];
  for (UINT i = 1; i < count; i++) {
    if (channels[i] > level) level = channels[i];
  }
  return level;
}

/// The endpoint volume, through IAudioEndpointVolume. Never on the
/// engine's own calls: it asks the audio service, which may be waiting on
/// the engine then.
static HRESULT read_endpoint_volume(IMMDevice *device, float *decibels, BOOL *muted) {
  IAudioEndpointVolume *volume = NULL;
  HRESULT result = IMMDevice_Activate(device, &kIAudioEndpointVolume, CLSCTX_ALL, NULL, (void **)&volume);
  if (FAILED(result)) return result;
  if (volume == NULL) return E_NOINTERFACE;
  float master = 0;
  UINT count = 0;
  result = IAudioEndpointVolume_GetMasterVolumeLevel(volume, &master);
  if (SUCCEEDED(result)) result = IAudioEndpointVolume_GetMute(volume, muted);
  if (SUCCEEDED(result) && SUCCEEDED(IAudioEndpointVolume_GetChannelCount(volume, &count))) {
    float channels[64];
    UINT read = 0;
    for (UINT i = 0; i < count && read < 64; i++) {
      if (SUCCEEDED(IAudioEndpointVolume_GetChannelVolumeLevel(volume, i, &channels[read]))) read++;
    }
    master = loudest(master, channels, read);
  }
  if (SUCCEEDED(result)) *decibels = master;
  IAudioEndpointVolume_Release(volume);
  return result;
}

static DWORD WINAPI VolumeReader(LPVOID parameter) {
  APOObject *object = parameter;
  HRESULT com = CoInitializeEx(NULL, COINIT_MULTITHREADED);
  BOOL initial = object->readInitial;
  for (;;) {
    while (InterlockedExchange(&object->readAgain, 0) != 0) {
      float decibels = 0;
      BOOL muted = FALSE;
      HRESULT result = read_endpoint_volume(object->endpoint, &decibels, &muted);
      if (SUCCEEDED(result)) {
        dspapo_swift_volume(object->slot, decibels, muted, initial);
      } else {
        dspapo_swift_volume_unreadable(object->slot, result);
      }
      initial = FALSE;
    }
    InterlockedExchange(&object->reading, 0);
    // A request that came in after the last read and saw this thread still
    // running: take it on again.
    if (object->readAgain == 0 || InterlockedCompareExchange(&object->reading, 1, 0) != 0) break;
  }
  if (SUCCEEDED(com)) CoUninitialize();
  InnerRelease(&object->inner);
  return 0;
}

/// Read the endpoint volume on a thread of its own (one at a time), which
/// keeps the object alive until it is done.
static void request_volume_read(APOObject *object, BOOL initial) {
  InterlockedExchange(&object->readAgain, 1);
  if (InterlockedCompareExchange(&object->reading, 1, 0) != 0) return;
  object->readInitial = initial;
  InnerAddRef(&object->inner);
  HANDLE thread = CreateThread(NULL, 0, VolumeReader, object, 0, NULL);
  if (thread != NULL) {
    CloseHandle(thread);
  } else {
    InterlockedExchange(&object->reading, 0);
    InnerRelease(&object->inner);
  }
}

static HRESULT STDMETHODCALLTYPE NotificationsRegistrationInfo(
    IAudioProcessingObjectNotifications *self, NotificationDescriptor **out, DWORD *count) {
  if (out == NULL || count == NULL) return DSPAPO_E_POINTER;
  *out = NULL;
  *count = 0;
  APOObject *object = OBJECT_OF(self, notifications);
  if (object->endpoint == NULL) return DSPAPO_S_OK;
  NotificationDescriptor *descriptor = CoTaskMemAlloc(sizeof *descriptor);
  if (descriptor == NULL) return DSPAPO_E_OUTOFMEMORY;
  ZeroMemory(descriptor, sizeof *descriptor);
  descriptor->type = has_volume_in_db() ? kNotificationEndpointVolume2 : kNotificationEndpointVolume;
  // The engine releases it.
  IMMDevice_AddRef(object->endpoint);
  descriptor->device = object->endpoint;
  *out = descriptor;
  *count = 1;
  return DSPAPO_S_OK;
}

static void STDMETHODCALLTYPE NotificationsHandle(
    IAudioProcessingObjectNotifications *self, Notification *notification) {
  APOObject *object = OBJECT_OF(self, notifications);
  if (notification == NULL || object->endpoint == NULL) return;
  if (notification->type == kNotificationEndpointVolume2) {
    const VolumeData2 *data = notification->volumeChange.volume;
    if (data == NULL || data->notificationData == NULL) return;
    UINT channels = data->notificationData->nChannels;
    dspapo_swift_volume(
        object->slot, loudest(data->masterVolumeInDb, data->channelVolumesInDb, channels),
        data->notificationData->bMuted, FALSE);
  } else if (notification->type == kNotificationEndpointVolume) {
    // Only the slider positions: read the level in dB.
    request_volume_read(object, FALSE);
  }
}

static const IAudioProcessingObjectNotificationsVtbl kNotificationsVtbl = {
    notificationsQueryInterface, notificationsAddRef, notificationsRelease,
    NotificationsRegistrationInfo, NotificationsHandle,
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
  object->notifications.lpVtbl = &kNotificationsVtbl;
  object->outer = outer != NULL ? outer : &object->inner;
  object->references = 1;
  object->slot = slot;
  object->endpoint = NULL;
  object->reading = 0;
  object->readAgain = 0;
  object->readInitial = FALSE;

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
