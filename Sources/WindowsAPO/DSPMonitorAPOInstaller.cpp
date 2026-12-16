#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <Windows.h>
#include <mmdeviceapi.h>
#include <propvarutil.h>

#include <algorithm>
#include <cerrno>
#include <cwchar>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <iterator>
#include <memory>
#include <string>
#include <utility>
#include <vector>

namespace {

const CLSID CLSID_DSPMonitorAPO = {
    0x4e8d9f72, 0x3985, 0x4f5c, {0xa8, 0x11, 0x5d, 0x2d, 0x4b, 0x93, 0x70, 0x61}};
const PROPERTYKEY PKEY_DSPMonitorEndpointEffect = {
    {0xd04e05a6, 0x594b, 0x4fb6, {0xa8, 0x0d, 0x01, 0xaf, 0x5e, 0xed, 0x7d, 0x1d}}, 7};
constexpr wchar_t kEndpointEffectValueName[] =
    L"{D04E05A6-594B-4FB6-A80D-01AF5EED7D1D},7";
constexpr wchar_t kCompositeEndpointEffectValueName[] =
    L"{D04E05A6-594B-4FB6-A80D-01AF5EED7D1D},15";
constexpr wchar_t kLegacyEndpointEffectValueName[] =
    L"{D04E05A6-594B-4FB6-A80D-01AF5EEDD7D1},7";
constexpr wchar_t kEfxProcessingModesValueName[] =
    L"{D3993A3F-99C2-4402-B5EC-A92A0367664B},7";
constexpr wchar_t kDefaultProcessingMode[] =
    L"{C18E2F7E-933D-4965-B7D1-1EEF228D2AF3}";
constexpr wchar_t kAbsentMultiSzValue[] = L"__DSPMONITOR_NO_PREVIOUS_MULTISZ__";
constexpr wchar_t kAbsentModesValue[] = L"__DSPMONITOR_NO_PREVIOUS_MODES__";
const PROPERTYKEY PKEY_DSPMonitorFriendlyName = {
    {0xa45c254e, 0xdf1c, 0x4efd, {0x80, 0x20, 0x67, 0xd1, 0x46, 0xa8, 0x50, 0xe0}}, 14};

constexpr wchar_t kAbsentValue[] = L"__DSPMONITOR_NO_PREVIOUS_EFFECT__";
constexpr wchar_t kBackupKey[] = L"SOFTWARE\\DSPMonitor\\APOEndpointBackups";

template <typename T>
class ComPtr {
public:
    ~ComPtr() {
        if (value_ != nullptr) {
            value_->Release();
        }
    }

    T** Put() {
        if (value_ != nullptr) {
            value_->Release();
            value_ = nullptr;
        }
        return &value_;
    }

    T* Get() const { return value_; }
    T* operator->() const { return value_; }

private:
    T* value_ = nullptr;
};

struct Endpoint {
    std::wstring id;
    std::wstring name;
};

HRESULT GetProgramDataDirectory(std::filesystem::path& path) {
    wchar_t value[MAX_PATH]{};
    const DWORD length = GetEnvironmentVariableW(
        L"ProgramData", value, static_cast<DWORD>(std::size(value)));
    if (length == 0) {
        return HRESULT_FROM_WIN32(GetLastError());
    }
    if (length >= std::size(value)) {
        return HRESULT_FROM_WIN32(ERROR_INSUFFICIENT_BUFFER);
    }
    path = value;
    return S_OK;
}

HRESULT EnsureDefaultConfig() {
    try {
        std::filesystem::path directory;
        HRESULT result = GetProgramDataDirectory(directory);
        if (FAILED(result)) {
            return result;
        }
        directory /= L"DSPMonitor";
        std::filesystem::create_directories(directory);
        const auto configPath = directory / L"config.json";
        if (std::filesystem::exists(configPath)) {
            return S_OK;
        }

        std::ofstream config(configPath, std::ios::binary);
        if (!config) {
            return HRESULT_FROM_WIN32(ERROR_ACCESS_DENIED);
        }
        config <<
            "{\n"
            "  \"devices\": {\n"
            "    \"samplerate\": 48000,\n"
            "    \"chunksize\": 1024,\n"
            "    \"capture\": { \"type\": \"WindowsAPO\", \"channels\": 2 },\n"
            "    \"playback\": { \"type\": \"WindowsAPO\", \"channels\": 2 }\n"
            "  },\n"
            "  \"filters\": {},\n"
            "  \"pipeline\": []\n"
            "}\n";
        return config ? S_OK : HRESULT_FROM_WIN32(ERROR_WRITE_FAULT);
    } catch (const std::bad_alloc&) {
        return E_OUTOFMEMORY;
    } catch (const std::filesystem::filesystem_error&) {
        return HRESULT_FROM_WIN32(ERROR_PATH_NOT_FOUND);
    }
}

bool IsElevated() {
    HANDLE token = nullptr;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) {
        return false;
    }
    TOKEN_ELEVATION elevation{};
    DWORD size = sizeof(elevation);
    const BOOL success = GetTokenInformation(
        token, TokenElevation, &elevation, sizeof(elevation), &size);
    CloseHandle(token);
    return success && elevation.TokenIsElevated != 0;
}

HRESULT EnumerateEndpoints(std::vector<Endpoint>& endpoints) {
    ComPtr<IMMDeviceEnumerator> enumerator;
    HRESULT result = CoCreateInstance(
        __uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
        __uuidof(IMMDeviceEnumerator), reinterpret_cast<void**>(enumerator.Put()));
    if (FAILED(result)) {
        return result;
    }

    ComPtr<IMMDeviceCollection> collection;
    result = enumerator->EnumAudioEndpoints(eRender, DEVICE_STATE_ACTIVE, collection.Put());
    if (FAILED(result)) {
        return result;
    }

    UINT count = 0;
    result = collection->GetCount(&count);
    if (FAILED(result)) {
        return result;
    }
    for (UINT index = 0; index < count; ++index) {
        ComPtr<IMMDevice> device;
        result = collection->Item(index, device.Put());
        if (FAILED(result)) {
            return result;
        }

        LPWSTR rawId = nullptr;
        result = device->GetId(&rawId);
        if (FAILED(result)) {
            return result;
        }
        std::unique_ptr<wchar_t, decltype(&CoTaskMemFree)> idOwner(rawId, CoTaskMemFree);
        Endpoint endpoint;
        endpoint.id = rawId;

        ComPtr<IPropertyStore> properties;
        result = device->OpenPropertyStore(STGM_READ, properties.Put());
        if (FAILED(result)) {
            return result;
        }
        PROPVARIANT name;
        PropVariantInit(&name);
        result = properties->GetValue(PKEY_DSPMonitorFriendlyName, &name);
        if (SUCCEEDED(result) && name.vt == VT_LPWSTR && name.pwszVal != nullptr) {
            endpoint.name = name.pwszVal;
        } else if (result == HRESULT_FROM_WIN32(ERROR_NOT_FOUND) ||
                   (SUCCEEDED(result) && name.vt != VT_LPWSTR)) {
            endpoint.name = L"(unnamed render endpoint)";
        } else if (FAILED(result)) {
            PropVariantClear(&name);
            return result;
        } else {
            endpoint.name = L"(unnamed render endpoint)";
        }
        PropVariantClear(&name);
        endpoints.push_back(std::move(endpoint));
    }
    return S_OK;
}

