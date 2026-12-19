#ifndef AUDIO_SETTINGS_H
#define AUDIO_SETTINGS_H

#include "config/DSPConfigTypes.h" // for Fader

#include <QObject>          // for QObject, Q_OBJECT, signals
#include <QtCore/qglobal.h> // for Q_DISABLE_COPY
#include <functional>       // for function
#include <string>           // for basic_string, string

class AudioSettings : public QObject {
    Q_OBJECT
    Q_DISABLE_COPY(AudioSettings)

public:
    explicit AudioSettings(QObject* parent = nullptr);

    /// The device the engine processes (Linux: a sink's node name); empty
    /// follows the default device.
    std::string deviceName;
    int chunkSize = DeviceSettings::defaultChunkSize;
    /// The main fader follows the device's own volume; per device (see
    /// loadFollowSystemVolume).
    bool followSystemVolume = false;
    /// The engine reports the main fader linked to the system volume: it
    /// is read only then. Not saved.
    bool mainFollowsSystem = false;

    float volume = 0.0f;
    bool isMuted = false;

    float fader1Volume = 0.0f;
    float fader2Volume = 0.0f;
    float fader3Volume = 0.0f;
    float fader4Volume = 0.0f;

    bool fader1Muted = false;
    bool fader2Muted = false;
    bool fader3Muted = false;
    bool fader4Muted = false;

    int silenceThreshold = -60;
    void setSilenceThreshold(int val);
    double silenceThresholdDouble() const { return static_cast<double>(silenceThreshold); }
    void setSilenceThresholdDouble(double val);

    int silenceTimeout = 0;
    void setSilenceTimeout(int val);
    double silenceTimeoutDouble() const { return static_cast<double>(silenceTimeout); }
    void setSilenceTimeoutDouble(double val);

    bool showLevelMetersInDashboard = true;
    bool showSpectrumInDashboard = true;
    bool showSpectrogramInDashboard = true;
    bool showVectorScopeInDashboard = true;
    bool showAnalogVUInDashboard = true;
    bool showSignalGraphInDashboard = true;
    int logLevel = 2; // Default to Info level

    float getVolume(Fader fader) const;
    void setVolume(float db, Fader fader);
    bool getMuted(Fader fader) const;
    void setMuted(bool muted, Fader fader);

    void loadPreferences();
    /// Re-read the device and chunk size, which each engine instance has
    /// its own of (see EngineInstances).
    void loadDevicePreferences();
    /// Re-read `followSystemVolume` for the current `deviceName`.
    void loadFollowSystemVolume();
    void savePreferences();
    void saveFaderPreferences();

    std::function<void()> onChanged;

signals:
    void changed();
    void settingsChanged();
    void fadersChanged();

private:
    void notifyChange();
};

#endif // AUDIO_SETTINGS_H
