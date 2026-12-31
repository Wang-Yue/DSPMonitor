#include "engine/EngineInstances.h"

#include "DSPSharedMap.h"   // for dspm_block_name, dspm_map, dspm_unmap, dspm_valid_instance
#include "DSPSharedState.h" // for dspm_load32

#include <QDir>
#include <QSettings>
#include <QStandardPaths>
#include <QStringList>
#include <algorithm> // for sort, find_if
#include <set>       // for set

#if defined(_WIN32)
#include <windows.h>
#include <mmdeviceapi.h>
#else
#include <signal.h> // for kill
#include <unistd.h> // for getuid
#endif

namespace {

std::string g_current;

#if defined(_WIN32)

// Must match kClassID in Sources/CDSPMonitorAPO/APOObject.c.
const wchar_t* kClassId = L"{4E8D9F72-3985-4F5C-A811-5D2D4B937061}";
const wchar_t* kRenderKey = L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\MMDevices\\Audio\\Render";
// PKEY_CompositeFX_EndpointEffectClsid (a list) and PKEY_FX_EndpointEffectClsid.
const wchar_t* kCompositeEfx = L"{d04e05a6-594b-4fb6-a80d-01af5eed7d1d},15";
const wchar_t* kLegacyEfx = L"{d04e05a6-594b-4fb6-a80d-01af5eed7d1d},7";
// The device's name ("Speakers") and its interface ("USB DAC").
const wchar_t* kNameProperty = L"{a45c254e-df1c-4efd-8020-67d146a850e0},2";
const wchar_t* kInterfaceProperty = L"{b3f8fa53-0004-438e-9003-51a46e139bfc},6";

/// What the app shares with the engine; the installer lets both use it.
QString dataDirectory() {
    return qEnvironmentVariable("ProgramData", "C:/ProgramData") + "/DSPMonitor";
}

/// A string or multi-string value, as its strings ("" entries dropped).
std::vector<std::wstring> readStrings(const std::wstring& subkey, const wchar_t* value) {
    DWORD type = 0;
    DWORD bytes = 0;
    if (RegGetValueW(HKEY_LOCAL_MACHINE, subkey.c_str(), value, RRF_RT_REG_SZ | RRF_RT_REG_MULTI_SZ, &type,
                     nullptr, &bytes) != ERROR_SUCCESS)
        return {};
    std::vector<wchar_t> buffer(bytes / sizeof(wchar_t) + 2, L'\0');
    bytes = static_cast<DWORD>(buffer.size() * sizeof(wchar_t));
    if (RegGetValueW(HKEY_LOCAL_MACHINE, subkey.c_str(), value, RRF_RT_REG_SZ | RRF_RT_REG_MULTI_SZ, &type,
                     buffer.data(), &bytes) != ERROR_SUCCESS)
        return {};
    std::vector<std::wstring> strings;
    for (const wchar_t* p = buffer.data(); *p; p += wcslen(p) + 1) {
        strings.emplace_back(p);
        if (type != REG_MULTI_SZ)
            break;
    }
    return strings;
}

bool hasDSPMonitor(const std::wstring& endpointKey) {
    for (const wchar_t* value : {kCompositeEfx, kLegacyEfx}) {
        for (const auto& clsid : readStrings(endpointKey + L"\\FxProperties", value)) {
            if (_wcsicmp(clsid.c_str(), kClassId) == 0)
                return true;
        }
    }
    return false;
}

std::string lowerUtf8(const std::wstring& text) {
    return QString::fromStdWString(text).toLower().toStdString();
}

/// The default playback device's endpoint GUID, lowercase ("" if none).
std::string defaultEndpoint() {
    HRESULT init = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    std::string id;
    IMMDeviceEnumerator* enumerator = nullptr;
    if (SUCCEEDED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
                                   __uuidof(IMMDeviceEnumerator), reinterpret_cast<void**>(&enumerator)))) {
        IMMDevice* device = nullptr;
        if (SUCCEEDED(enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &device))) {
            LPWSTR full = nullptr;
            if (SUCCEEDED(device->GetId(&full))) {
                // "{0.0.0.00000000}.{guid}"
                std::wstring text(full);
                size_t brace = text.rfind(L'{');
                if (brace != std::wstring::npos)
                    id = lowerUtf8(text.substr(brace));
                CoTaskMemFree(full);
            }
            device->Release();
        }
        enumerator->Release();
    }
    if (SUCCEEDED(init))
        CoUninitialize();
    return id;
}

#else

QString configDirectory() {
    QString base = qEnvironmentVariable("XDG_CONFIG_HOME");
    if (base.isEmpty())
        base = QDir::homePath() + "/.config";
    return base + "/dspmonitor";
}