HRESULT SelectEndpoint(const std::vector<Endpoint>& endpoints, Endpoint& selected) {
    if (endpoints.empty()) {
        return HRESULT_FROM_WIN32(ERROR_NOT_FOUND);
    }
    std::wcout << L"Active render endpoints:\n";
    for (size_t index = 0; index < endpoints.size(); ++index) {
        std::wcout << L"  " << index + 1 << L". " << endpoints[index].name
                   << L"\n     " << endpoints[index].id << L"\n";
    }
    std::wcout << L"Select an endpoint number: ";
    std::wstring input;
    if (!std::getline(std::wcin, input)) {
        return E_ABORT;
    }
    wchar_t* end = nullptr;
    errno = 0;
    const unsigned long choice = std::wcstoul(input.c_str(), &end, 10);
    if (errno != 0 || end == input.c_str() || *end != L'\0' ||
        choice == 0 || choice > endpoints.size()) {
        return E_INVALIDARG;
    }
    selected = endpoints[choice - 1];
    return S_OK;
}

HRESULT OpenEndpointStore(
    const std::wstring& id,
    ComPtr<IPropertyStore>& properties,
    DWORD mode = STGM_READWRITE) {
    ComPtr<IMMDeviceEnumerator> enumerator;
    HRESULT result = CoCreateInstance(
        __uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
        __uuidof(IMMDeviceEnumerator), reinterpret_cast<void**>(enumerator.Put()));
    if (FAILED(result)) {
        return result;
    }
    ComPtr<IMMDevice> device;
    result = enumerator->GetDevice(id.c_str(), device.Put());
    if (FAILED(result)) {
        return result;
    }
    return device->OpenPropertyStore(mode, properties.Put());
}

HRESULT ReadLegacyEffect(IPropertyStore* properties, std::wstring& effect, bool& hasEffect) {
    PROPVARIANT value;
    PropVariantInit(&value);
    const HRESULT result = properties->GetValue(PKEY_DSPMonitorEndpointEffect, &value);
    if (result == HRESULT_FROM_WIN32(ERROR_NOT_FOUND) ||
        (SUCCEEDED(result) && value.vt == VT_EMPTY)) {
        hasEffect = false;
        effect.clear();
        PropVariantClear(&value);
        return S_OK;
    }
    if (FAILED(result)) {
        PropVariantClear(&value);
        return result;
    }
    if (value.vt != VT_LPWSTR || value.pwszVal == nullptr) {
        PropVariantClear(&value);
        return HRESULT_FROM_WIN32(ERROR_DATATYPE_MISMATCH);
    }
    effect = value.pwszVal;
    hasEffect = true;
    PropVariantClear(&value);
    return S_OK;
}

HRESULT WriteLegacyEffect(IPropertyStore* properties, const std::wstring* effect) {
    PROPVARIANT value;
    PropVariantInit(&value);
    HRESULT result = S_OK;
    if (effect == nullptr) {
        value.vt = VT_EMPTY;
    } else {
        result = InitPropVariantFromString(effect->c_str(), &value);
    }
    if (SUCCEEDED(result)) {
        result = properties->SetValue(PKEY_DSPMonitorEndpointEffect, value);
    }
    PropVariantClear(&value);
    if (SUCCEEDED(result)) {
        result = properties->Commit();
    }
    return result;
}

HRESULT OpenEndpointFxProperties(
    const std::wstring& endpointId,
    REGSAM access,
    bool create,
    HKEY* key) {
    if (key == nullptr) {
        return E_POINTER;
    }
    *key = nullptr;

    const size_t guidStart = endpointId.rfind(L".{");
    if (guidStart == std::wstring::npos) {
        return E_INVALIDARG;
    }
    const std::wstring endpointGuid = endpointId.substr(guidStart + 1);
    if (endpointGuid.size() != 38 || endpointGuid.front() != L'{' ||
        endpointGuid.back() != L'}') {
        return E_INVALIDARG;
    }

    const std::wstring path =
        L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\MMDevices\\Audio\\Render\\" +
        endpointGuid + L"\\FxProperties";
    if (!create) {
        return HRESULT_FROM_WIN32(RegOpenKeyExW(
            HKEY_LOCAL_MACHINE, path.c_str(), 0, access, key));
    }

    DWORD disposition = 0;
    return HRESULT_FROM_WIN32(RegCreateKeyExW(
        HKEY_LOCAL_MACHINE, path.c_str(), 0, nullptr, 0, access, nullptr, key, &disposition));
}

HRESULT ReadEndpointEffect(
    HKEY key,
    const wchar_t* valueName,
    std::wstring& effect,
    bool& hasEffect) {
    DWORD type = 0;
    DWORD bytes = 0;
    LONG status = RegQueryValueExW(
        key, valueName, nullptr, &type, nullptr, &bytes);
    if (status == ERROR_FILE_NOT_FOUND) {
        hasEffect = false;
        effect.clear();
        return S_OK;
    }
    if (status != ERROR_SUCCESS) {
        return HRESULT_FROM_WIN32(status);
    }
    if (type != REG_SZ || bytes < sizeof(wchar_t) || bytes % sizeof(wchar_t) != 0) {
        return HRESULT_FROM_WIN32(ERROR_INVALID_DATA);
    }

    std::vector<wchar_t> buffer(bytes / sizeof(wchar_t));
    status = RegQueryValueExW(
        key, valueName, nullptr, &type,
        reinterpret_cast<BYTE*>(buffer.data()), &bytes);
    if (status != ERROR_SUCCESS) {
        return HRESULT_FROM_WIN32(status);
    }
    if (buffer.back() != L'\0') {
        return HRESULT_FROM_WIN32(ERROR_INVALID_DATA);
    }
    effect.assign(buffer.data());
    hasEffect = true;
    return S_OK;
}

HRESULT ReadEndpointEffect(
    const std::wstring& endpointId,
    std::wstring& effect,
    bool& hasEffect) {
    HKEY key = nullptr;
    HRESULT result = OpenEndpointFxProperties(
        endpointId, KEY_QUERY_VALUE, false, &key);
    if (result == HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND)) {
        effect.clear();
        hasEffect = false;
        return S_OK;
    }
    if (FAILED(result)) {
        return result;
    }
    result = ReadEndpointEffect(key, kEndpointEffectValueName, effect, hasEffect);
    RegCloseKey(key);
    return result;
}

HRESULT ReadNamedEndpointEffect(
    const std::wstring& endpointId,
    const wchar_t* valueName,
    std::wstring& effect,
    bool& hasEffect) {
    HKEY key = nullptr;
    HRESULT result = OpenEndpointFxProperties(
        endpointId, KEY_QUERY_VALUE, false, &key);
    if (result == HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND)) {
        effect.clear();
        hasEffect = false;
        return S_OK;
    }
    if (FAILED(result)) {
        return result;
    }
    result = ReadEndpointEffect(key, valueName, effect, hasEffect);
    RegCloseKey(key);
    return result;
}

HRESULT WriteEndpointEffect(
    const std::wstring& endpointId,
    const std::wstring* effect,
    const wchar_t* valueName = kEndpointEffectValueName) {
    HKEY key = nullptr;
    HRESULT result = OpenEndpointFxProperties(
        endpointId, KEY_SET_VALUE, effect != nullptr, &key);
    if (result == HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND) && effect == nullptr) {
        return S_OK;
    }
    if (FAILED(result)) {
        return result;
    }

    LONG status = ERROR_SUCCESS;
    if (effect == nullptr) {
        status = RegDeleteValueW(key, valueName);
        if (status == ERROR_FILE_NOT_FOUND) {
            status = ERROR_SUCCESS;
        }
    } else {
        status = RegSetValueExW(
            key, valueName, 0, REG_SZ,
            reinterpret_cast<const BYTE*>(effect->c_str()),
            static_cast<DWORD>((effect->size() + 1) * sizeof(wchar_t)));
    }
    RegCloseKey(key);
    return HRESULT_FROM_WIN32(status);
}

