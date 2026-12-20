// The device the engine processes. The engine picks the format itself (the
// device's own sample rate and channel count); the app only chooses which
// device (on Linux) and follows what the engine reports. The audio system
// sets the chunk size.
//
// There is one engine per device (see EngineInstances): on Windows one per
// playback device DSPMonitor is installed on, on Linux the default daemon
// and any named instances. The app controls one at a time.

#ifndef AUDIO_DEVICE_MANAGER_H
#define AUDIO_DEVICE_MANAGER_H

#include "config/DSPConfigTypes.h" // for AudioDevice
#include "engine/EngineInstances.h" // for EngineInstance
#include "engine/EngineLink.h"      // for EngineLink
#include "models/AudioSettings.h"  // for AudioSettings

#include <QObject>    // for QObject, Q_OBJECT, signals
#include <QTimer>     // for QTimer
#include <functional> // for function
#include <memory>     // for shared_ptr
#include <string>     // for string
#include <vector>     // for vector

class AudioDeviceManager : public QObject {
    Q_OBJECT

public:
    static constexpr int fallbackSampleRate = 48000;
    static constexpr int fallbackChannels = 2;

    AudioDeviceManager(std::shared_ptr<EngineLink> engine, std::shared_ptr<AudioSettings> settings,
                       QObject* parent = nullptr);

    /// What the engine runs (the fallbacks while it reports nothing).
    int sampleRate() const { return m_sampleRate > 0 ? m_sampleRate : fallbackSampleRate; }
    int channels() const { return m_channels > 0 ? m_channels : fallbackChannels; }
    bool hasFormat() const { return m_sampleRate > 0 && m_channels > 0; }
    /// The device as the engine names it ("" while it is not connected).
    const std::string& deviceDescription() const { return m_deviceDescription; }
    /// The device name to show at the end of the signal chain.
    std::string outputLabel() const { return m_deviceDescription.empty() ? "Output" : m_deviceDescription; }

    /// The devices a configuration may name (Linux; empty on Windows, where
    /// the engine runs on every device it is installed on).
    const std::vector<AudioDevice>& devices() const { return m_devices; }
    static bool canChooseDevice();

    /// The chosen device's name; empty follows the default device.
    const std::string& deviceName() const;
    void setDeviceName(const std::string& name);
    /// The main fader follows the device's own volume (per device).
    bool followSystemVolume() const;
    void setFollowSystemVolume(bool follow);

    /// Frames per cycle the engine runs at, as the audio system sets it
    /// (0 while it reports nothing).
    int chunkSize() const;
    /// How long one cycle lasts, at the current rate.
    double latencyMs() const;

    /// The engines there are, and the one the app controls.
    const std::vector<EngineInstance>& instances() const { return m_instances; }
    const std::string& instance() const;
    /// Control another engine: its own pipeline, device and faders.
    void setInstance(const std::string& instance);

    /// Re-read what the engine reports (also runs on a timer).
    void refresh();

    std::shared_ptr<EngineLink> engine() const { return m_engine; }

    std::function<void()> onConfigChanged;

signals:
    /// The user changed the device: the configuration needs
    /// writing again.
    void configChanged();
    /// The engine's format or device changed.
    void formatChanged();
    void devicesRefreshed();
    /// The app now controls another engine instance.
    void instanceChanged();
    void instancesRefreshed();

private:
    std::shared_ptr<EngineLink> m_engine;
    std::shared_ptr<AudioSettings> m_settings;
    QTimer m_timer;

    int m_sampleRate = 0;
    int m_channels = 0;
    std::string m_deviceDescription;
    std::vector<AudioDevice> m_devices;
    std::vector<EngineInstance> m_instances;
    int m_ticks = 0;

    void adoptInstance(const std::string& instance);

    void notifyConfigChanged();
};

#endif // AUDIO_DEVICE_MANAGER_H