/// Whether a live process owns `instance`'s block.
bool isRunning(const std::string& instance) {
    std::string name = EngineInstances::blockName(instance);
    if (name.empty())
        return false;
    char error[256] = {0};
    dspm_shared* block = dspm_map(name.c_str(), 0, nullptr, error, sizeof(error));
    if (!block)
        return false;
    uint32_t pid = dspm_load32(&block->engine_pid);
    dspm_unmap(block);
    return pid != 0 && kill(static_cast<pid_t>(pid), 0) == 0;
}

#endif

} // namespace

namespace EngineInstances {

std::vector<EngineInstance> list() {
    std::vector<EngineInstance> instances;
#if defined(_WIN32)
    HKEY render = nullptr;
    if (RegOpenKeyExW(HKEY_LOCAL_MACHINE, kRenderKey, 0, KEY_READ, &render) != ERROR_SUCCESS)
        return instances;
    for (DWORD index = 0;; index++) {
        wchar_t child[128];
        DWORD length = 128;
        if (RegEnumKeyExW(render, index, child, &length, nullptr, nullptr, nullptr, nullptr) != ERROR_SUCCESS)
            break;
        std::wstring key = std::wstring(kRenderKey) + L"\\" + child;
        if (!hasDSPMonitor(key))
            continue;
        DWORD state = 0;
        DWORD bytes = sizeof(state);
        RegGetValueW(HKEY_LOCAL_MACHINE, key.c_str(), L"DeviceState", RRF_RT_REG_DWORD, nullptr, &state, &bytes);
        auto name = readStrings(key + L"\\Properties", kNameProperty);
        auto adapter = readStrings(key + L"\\Properties", kInterfaceProperty);
        QString display = name.empty() ? QStringLiteral("Unnamed output") : QString::fromStdWString(name.front());
        if (!adapter.empty())
            display += " (" + QString::fromStdWString(adapter.front()) + ")";
        instances.push_back({lowerUtf8(child), display.toStdString(), state == 1});
    }
    RegCloseKey(render);
    std::sort(instances.begin(), instances.end(),
              [](const EngineInstance& a, const EngineInstance& b) { return a.name < b.name; });
#else
    instances.push_back({"", "Default", isRunning("")});
    std::set<std::string> names;
    // Instances with a config of their own...
    QDir devices(configDirectory() + "/devices");
    for (const QString& file : devices.entryList({"*.json"}, QDir::Files)) {
        if (file.endsWith(".faders.json"))
            continue;
        names.insert(file.chopped(5).toStdString());
    }
    // ...and running ones whose config lives elsewhere.
    QString prefix = QString("dspmonitor-%1-").arg(getuid());
    for (const QString& file : QDir("/dev/shm").entryList({prefix + "*"}, QDir::Files | QDir::System))
        names.insert(file.mid(prefix.size()).toStdString());
    for (const auto& name : names) {
        if (dspm_valid_instance(name.c_str()))
            instances.push_back({name, name, isRunning(name)});
    }
#endif
    return instances;
}

std::string preferred(const std::vector<EngineInstance>& instances) {
#if defined(_WIN32)
    std::string fallback = defaultEndpoint();
    auto has = [&](const std::string& id) {
        return std::find_if(instances.begin(), instances.end(),
                            [&](const EngineInstance& i) { return i.id == id; }) != instances.end();
    };
    if (!fallback.empty() && has(fallback))
        return fallback;
    for (const auto& instance : instances) {
        if (instance.available)
            return instance.id;
    }
    return instances.empty() ? std::string() : instances.front().id;
#else
    (void)instances;
    return "";
#endif
}

std::string blockName(const std::string& instance) {
    char name[160] = {0};
    if (!dspm_block_name(instance.empty() ? nullptr : instance.c_str(), name, sizeof(name)))
        return "";
    return name;
}

std::string configPath(const std::string& instance) {
#if defined(_WIN32)
    QString base = dataDirectory();
#else
    QString base = configDirectory();
#endif
    QString path = instance.empty() ? base + "/config.json"
                                    : base + "/devices/" + QString::fromStdString(instance) + ".json";
    return QDir::toNativeSeparators(path).toStdString();
}

QString impulseResponseDirectory() {
#if defined(_WIN32)
    QString base = dataDirectory();
#else
    QString base = QStandardPaths::writableLocation(QStandardPaths::AppDataLocation);
#endif
    QDir directory(base + "/IRs");
    directory.mkpath(".");
    return directory.absolutePath();
}

QString key(const QString& name) {
    if (g_current.empty())
        return name;
    return "instances/" + QString::fromStdString(g_current) + "/" + name;
}

QVariant value(const QString& name, const QVariant& fallback) {
    QSettings settings;
    QString scoped = key(name);
    if (settings.contains(scoped))
        return settings.value(scoped);
    return settings.value(name, fallback);
}

QVariant ownValue(const QString& name, const QVariant& fallback) {
    return QSettings().value(key(name), fallback);
}

void setValue(const QString& name, const QVariant& value) {
    QSettings().setValue(key(name), value);
}

const std::string& current() {
    return g_current;
}

void setCurrent(const std::string& instance) {
    g_current = instance;
}

} // namespace EngineInstances