HRESULT ReadEndpointMultiSz(
    HKEY key,
    const wchar_t* valueName,
    std::vector<wchar_t>& value,
    bool& exists) {
    DWORD type = 0;
    DWORD bytes = 0;
    LONG status = RegQueryValueExW(
        key, valueName, nullptr, &type, nullptr, &bytes);
    if (status == ERROR_FILE_NOT_FOUND) {
        value.clear();
        exists = false;
        return S_OK;
    }
    if (status != ERROR_SUCCESS) {
        return HRESULT_FROM_WIN32(status);
    }
    if (type != REG_MULTI_SZ || bytes < 2 * sizeof(wchar_t) ||
        bytes % sizeof(wchar_t) != 0) {
        return HRESULT_FROM_WIN32(ERROR_INVALID_DATA);
    }

    std::vector<wchar_t> buffer(bytes / sizeof(wchar_t));
    status = RegQueryValueExW(
        key, valueName, nullptr, &type,
        reinterpret_cast<BYTE*>(buffer.data()), &bytes);
    if (status != ERROR_SUCCESS) {
        return HRESULT_FROM_WIN32(status);
    }
    if (buffer[buffer.size() - 1] != L'\0' ||
        buffer[buffer.size() - 2] != L'\0') {
        return HRESULT_FROM_WIN32(ERROR_INVALID_DATA);
    }
    value = std::move(buffer);
    exists = true;
    return S_OK;
}

HRESULT ReadEndpointMultiSz(
    const std::wstring& endpointId,
    const wchar_t* valueName,
    std::vector<wchar_t>& value,
    bool& exists) {
    HKEY key = nullptr;
    HRESULT result = OpenEndpointFxProperties(
        endpointId, KEY_QUERY_VALUE, false, &key);
    if (result == HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND)) {
        value.clear();
        exists = false;
        return S_OK;
    }
    if (FAILED(result)) {
        return result;
    }
    result = ReadEndpointMultiSz(key, valueName, value, exists);
    RegCloseKey(key);
    return result;
}

HRESULT WriteEndpointMultiSz(
    const std::wstring& endpointId,
    const wchar_t* valueName,
    const std::vector<wchar_t>* value) {
    HKEY key = nullptr;
    HRESULT result = OpenEndpointFxProperties(
        endpointId, KEY_SET_VALUE, value != nullptr, &key);
    if (result == HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND) && value == nullptr) {
        return S_OK;
    }
    if (FAILED(result)) {
        return result;
    }

    LONG status = ERROR_SUCCESS;
    if (value == nullptr) {
        status = RegDeleteValueW(key, valueName);
        if (status == ERROR_FILE_NOT_FOUND) {
            status = ERROR_SUCCESS;
        }
    } else if (value->size() < 2 ||
               value->back() != L'\0' || (*value)[value->size() - 2] != L'\0') {
        RegCloseKey(key);
        return E_INVALIDARG;
    } else {
        status = RegSetValueExW(
            key, valueName, 0, REG_MULTI_SZ,
            reinterpret_cast<const BYTE*>(value->data()),
            static_cast<DWORD>(value->size() * sizeof(wchar_t)));
    }
    RegCloseKey(key);
    return HRESULT_FROM_WIN32(status);
}

HRESULT ReadEndpointModes(
    const std::wstring& endpointId,
    std::vector<wchar_t>& modes,
    bool& hasModes) {
    return ReadEndpointMultiSz(
        endpointId, kEfxProcessingModesValueName, modes, hasModes);
}

HRESULT WriteEndpointModes(
    const std::wstring& endpointId,
    const std::vector<wchar_t>* modes) {
    return WriteEndpointMultiSz(
        endpointId, kEfxProcessingModesValueName, modes);
}

HRESULT ClearLegacyEffectMarker(const std::wstring& endpointId) {
    ComPtr<IPropertyStore> properties;
    HRESULT result = OpenEndpointStore(endpointId, properties);
    if (FAILED(result)) {
        return result;
    }
    std::wstring current;
    bool hasCurrent = false;
    result = ReadLegacyEffect(properties.Get(), current, hasCurrent);
    if (FAILED(result) || !hasCurrent) {
        return result;
    }
    wchar_t clsidText[40]{};
    if (StringFromGUID2(
            CLSID_DSPMonitorAPO, clsidText, static_cast<int>(std::size(clsidText))) == 0) {
        return E_FAIL;
    }
    if (CompareStringOrdinal(current.c_str(), -1, clsidText, -1, TRUE) != CSTR_EQUAL) {
        return S_OK;
    }
    return WriteLegacyEffect(properties.Get(), nullptr);
}

HRESULT RemoveLegacyEndpointEffectIfOwned(const std::wstring& endpointId) {
    std::wstring effect;
    bool hasEffect = false;
    HRESULT result = ReadNamedEndpointEffect(
        endpointId, kLegacyEndpointEffectValueName, effect, hasEffect);
    if (FAILED(result) || !hasEffect) {
        return result;
    }
    wchar_t clsidText[40]{};
    if (StringFromGUID2(
            CLSID_DSPMonitorAPO, clsidText, static_cast<int>(std::size(clsidText))) == 0) {
        return E_FAIL;
    }
    if (CompareStringOrdinal(effect.c_str(), -1, clsidText, -1, TRUE) != CSTR_EQUAL) {
        return S_OK;
    }
    return WriteEndpointEffect(endpointId, nullptr, kLegacyEndpointEffectValueName);
}

HRESULT OpenBackupKey(HKEY* key) {
    DWORD disposition = 0;
    return HRESULT_FROM_WIN32(RegCreateKeyExW(
        HKEY_LOCAL_MACHINE, kBackupKey, 0, nullptr, 0, KEY_QUERY_VALUE | KEY_SET_VALUE,
        nullptr, key, &disposition));
}

HRESULT ReadBackup(HKEY key, const std::wstring& id, std::wstring& previous, bool& exists) {
    DWORD type = 0;
    DWORD bytes = 0;
    LONG status = RegQueryValueExW(key, id.c_str(), nullptr, &type, nullptr, &bytes);
    if (status == ERROR_FILE_NOT_FOUND) {
        exists = false;
        return S_OK;
    }
    if (status != ERROR_SUCCESS) {
        return HRESULT_FROM_WIN32(status);
    }
    if (type != REG_SZ || bytes < sizeof(wchar_t) || bytes % sizeof(wchar_t) != 0) {
        return HRESULT_FROM_WIN32(ERROR_INVALID_DATA);
    }
    std::vector<wchar_t> value(bytes / sizeof(wchar_t));
    status = RegQueryValueExW(
        key, id.c_str(), nullptr, &type, reinterpret_cast<BYTE*>(value.data()), &bytes);
    if (status != ERROR_SUCCESS) {
        return HRESULT_FROM_WIN32(status);
    }
    if (value.back() != L'\0') {
        return HRESULT_FROM_WIN32(ERROR_INVALID_DATA);
    }
    previous.assign(value.data());
    exists = true;
    return S_OK;
}

HRESULT WriteBackup(HKEY key, const std::wstring& id, const std::wstring& previous) {
    const DWORD bytes = static_cast<DWORD>((previous.size() + 1) * sizeof(wchar_t));
    return HRESULT_FROM_WIN32(RegSetValueExW(
        key, id.c_str(), 0, REG_SZ,
        reinterpret_cast<const BYTE*>(previous.c_str()), bytes));
}

HRESULT DeleteBackup(HKEY key, const std::wstring& id) {
    const LONG status = RegDeleteValueW(key, id.c_str());
    return status == ERROR_FILE_NOT_FOUND ? S_OK : HRESULT_FROM_WIN32(status);
}

std::wstring ModesBackupId(const std::wstring& endpointId) {
    return endpointId + L"|DSPMonitor.EFXModes";
}

