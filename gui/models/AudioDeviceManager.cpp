#include "models/AudioDeviceManager.h"

#include <algorithm> // for clamp
#include <utility>   // for move

namespace {
constexpr int kRefreshIntervalMs = 500;
constexpr int kMinChunkSize = 64;
constexpr int kMaxChunkSize = 16384;
} // namespace

AudioDeviceManager::AudioDeviceManager(std::shared_ptr<EngineLink> engine, std::shared_ptr<AudioSettings> settings,
                                       QObject* parent)
    : QObject(parent), m_engine(std::move(engine)), m_settings(std::move(settings)) {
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

void AudioDeviceManager::refresh() {
    if (!m_engine)
        return;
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

double AudioDeviceManager::latencyMs() const {
    return 1000.0 * static_cast<double>(chunkSize()) / static_cast<double>(sampleRate());
}

void AudioDeviceManager::notifyConfigChanged() {
    emit configChanged();
    if (onConfigChanged)
        onConfigChanged();
}
