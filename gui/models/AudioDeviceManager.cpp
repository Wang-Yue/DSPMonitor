#include "models/AudioDeviceManager.h"

#include <QFile>
#include <QJsonDocument>
#include <QJsonObject>
#include <QSettings>
#include <algorithm> // for clamp, find_if
#include <utility>   // for move

namespace {
constexpr int kRefreshIntervalMs = 500;
constexpr int kMinChunkSize = 64;
constexpr int kMaxChunkSize = 16384;
/// Ticks between rescans of the engine instances.
constexpr int kInstanceScanTicks = 4;
/// App-wide: which instance the app last controlled.
const char* kInstanceKey = "engine/instance";

bool contains(const std::vector<EngineInstance>& instances, const std::string& id) {
    return std::find_if(instances.begin(), instances.end(), [&](const EngineInstance& i) { return i.id == id; }) !=
           instances.end();
}

/// The "device" section of a configuration file (empty if unreadable).
QJsonObject configuredDevice(const std::string& path) {
    QFile file(QString::fromStdString(path));
    if (!file.open(QIODevice::ReadOnly))
        return {};
    return QJsonDocument::fromJson(file.readAll()).object().value("device").toObject();
}
} // namespace

AudioDeviceManager::AudioDeviceManager(std::shared_ptr<EngineLink> engine, std::shared_ptr<AudioSettings> settings,
                                       QObject* parent)
    : QObject(parent), m_engine(std::move(engine)), m_settings(std::move(settings)) {
    m_instances = EngineInstances::list();
    std::string saved = QSettings().value(kInstanceKey).toString().toStdString();
    adoptInstance(contains(m_instances, saved) ? saved : EngineInstances::preferred(m_instances));

    m_timer.setInterval(kRefreshIntervalMs);
    connect(&m_timer, &QTimer::timeout, this, &AudioDeviceManager::refresh);
    m_timer.start();
    refresh();
}

bool AudioDeviceManager::canChooseDevice() {
#if defined(_WIN32)
    return false;
#else
    return true;
#endif
}

const std::string& AudioDeviceManager::instance() const {
    static const std::string none;
    return m_engine ? m_engine->instance() : none;
}

void AudioDeviceManager::setInstance(const std::string& instance) {
    if (instance == this->instance())
        return;
    QSettings().setValue(kInstanceKey, QString::fromStdString(instance));
    adoptInstance(instance);
    // Nothing is known about the new engine until it reports.
    m_sampleRate = 0;
    m_channels = 0;
    m_deviceDescription.clear();
    emit formatChanged();
    emit instanceChanged();
}

void AudioDeviceManager::adoptInstance(const std::string& instance) {
    if (m_engine)
        m_engine->setInstance(instance);
    EngineInstances::setCurrent(instance);
    if (!m_settings)
        return;
    m_settings->loadDevicePreferences();
    // A Linux instance the app has not controlled yet: keep the sink and
    // chunk size its configuration names, which is what the daemon runs.
    if (canChooseDevice() && !instance.empty() && m_settings->deviceName.empty() && m_engine) {
        QJsonObject device = configuredDevice(m_engine->configPath());
        m_settings->deviceName = device.value("name").toString().toStdString();
        if (device.contains("chunksize") && !EngineInstances::ownValue("chunksize").isValid())
            m_settings->chunkSize = device.value("chunksize").toInt(m_settings->chunkSize);
    }
}

void AudioDeviceManager::refresh() {
    if (!m_engine)
        return;
    if (++m_ticks % kInstanceScanTicks == 0) {
        std::vector<EngineInstance> instances = EngineInstances::list();
        if (instances != m_instances) {
            m_instances = std::move(instances);
            emit instancesRefreshed();
        }
    }
    std::vector<AudioDevice> devices = m_engine->availableDevices();
    bool devicesChanged = devices != m_devices;
    if (devicesChanged)
        m_devices = std::move(devices);

    int rate = m_engine->sampleRate();
    int channels = m_engine->channels();
    // The engine reports the device as configured: a node name, which the
    // device list can turn into its description.
    std::string description = m_engine->deviceDescription();
    for (const auto& device : m_devices) {
        if (device.id == description) {
            description = device.name;
            break;
        }
    }
    if (rate != m_sampleRate || channels != m_channels || description != m_deviceDescription) {
        m_sampleRate = rate;
        m_channels = channels;
        m_deviceDescription = std::move(description);
        emit formatChanged();
    }
    if (devicesChanged)
        emit devicesRefreshed();
}

const std::string& AudioDeviceManager::deviceName() const {
    static const std::string none;
    return m_settings ? m_settings->deviceName : none;
}

void AudioDeviceManager::setDeviceName(const std::string& name) {
    if (!m_settings || m_settings->deviceName == name)
        return;
    m_settings->deviceName = name;
    m_settings->loadFollowSystemVolume();
    m_settings->savePreferences();
    notifyConfigChanged();
}

int AudioDeviceManager::chunkSize() const {
    return m_settings ? m_settings->chunkSize : DeviceSettings::defaultChunkSize;
}

void AudioDeviceManager::setChunkSize(int frames) {
    frames = std::clamp(frames, kMinChunkSize, kMaxChunkSize);
    if (!m_settings || m_settings->chunkSize == frames)
        return;
    m_settings->chunkSize = frames;
    m_settings->savePreferences();
    notifyConfigChanged();
}

bool AudioDeviceManager::followSystemVolume() const {
    return m_settings && m_settings->followSystemVolume;
}

void AudioDeviceManager::setFollowSystemVolume(bool follow) {
    if (!m_settings || m_settings->followSystemVolume == follow)
        return;
    m_settings->followSystemVolume = follow;
    m_settings->savePreferences();
    notifyConfigChanged();
}

double AudioDeviceManager::latencyMs() const {
    return 1000.0 * static_cast<double>(chunkSize()) / static_cast<double>(sampleRate());
}

void AudioDeviceManager::notifyConfigChanged() {
    emit configChanged();
    if (onConfigChanged)
        onConfigChanged();
}