std::wstring CompositeEffectsBackupId(const std::wstring& endpointId) {
    return endpointId + L"|DSPMonitor.CompositeEFX";
}

HRESULT ReadMultiSzBackup(
    HKEY key,
    const std::wstring& id,
    std::vector<wchar_t>& previous,
    bool& hadModes,
    bool& exists) {
    DWORD type = 0;
    DWORD bytes = 0;
    LONG status = RegQueryValueExW(key, id.c_str(), nullptr, &type, nullptr, &bytes);
    if (status == ERROR_FILE_NOT_FOUND) {
        previous.clear();
        hadModes = false;
        exists = false;
        return S_OK;
    }
    if (status != ERROR_SUCCESS) {
        return HRESULT_FROM_WIN32(status);
    }
    if (type == REG_SZ) {
        if (bytes < sizeof(wchar_t) || bytes % sizeof(wchar_t) != 0) {
            return HRESULT_FROM_WIN32(ERROR_INVALID_DATA);
        }
        std::vector<wchar_t> value(bytes / sizeof(wchar_t));
        status = RegQueryValueExW(
            key, id.c_str(), nullptr, &type,
            reinterpret_cast<BYTE*>(value.data()), &bytes);
        if (status != ERROR_SUCCESS) {
            return HRESULT_FROM_WIN32(status);
        }
        if (value.back() != L'\0') {
            return HRESULT_FROM_WIN32(ERROR_INVALID_DATA);
        }
        const std::wstring marker(value.data());
        if (marker != kAbsentMultiSzValue && marker != kAbsentModesValue) {
            return HRESULT_FROM_WIN32(ERROR_INVALID_DATA);
        }
        previous.clear();
        hadModes = false;
        exists = true;
        return S_OK;
    }
    if (type != REG_MULTI_SZ || bytes < 2 * sizeof(wchar_t) ||
        bytes % sizeof(wchar_t) != 0) {
        return HRESULT_FROM_WIN32(ERROR_INVALID_DATA);
    }

    std::vector<wchar_t> value(bytes / sizeof(wchar_t));
    status = RegQueryValueExW(
        key, id.c_str(), nullptr, &type,
        reinterpret_cast<BYTE*>(value.data()), &bytes);
    if (status != ERROR_SUCCESS) {
        return HRESULT_FROM_WIN32(status);
    }
    if (value[value.size() - 1] != L'\0' || value[value.size() - 2] != L'\0') {
        return HRESULT_FROM_WIN32(ERROR_INVALID_DATA);
    }
    previous = std::move(value);
    hadModes = true;
    exists = true;
    return S_OK;
}

HRESULT WriteMultiSzBackup(
    HKEY key,
    const std::wstring& id,
    const std::vector<wchar_t>* previous) {
    if (previous == nullptr) {
        return HRESULT_FROM_WIN32(RegSetValueExW(
            key, id.c_str(), 0, REG_SZ,
            reinterpret_cast<const BYTE*>(kAbsentMultiSzValue),
            static_cast<DWORD>(sizeof(kAbsentMultiSzValue))));
    }
    if (previous->size() < 2 || previous->back() != L'\0' ||
        (*previous)[previous->size() - 2] != L'\0') {
        return E_INVALIDARG;
    }
    return HRESULT_FROM_WIN32(RegSetValueExW(
        key, id.c_str(), 0, REG_MULTI_SZ,
        reinterpret_cast<const BYTE*>(previous->data()),
        static_cast<DWORD>(previous->size() * sizeof(wchar_t))));
}

std::vector<wchar_t> DefaultProcessingModes() {
    const size_t modeLength = std::wcslen(kDefaultProcessingMode);
    std::vector<wchar_t> modes(modeLength + 2, L'\0');
    std::copy_n(kDefaultProcessingMode, modeLength, modes.begin());
    return modes;
}

bool IsDefaultProcessingModes(const std::vector<wchar_t>& modes) {
    return modes == DefaultProcessingModes();
}

HRESULT SupportsCompositeFX(bool& supported) {
    wchar_t buildText[32]{};
    DWORD size = sizeof(buildText);
    const LONG status = RegGetValueW(
        HKEY_LOCAL_MACHINE,
        L"SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion",
        L"CurrentBuildNumber",
        RRF_RT_REG_SZ,
        nullptr,
        buildText,
        &size);
    if (status != ERROR_SUCCESS) {
        return HRESULT_FROM_WIN32(status);
    }
    wchar_t* end = nullptr;
    const unsigned long build = std::wcstoul(buildText, &end, 10);
    if (end == buildText || *end != L'\0') {
        return HRESULT_FROM_WIN32(ERROR_INVALID_DATA);
    }
    supported = build >= 17134;
    return S_OK;
}

HRESULT AddCompositeEndpointEffect(
    const std::vector<wchar_t>& current,
    bool hasCurrent,
    const wchar_t* clsid,
    std::vector<wchar_t>& updated) {
    std::vector<std::wstring> effects;
    if (hasCurrent) {
        if (current.size() < 2) {
            return HRESULT_FROM_WIN32(ERROR_INVALID_DATA);
        }
        if (current[0] != L'\0') {
            size_t offset = 0;
            while (offset + 1 < current.size() && current[offset] != L'\0') {
                const auto terminator = std::find(
                    current.begin() + offset, current.end(), L'\0');
                if (terminator == current.end()) {
                    return HRESULT_FROM_WIN32(ERROR_INVALID_DATA);
                }
                effects.emplace_back(
                    current.data() + offset,
                    static_cast<size_t>(terminator - (current.begin() + offset)));
                offset = static_cast<size_t>(terminator - current.begin()) + 1;
            }
            if (offset != current.size() - 1) {
                return HRESULT_FROM_WIN32(ERROR_INVALID_DATA);
            }
        } else if (current.size() != 2 || current[1] != L'\0') {
            return HRESULT_FROM_WIN32(ERROR_INVALID_DATA);
        }
    }

    const bool alreadyPresent = std::any_of(
        effects.begin(), effects.end(), [clsid](const std::wstring& effect) {
            return CompareStringOrdinal(
                effect.c_str(), -1, clsid, -1, TRUE) == CSTR_EQUAL;
        });
    if (!alreadyPresent) {
        effects.emplace_back(clsid);
    }

    updated.clear();
    for (const auto& effect : effects) {
        updated.insert(updated.end(), effect.begin(), effect.end());
        updated.push_back(L'\0');
    }
    updated.push_back(L'\0');
    if (effects.empty()) {
        updated.push_back(L'\0');
    }
    return S_OK;
}

HRESULT EnsureCompositeEndpointEffect(
    const std::wstring& endpointId,
    HKEY backupKey,
    const std::wstring& backupId,
    const wchar_t* clsid) {
    std::vector<wchar_t> previous;
    bool hadPrevious = false;
    bool backupExists = false;
    HRESULT result = ReadMultiSzBackup(
        backupKey, backupId, previous, hadPrevious, backupExists);
    if (FAILED(result)) {
        return result;
    }

    if (!backupExists) {
        std::vector<wchar_t> current;
        bool hasCurrent = false;
        result = ReadEndpointMultiSz(
            endpointId, kCompositeEndpointEffectValueName, current, hasCurrent);
        if (FAILED(result)) {
            return result;
        }
        std::vector<wchar_t> withAPO;
        result = AddCompositeEndpointEffect(current, hasCurrent, clsid, withAPO);
        if (FAILED(result)) {
            return result;
        }
        if (hasCurrent && withAPO == current) {
            return HRESULT_FROM_WIN32(ERROR_INVALID_STATE);
        }
        result = WriteMultiSzBackup(
            backupKey, backupId, hasCurrent ? &current : nullptr);
        if (FAILED(result)) {
            return result;
        }
    }

    std::vector<wchar_t> current;
    bool hasCurrent = false;
    result = ReadEndpointMultiSz(
        endpointId, kCompositeEndpointEffectValueName, current, hasCurrent);
    if (FAILED(result)) {
        return result;
    }
    std::vector<wchar_t> updated;
    result = AddCompositeEndpointEffect(current, hasCurrent, clsid, updated);
    if (FAILED(result)) {
        return result;
    }
    if (!hasCurrent || updated != current) {
        result = WriteEndpointMultiSz(
            endpointId, kCompositeEndpointEffectValueName, &updated);
    }
    return result;
}

HRESULT RegisterAPOFromThisDirectory() {
    wchar_t executable[MAX_PATH]{};
    const DWORD length = GetModuleFileNameW(nullptr, executable, static_cast<DWORD>(std::size(executable)));
    if (length == 0 || length >= std::size(executable)) {
        return HRESULT_FROM_WIN32(ERROR_INSUFFICIENT_BUFFER);
    }
    const auto dllPath =
        (std::filesystem::path(executable).parent_path() / L"DSPMonitorAPO.dll").wstring();
    HMODULE module = LoadLibraryW(dllPath.c_str());
    if (module == nullptr) {
        return HRESULT_FROM_WIN32(GetLastError());
    }
    using RegisterFunction = HRESULT(STDAPICALLTYPE*)();
    auto registerServer = reinterpret_cast<RegisterFunction>(
        GetProcAddress(module, "DllRegisterServer"));
    const HRESULT result = registerServer == nullptr
        ? HRESULT_FROM_WIN32(ERROR_PROC_NOT_FOUND)
        : registerServer();
    FreeLibrary(module);
    return result;
}

HRESULT ValidateInstallLocation() {
    wchar_t userProfile[MAX_PATH]{};
    const DWORD profileLength = GetEnvironmentVariableW(
        L"USERPROFILE", userProfile, static_cast<DWORD>(std::size(userProfile)));
    if (profileLength == 0) {
        return HRESULT_FROM_WIN32(GetLastError());
    }
    if (profileLength >= std::size(userProfile)) {
        return HRESULT_FROM_WIN32(ERROR_INSUFFICIENT_BUFFER);
    }

    wchar_t executable[MAX_PATH]{};
    const DWORD executableLength =
        GetModuleFileNameW(nullptr, executable, static_cast<DWORD>(std::size(executable)));
    if (executableLength == 0 || executableLength >= std::size(executable)) {
        return HRESULT_FROM_WIN32(ERROR_INSUFFICIENT_BUFFER);
    }

    const std::wstring profilePath =
        std::filesystem::path(userProfile).lexically_normal().wstring();
    const std::wstring installPath =
        std::filesystem::path(executable).parent_path().lexically_normal().wstring();
    if (installPath.size() >= profilePath.size() &&
        CompareStringOrdinal(
            installPath.c_str(), static_cast<int>(profilePath.size()),
            profilePath.c_str(), static_cast<int>(profilePath.size()), TRUE) == CSTR_EQUAL &&
        (installPath.size() == profilePath.size() ||
         installPath[profilePath.size()] == L'\\')) {
        std::wcerr
            << L"Do not install from a user profile. AudioDG runs as LOCAL SERVICE and "
            << L"must be able to read the APO and all adjacent DLLs. Copy this release "
            << L"directory to C:\\Program Files\\DSPMonitor and run the installer there.\n";
        return HRESULT_FROM_WIN32(ERROR_ACCESS_DENIED);
    }
    return S_OK;
}

HRESULT UnregisterAPOFromThisDirectory() {
    HKEY backupKey = nullptr;
    LONG status = RegOpenKeyExW(
        HKEY_LOCAL_MACHINE, kBackupKey, 0, KEY_QUERY_VALUE, &backupKey);
    if (status == ERROR_SUCCESS) {
        DWORD valueCount = 0;
        status = RegQueryInfoKeyW(
            backupKey, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr,
            &valueCount, nullptr, nullptr, nullptr, nullptr);
        RegCloseKey(backupKey);
        if (status != ERROR_SUCCESS) {
            return HRESULT_FROM_WIN32(status);
        }
        if (valueCount != 0) {
            return HRESULT_FROM_WIN32(ERROR_BUSY);
        }
    } else if (status != ERROR_FILE_NOT_FOUND) {
        return HRESULT_FROM_WIN32(status);
    }

    wchar_t clsidText[40]{};
    if (StringFromGUID2(
            CLSID_DSPMonitorAPO, clsidText, static_cast<int>(std::size(clsidText))) == 0) {
        return E_FAIL;
    }
    std::vector<Endpoint> endpoints;
    HRESULT result = EnumerateEndpoints(endpoints);
    if (FAILED(result)) {
        return result;
    }
    for (const auto& endpoint : endpoints) {
        std::wstring current;
        bool hasCurrent = false;
        result = ReadEndpointEffect(endpoint.id, current, hasCurrent);
        if (FAILED(result)) {
            return result;
        }
        if (hasCurrent && CompareStringOrdinal(
                current.c_str(), -1, clsidText, -1, TRUE) == CSTR_EQUAL) {
            std::wcerr << L"Restore DSPMonitor from every active endpoint before unregistering.\n";
            return HRESULT_FROM_WIN32(ERROR_BUSY);
        }
        std::wstring legacyEffect;
        bool hasLegacyEffect = false;
        result = ReadNamedEndpointEffect(
            endpoint.id, kLegacyEndpointEffectValueName, legacyEffect, hasLegacyEffect);
        if (FAILED(result)) {
            return result;
        }
        if (hasLegacyEffect && CompareStringOrdinal(
                legacyEffect.c_str(), -1, clsidText, -1, TRUE) == CSTR_EQUAL) {
            std::wcerr << L"Restore DSPMonitor from every active endpoint before unregistering.\n";
            return HRESULT_FROM_WIN32(ERROR_BUSY);
        }
        std::vector<wchar_t> compositeEffects;
        bool hasCompositeEffects = false;
        result = ReadEndpointMultiSz(
            endpoint.id, kCompositeEndpointEffectValueName,
            compositeEffects, hasCompositeEffects);
        if (FAILED(result)) {
            return result;
        }
        if (hasCompositeEffects) {
            std::vector<wchar_t> withAPO;
            result = AddCompositeEndpointEffect(
                compositeEffects, true, clsidText, withAPO);
            if (FAILED(result)) {
                return result;
            }
            if (withAPO == compositeEffects) {
                std::wcerr << L"Restore DSPMonitor from every active endpoint before unregistering.\n";
                return HRESULT_FROM_WIN32(ERROR_BUSY);
            }
        }
    }

    wchar_t executable[MAX_PATH]{};
    const DWORD length = GetModuleFileNameW(
        nullptr, executable, static_cast<DWORD>(std::size(executable)));
    if (length == 0 || length >= std::size(executable)) {
        return HRESULT_FROM_WIN32(ERROR_INSUFFICIENT_BUFFER);
    }
    const auto dllPath =
        (std::filesystem::path(executable).parent_path() / L"DSPMonitorAPO.dll").wstring();
    HMODULE module = LoadLibraryW(dllPath.c_str());
    if (module == nullptr) {
        return HRESULT_FROM_WIN32(GetLastError());
    }
    using UnregisterFunction = HRESULT(STDAPICALLTYPE*)();
    auto unregisterServer = reinterpret_cast<UnregisterFunction>(
        GetProcAddress(module, "DllUnregisterServer"));
    const HRESULT unregisterResult = unregisterServer == nullptr
        ? HRESULT_FROM_WIN32(ERROR_PROC_NOT_FOUND)
        : unregisterServer();
    FreeLibrary(module);
    if (SUCCEEDED(unregisterResult)) {
        std::wcout << L"DSPMonitor APO COM registration removed.\n";
    }
    return unregisterResult;
}

HRESULT Install(const Endpoint& endpoint) {
    HRESULT result = ValidateInstallLocation();
    if (FAILED(result)) {
        return result;
    }
    result = EnsureDefaultConfig();
    if (FAILED(result)) {
        return result;
    }
    result = RegisterAPOFromThisDirectory();
    if (FAILED(result)) {
        return result;
    }

    std::wstring current;
    bool hasCurrent = false;
    result = ReadEndpointEffect(endpoint.id, current, hasCurrent);
    if (FAILED(result)) {
        return result;
    }
    wchar_t clsidText[40]{};
    if (StringFromGUID2(CLSID_DSPMonitorAPO, clsidText, static_cast<int>(std::size(clsidText))) == 0) {
        return E_FAIL;
    }
    bool compositeFxSupported = false;
    result = SupportsCompositeFX(compositeFxSupported);
    if (FAILED(result)) {
        return result;
    }
    HKEY rawKey = nullptr;
    result = OpenBackupKey(&rawKey);
    if (FAILED(result)) {
        return result;
    }
    const auto closeKey = [&rawKey]() { RegCloseKey(rawKey); };
    std::wstring previous;
    bool backupExists = false;
    result = ReadBackup(rawKey, endpoint.id, previous, backupExists);
    if (FAILED(result)) {
        closeKey();
        return result;
    }
    std::wstring legacyEffect;
    bool hasLegacyEffect = false;
    result = ReadNamedEndpointEffect(
        endpoint.id, kLegacyEndpointEffectValueName, legacyEffect, hasLegacyEffect);
    if (FAILED(result)) {
        closeKey();
        return result;
    }
    const bool legacyEffectIsOurs = hasLegacyEffect &&
        CompareStringOrdinal(legacyEffect.c_str(), -1, clsidText, -1, TRUE) == CSTR_EQUAL;
    const std::wstring modesBackupId = ModesBackupId(endpoint.id);
    const std::wstring compositeBackupId = CompositeEffectsBackupId(endpoint.id);
    if (hasCurrent && CompareStringOrdinal(
            current.c_str(), -1, clsidText, -1, TRUE) == CSTR_EQUAL) {
        if (backupExists) {
            std::vector<wchar_t> previousModes;
            bool hadPreviousModes = false;
            bool modesBackupExists = false;
            result = ReadMultiSzBackup(
                rawKey, modesBackupId, previousModes, hadPreviousModes, modesBackupExists);
            if (FAILED(result)) {
                closeKey();
                return result;
            }

            bool createdModesBackup = false;
            if (!modesBackupExists) {
                std::vector<wchar_t> currentModes;
                bool hasCurrentModes = false;
                result = ReadEndpointModes(endpoint.id, currentModes, hasCurrentModes);
                if (FAILED(result)) {
                    closeKey();
                    return result;
                }
                result = WriteMultiSzBackup(
                    rawKey, modesBackupId, hasCurrentModes ? &currentModes : nullptr);
                if (FAILED(result)) {
                    closeKey();
                    return result;
                }
                createdModesBackup = true;
            }

            std::vector<wchar_t> currentModes;
            bool hasCurrentModes = false;
            result = ReadEndpointModes(endpoint.id, currentModes, hasCurrentModes);
            if (FAILED(result)) {
                if (createdModesBackup) {
                    DeleteBackup(rawKey, modesBackupId);
                }
                closeKey();
                return result;
            }
            std::vector<wchar_t> currentComposite;
            bool hasCurrentComposite = false;
            result = ReadEndpointMultiSz(
                endpoint.id, kCompositeEndpointEffectValueName,
                currentComposite, hasCurrentComposite);
            if (FAILED(result)) {
                if (createdModesBackup) {
                    DeleteBackup(rawKey, modesBackupId);
                }
                closeKey();
                return result;
            }
            std::vector<wchar_t> previousComposite;
            bool hadPreviousComposite = false;
            bool compositeBackupExists = false;
            result = ReadMultiSzBackup(
                rawKey, compositeBackupId, previousComposite,
                hadPreviousComposite, compositeBackupExists);
            if (FAILED(result)) {
                if (createdModesBackup) {
                    DeleteBackup(rawKey, modesBackupId);
                }
                closeKey();
                return result;
            }

            const auto rollbackExisting = [&]() {
                HRESULT rollback = WriteEndpointModes(
                    endpoint.id, hasCurrentModes ? &currentModes : nullptr);
                if (SUCCEEDED(rollback) && compositeFxSupported) {
                    rollback = WriteEndpointMultiSz(
                        endpoint.id, kCompositeEndpointEffectValueName,
                        hasCurrentComposite ? &currentComposite : nullptr);
                }
                if (SUCCEEDED(rollback)) {
                    rollback = WriteEndpointEffect(endpoint.id, &current);
                }
                if (SUCCEEDED(rollback) && createdModesBackup) {
                    rollback = DeleteBackup(rawKey, modesBackupId);
                }
                if (SUCCEEDED(rollback) && compositeFxSupported &&
                    !compositeBackupExists) {
                    rollback = DeleteBackup(rawKey, compositeBackupId);
                }
                return rollback;
            };
            const auto defaultModes = DefaultProcessingModes();
            if (!hasCurrentModes || currentModes != defaultModes) {
                result = WriteEndpointModes(endpoint.id, &defaultModes);
                if (FAILED(result)) {
                    const HRESULT rollback = rollbackExisting();
                    closeKey();
                    return FAILED(rollback) ? rollback : result;
                }
            }

            if (compositeFxSupported) {
                result = EnsureCompositeEndpointEffect(
                    endpoint.id, rawKey, compositeBackupId, clsidText);
                if (SUCCEEDED(result)) {
                    result = WriteEndpointEffect(endpoint.id, nullptr);
                }
                if (FAILED(result)) {
                    const HRESULT rollback = rollbackExisting();
                    closeKey();
                    return FAILED(rollback) ? rollback : result;
                }
            }

            closeKey();
            result = RemoveLegacyEndpointEffectIfOwned(endpoint.id);
            if (SUCCEEDED(result)) {
                result = ClearLegacyEffectMarker(endpoint.id);
            }
            if (FAILED(result)) {
                return result;
            }
            std::wcout << L"DSPMonitor is attached to this endpoint with default-mode processing.\n";
            return S_OK;
        }
        closeKey();
        std::wcerr << L"DSPMonitor is present without an installer backup; refusing to claim it.\n";
        return HRESULT_FROM_WIN32(ERROR_INVALID_STATE);
    }
    if (backupExists && legacyEffectIsOurs) {
        if (hasCurrent) {
            std::wcout << L"This endpoint already has an endpoint effect (" << current
                       << L"). Replace it? A backup will be kept for restore. [y/N]: ";
            std::wstring answer;
            std::getline(std::wcin, answer);
            if (answer != L"y" && answer != L"Y") {
                closeKey();
                return E_ABORT;
            }
            previous = current;
        } else {
            previous = kAbsentValue;
        }
        result = WriteBackup(rawKey, endpoint.id, previous);
        if (FAILED(result)) {
            closeKey();
            return result;
        }

        std::vector<wchar_t> previousModes;
        bool hadPreviousModes = false;
        bool modesBackupExists = false;
        result = ReadMultiSzBackup(
            rawKey, modesBackupId, previousModes, hadPreviousModes, modesBackupExists);
        if (FAILED(result)) {
            closeKey();
            return result;
        }
        if (!modesBackupExists) {
            std::vector<wchar_t> currentModes;
            bool hasCurrentModes = false;
            result = ReadEndpointModes(endpoint.id, currentModes, hasCurrentModes);
            if (SUCCEEDED(result)) {
                result = WriteMultiSzBackup(
                    rawKey, modesBackupId, hasCurrentModes ? &currentModes : nullptr);
            }
            if (FAILED(result)) {
                closeKey();
                return result;
            }
        }

        const auto defaultModes = DefaultProcessingModes();
        result = WriteEndpointModes(endpoint.id, &defaultModes);
        if (SUCCEEDED(result) && compositeFxSupported) {
            result = EnsureCompositeEndpointEffect(
                endpoint.id, rawKey, compositeBackupId, clsidText);
            if (SUCCEEDED(result)) {
                result = WriteEndpointEffect(endpoint.id, nullptr);
            }
        } else if (SUCCEEDED(result)) {
            const std::wstring effect = clsidText;
            result = WriteEndpointEffect(endpoint.id, &effect);
        }
        if (SUCCEEDED(result)) {
            result = RemoveLegacyEndpointEffectIfOwned(endpoint.id);
        }
        if (SUCCEEDED(result)) {
            result = ClearLegacyEffectMarker(endpoint.id);
        }
        closeKey();
        if (FAILED(result)) {
            return result;
        }
        std::wcout << L"Migrated DSPMonitor to the correct endpoint effect property for \""
                   << endpoint.name << L"\".\n"
                   << L"Restart Windows Audio or reboot to reload endpoint effects.\n";
        return S_OK;
    }
    if (backupExists) {
        closeKey();
        std::wcerr << L"An installer backup exists for this endpoint. Run restore before reinstalling.\n";
        return HRESULT_FROM_WIN32(ERROR_ALREADY_EXISTS);
    }

    if (hasCurrent) {
        std::wcout << L"This endpoint already has an endpoint effect (" << current
                   << L"). Replace it? A backup will be kept for restore. [y/N]: ";
        std::wstring answer;
        std::getline(std::wcin, answer);
        if (answer != L"y" && answer != L"Y") {
            closeKey();
            return E_ABORT;
        }
        previous = current;
    } else {
        previous = kAbsentValue;
    }

    std::vector<wchar_t> previousModes;
    bool hadPreviousModes = false;
    result = ReadEndpointModes(endpoint.id, previousModes, hadPreviousModes);
    if (FAILED(result)) {
        closeKey();
        return result;
    }
    result = WriteMultiSzBackup(
        rawKey, modesBackupId, hadPreviousModes ? &previousModes : nullptr);
    if (FAILED(result)) {
        closeKey();
        return result;
    }
    result = WriteBackup(rawKey, endpoint.id, previous);
    if (FAILED(result)) {
        DeleteBackup(rawKey, modesBackupId);
        closeKey();
        return result;
    }
    const std::wstring effect = clsidText;
    const auto rollbackInstall = [&]() {
        HRESULT rollback = WriteEndpointModes(
            endpoint.id, hadPreviousModes ? &previousModes : nullptr);
        if (SUCCEEDED(rollback) && compositeFxSupported) {
            std::vector<wchar_t> previousComposite;
            bool hadPreviousComposite = false;
            bool compositeBackupExists = false;
            rollback = ReadMultiSzBackup(
                rawKey, compositeBackupId, previousComposite,
                hadPreviousComposite, compositeBackupExists);
            if (SUCCEEDED(rollback) && compositeBackupExists) {
                rollback = WriteEndpointMultiSz(
                    endpoint.id, kCompositeEndpointEffectValueName,
                    hadPreviousComposite ? &previousComposite : nullptr);
            }
        }
        if (SUCCEEDED(rollback)) {
            rollback = WriteEndpointEffect(
                endpoint.id, previous == kAbsentValue ? nullptr : &previous);
        }
        if (SUCCEEDED(rollback) && compositeFxSupported) {
            rollback = DeleteBackup(rawKey, compositeBackupId);
        }
        if (SUCCEEDED(rollback)) {
            rollback = DeleteBackup(rawKey, modesBackupId);
        }
        if (SUCCEEDED(rollback)) {
            rollback = DeleteBackup(rawKey, endpoint.id);
        }
        return rollback;
    };
    const auto defaultModes = DefaultProcessingModes();
    result = WriteEndpointModes(endpoint.id, &defaultModes);
    if (SUCCEEDED(result) && compositeFxSupported) {
        result = EnsureCompositeEndpointEffect(
            endpoint.id, rawKey, compositeBackupId, clsidText);
        if (SUCCEEDED(result)) {
            result = WriteEndpointEffect(endpoint.id, nullptr);
        }
    } else if (SUCCEEDED(result)) {
        result = WriteEndpointEffect(endpoint.id, &effect);
    }
    if (FAILED(result)) {
        const HRESULT rollback = rollbackInstall();
        closeKey();
        return FAILED(rollback) ? rollback : result;
    }
    result = RemoveLegacyEndpointEffectIfOwned(endpoint.id);
    if (SUCCEEDED(result)) {
        result = ClearLegacyEffectMarker(endpoint.id);
    }
    if (FAILED(result)) {
        const HRESULT rollback = rollbackInstall();
        closeKey();
        return FAILED(rollback) ? rollback : result;
    }
    closeKey();
    std::wcout << L"DSPMonitor is attached to \"" << endpoint.name << L"\".\n"
               << L"Edit %ProgramData%\\DSPMonitor\\config.json to configure processing.\n"
               << L"Restart Windows Audio or reboot to reload endpoint effects.\n";
    return S_OK;
}

HRESULT Restore(const Endpoint& endpoint) {
    HKEY rawKey = nullptr;
    HRESULT result = OpenBackupKey(&rawKey);
    if (FAILED(result)) {
        return result;
    }
    std::wstring previous;
    bool backupExists = false;
    result = ReadBackup(rawKey, endpoint.id, previous, backupExists);
    if (FAILED(result) || !backupExists) {
        RegCloseKey(rawKey);
        return FAILED(result) ? result : HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND);
    }
    const std::wstring modesBackupId = ModesBackupId(endpoint.id);
    const std::wstring compositeBackupId = CompositeEffectsBackupId(endpoint.id);
    std::vector<wchar_t> previousModes;
    bool hadPreviousModes = false;
    bool modesBackupExists = false;
    result = ReadMultiSzBackup(
        rawKey, modesBackupId, previousModes, hadPreviousModes, modesBackupExists);
    if (FAILED(result)) {
        RegCloseKey(rawKey);
        return result;
    }
    std::vector<wchar_t> previousComposite;
    bool hadPreviousComposite = false;
    bool compositeBackupExists = false;
    result = ReadMultiSzBackup(
        rawKey, compositeBackupId, previousComposite,
        hadPreviousComposite, compositeBackupExists);
    if (FAILED(result)) {
        RegCloseKey(rawKey);
        return result;
    }

    std::wstring current;
    bool hasCurrent = false;
    result = ReadEndpointEffect(endpoint.id, current, hasCurrent);
    std::vector<wchar_t> currentComposite;
    bool hasCurrentComposite = false;
    if (SUCCEEDED(result)) {
        result = ReadEndpointMultiSz(
            endpoint.id, kCompositeEndpointEffectValueName,
            currentComposite, hasCurrentComposite);
    }
    std::wstring legacyEffect;
    bool hasLegacyEffect = false;
    if (SUCCEEDED(result)) {
        result = ReadNamedEndpointEffect(
            endpoint.id, kLegacyEndpointEffectValueName, legacyEffect, hasLegacyEffect);
    }
    wchar_t clsidText[40]{};
    if (SUCCEEDED(result) &&
        StringFromGUID2(CLSID_DSPMonitorAPO, clsidText, static_cast<int>(std::size(clsidText))) == 0) {
        result = E_FAIL;
    }
    if (FAILED(result)) {
        RegCloseKey(rawKey);
        return result;
    }

    const bool effectAlreadyRestored = previous == kAbsentValue
        ? !hasCurrent
        : hasCurrent && CompareStringOrdinal(
              current.c_str(), -1, previous.c_str(), -1, TRUE) == CSTR_EQUAL;
    bool compositeAlreadyRestored = true;
    bool compositeInstalled = false;
    if (compositeBackupExists) {
        if (hadPreviousComposite) {
            compositeAlreadyRestored =
                hasCurrentComposite && currentComposite == previousComposite;
        } else {
            compositeAlreadyRestored = !hasCurrentComposite;
        }
        std::vector<wchar_t> expectedComposite;
        result = AddCompositeEndpointEffect(
            previousComposite, hadPreviousComposite, clsidText, expectedComposite);
        if (FAILED(result)) {
            RegCloseKey(rawKey);
            return result;
        }
        compositeInstalled =
            hasCurrentComposite && currentComposite == expectedComposite;
    }
    bool modesAlreadyRestored = true;
    if (modesBackupExists) {
        std::vector<wchar_t> currentModes;
        bool hasCurrentModes = false;
        result = ReadEndpointModes(endpoint.id, currentModes, hasCurrentModes);
        if (FAILED(result)) {
            RegCloseKey(rawKey);
            return result;
        }
        modesAlreadyRestored = hadPreviousModes
            ? hasCurrentModes && currentModes == previousModes
            : !hasCurrentModes;
    }
    const bool alreadyRestored =
        effectAlreadyRestored && compositeAlreadyRestored && modesAlreadyRestored;
    if (alreadyRestored) {
        if (modesBackupExists) {
            result = WriteEndpointModes(
                endpoint.id, hadPreviousModes ? &previousModes : nullptr);
        }
        if (SUCCEEDED(result)) {
            result = RemoveLegacyEndpointEffectIfOwned(endpoint.id);
        }
        if (SUCCEEDED(result)) {
            result = ClearLegacyEffectMarker(endpoint.id);
        }
        if (SUCCEEDED(result) && modesBackupExists) {
            result = DeleteBackup(rawKey, modesBackupId);
        }
        if (SUCCEEDED(result) && compositeBackupExists) {
            result = DeleteBackup(rawKey, compositeBackupId);
        }
        if (SUCCEEDED(result)) {
            result = DeleteBackup(rawKey, endpoint.id);
        }
        RegCloseKey(rawKey);
        return result;
    }
    const bool currentEffectIsOurs = hasCurrent &&
        CompareStringOrdinal(current.c_str(), -1, clsidText, -1, TRUE) == CSTR_EQUAL;
    const bool legacyEffectIsOurs = hasLegacyEffect &&
        CompareStringOrdinal(legacyEffect.c_str(), -1, clsidText, -1, TRUE) == CSTR_EQUAL;
    const bool endpointEffectInstalled = compositeBackupExists
        ? compositeInstalled && (!hasCurrent || currentEffectIsOurs)
        : currentEffectIsOurs || legacyEffectIsOurs;
    if (!endpointEffectInstalled) {
        RegCloseKey(rawKey);
        return HRESULT_FROM_WIN32(ERROR_REVISION_MISMATCH);
    }

    if (modesBackupExists) {
        result = WriteEndpointModes(
            endpoint.id, hadPreviousModes ? &previousModes : nullptr);
        if (FAILED(result)) {
            RegCloseKey(rawKey);
            return result;
        }
    }
    if (compositeBackupExists) {
        result = WriteEndpointMultiSz(
            endpoint.id, kCompositeEndpointEffectValueName,
            hadPreviousComposite ? &previousComposite : nullptr);
        if (FAILED(result)) {
            const HRESULT compositeRollback = WriteEndpointMultiSz(
                endpoint.id, kCompositeEndpointEffectValueName, &currentComposite);
            if (FAILED(compositeRollback)) {
                result = compositeRollback;
            }
            if (modesBackupExists) {
                const auto defaultModes = DefaultProcessingModes();
                const HRESULT rollback = WriteEndpointModes(endpoint.id, &defaultModes);
                if (FAILED(rollback)) {
                    result = rollback;
                }
            }
            RegCloseKey(rawKey);
            return result;
        }
    }
    result = WriteEndpointEffect(
        endpoint.id, previous == kAbsentValue ? nullptr : &previous);
    if (FAILED(result)) {
        if (compositeBackupExists) {
            const HRESULT rollback = WriteEndpointMultiSz(
                endpoint.id, kCompositeEndpointEffectValueName, &currentComposite);
            if (FAILED(rollback)) {
                result = rollback;
            }
        }
        if (FAILED(result) && modesBackupExists) {
            const auto defaultModes = DefaultProcessingModes();
            const HRESULT rollback = WriteEndpointModes(endpoint.id, &defaultModes);
            if (FAILED(rollback)) {
                result = rollback;
            }
        }
    }
    if (SUCCEEDED(result)) {
        result = RemoveLegacyEndpointEffectIfOwned(endpoint.id);
    }
    if (SUCCEEDED(result)) {
        result = ClearLegacyEffectMarker(endpoint.id);
    }
    if (SUCCEEDED(result) && modesBackupExists) {
        result = DeleteBackup(rawKey, modesBackupId);
    }
    if (SUCCEEDED(result) && compositeBackupExists) {
        result = DeleteBackup(rawKey, compositeBackupId);
    }
    if (SUCCEEDED(result)) {
        result = DeleteBackup(rawKey, endpoint.id);
    }
    RegCloseKey(rawKey);
    if (SUCCEEDED(result)) {
        std::wcout << L"Restored the previous endpoint effect for \"" << endpoint.name << L"\".\n";
    }
    return result;
}

void PrintHRESULT(const wchar_t* operation, HRESULT result) {
    std::wcerr << operation << L" failed (HRESULT 0x" << std::hex
               << static_cast<unsigned long>(result) << L").\n";
}

} // namespace

int wmain(int argc, wchar_t** argv) {
    if (argc != 2 || (std::wcscmp(argv[1], L"install") != 0 &&
                      std::wcscmp(argv[1], L"restore") != 0 &&
                      std::wcscmp(argv[1], L"unregister") != 0)) {
        std::wcerr << L"Usage: DSPMonitorAPOInstaller.exe install|restore|unregister\n";
        return 2;
    }
    if (!IsElevated()) {
        std::wcerr << L"Run this installer from an elevated terminal.\n";
        return 1;
    }

    const HRESULT comResult = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    if (FAILED(comResult)) {
        PrintHRESULT(L"COM initialization", comResult);
        return 1;
    }

    std::vector<Endpoint> endpoints;
    HRESULT result = E_FAIL;
    try {
        if (std::wcscmp(argv[1], L"unregister") == 0) {
            result = UnregisterAPOFromThisDirectory();
        } else {
            result = EnumerateEndpoints(endpoints);
            if (SUCCEEDED(result)) {
                Endpoint selected;
                result = SelectEndpoint(endpoints, selected);
                if (SUCCEEDED(result)) {
                    result = std::wcscmp(argv[1], L"install") == 0
                        ? Install(selected)
                        : Restore(selected);
                }
            }
        }
    } catch (const std::bad_alloc&) {
        result = E_OUTOFMEMORY;
    } catch (const std::filesystem::filesystem_error&) {
        result = HRESULT_FROM_WIN32(ERROR_PATH_NOT_FOUND);
    }
    CoUninitialize();
    if (FAILED(result)) {
        PrintHRESULT(L"DSPMonitor APO endpoint operation", result);
        return 1;
    }
    return 0;
}
