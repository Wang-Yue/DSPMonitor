#include "models/AudioSettings.h"

#include "engine/EngineInstances.h" // for value, ownValue, setValue

#include <QSettings> // for QSettings
#include <QString>   // for QString
#include <QVariant>  // for QVariant
#include <QVariantMap> // for QVariantMap

AudioSettings::AudioSettings(QObject* parent) : QObject(parent) {
    loadPreferences();
}

float AudioSettings::getVolume(Fader fader) const {
    switch (fader) {
    case Fader::Main:
        return volume;
    case Fader::Aux1:
        return fader1Volume;
    case Fader::Aux2:
        return fader2Volume;
    case Fader::Aux3:
        return fader3Volume;
    case Fader::Aux4:
        return fader4Volume;
    }
    return volume;
}

void AudioSettings::setVolume(float db, Fader fader) {
    switch (fader) {
    case Fader::Main:
        volume = db;
        break;
    case Fader::Aux1:
        fader1Volume = db;
        break;
    case Fader::Aux2:
        fader2Volume = db;
        break;
    case Fader::Aux3:
        fader3Volume = db;
        break;
    case Fader::Aux4:
        fader4Volume = db;
        break;
    }
    saveFaderPreferences();
    emit fadersChanged();
}

bool AudioSettings::getMuted(Fader fader) const {
    switch (fader) {
    case Fader::Main:
        return isMuted;
    case Fader::Aux1:
        return fader1Muted;
    case Fader::Aux2:
        return fader2Muted;
    case Fader::Aux3:
        return fader3Muted;
    case Fader::Aux4:
        return fader4Muted;
    }
    return isMuted;
}

void AudioSettings::setMuted(bool muted, Fader fader) {
    switch (fader) {
    case Fader::Main:
        isMuted = muted;
        break;
    case Fader::Aux1:
        fader1Muted = muted;
        break;
    case Fader::Aux2:
        fader2Muted = muted;
        break;
    case Fader::Aux3:
        fader3Muted = muted;
        break;
    case Fader::Aux4:
        fader4Muted = muted;
        break;
    }
    saveFaderPreferences();
    emit fadersChanged();
}

void AudioSettings::setSilenceThreshold(int val) {
    silenceThreshold = val;
    notifyChange();
}

void AudioSettings::setSilenceTimeout(int val) {
    if (val < 0)
        val = 0;
    silenceTimeout = val;
    notifyChange();
}

void AudioSettings::setSilenceThresholdDouble(double val) {
    setSilenceThreshold(static_cast<int>(val));
}

void AudioSettings::setSilenceTimeoutDouble(double val) {
    setSilenceTimeout(static_cast<int>(val));
}

void AudioSettings::notifyChange() {
    savePreferences();
    emit changed();
    if (onChanged)
        onChanged();
}

void AudioSettings::loadDevicePreferences() {
    // Per engine instance: each filters its own device. A new instance
    // takes the app-wide chunk size, but never another instance's device.
    chunkSize = EngineInstances::value("chunksize", 1024).toInt();
    if (chunkSize <= 0)
        chunkSize = 1024;
    deviceName = EngineInstances::ownValue("deviceName").toString().toStdString();
    loadFollowSystemVolume();
}

// Kept per device the instance has filtered, by device name ("" for the
// default device).
void AudioSettings::loadFollowSystemVolume() {
    QVariantMap follow = EngineInstances::ownValue("followSystemVolume").toMap();
    followSystemVolume = follow.value(QString::fromStdString(deviceName), false).toBool();
}

void AudioSettings::loadPreferences() {
    QSettings s;
    loadDevicePreferences();

    volume = s.value("volume", 0.0f).toFloat();
    isMuted = s.value("isMuted", false).toBool();

    fader1Volume = s.value("fader1Volume", 0.0f).toFloat();
    fader2Volume = s.value("fader2Volume", 0.0f).toFloat();
    fader3Volume = s.value("fader3Volume", 0.0f).toFloat();
    fader4Volume = s.value("fader4Volume", 0.0f).toFloat();

    fader1Muted = s.value("fader1Muted", false).toBool();
    fader2Muted = s.value("fader2Muted", false).toBool();
    fader3Muted = s.value("fader3Muted", false).toBool();
    fader4Muted = s.value("fader4Muted", false).toBool();

    silenceThreshold = s.value("silenceThreshold", -60).toInt();
    silenceTimeout = s.value("silenceTimeout", 0).toInt();
    if (silenceTimeout < 0)
        silenceTimeout = 0;
    logLevel = s.value("logLevel", 2).toInt();

    showLevelMetersInDashboard = s.value("show_levels_in_dashboard", true).toBool();
    showSpectrumInDashboard = s.value("show_spectrum_in_dashboard", true).toBool();
    showSpectrogramInDashboard = s.value("show_spectrogram_in_dashboard", true).toBool();
    showVectorScopeInDashboard = s.value("show_vectorscope_in_dashboard", true).toBool();
    showAnalogVUInDashboard = s.value("show_analog_vu_in_dashboard", true).toBool();
    showSignalGraphInDashboard = s.value("show_signal_graph_in_dashboard", true).toBool();
}

void AudioSettings::savePreferences() {
    QSettings s;
    EngineInstances::setValue("chunksize", chunkSize);
    EngineInstances::setValue("deviceName", QString::fromStdString(deviceName));
    QVariantMap follow = EngineInstances::ownValue("followSystemVolume").toMap();
    QString device = QString::fromStdString(deviceName);
    if (followSystemVolume)
        follow[device] = true;
    else
        follow.remove(device);
    EngineInstances::setValue("followSystemVolume", follow);
    s.setValue("volume", volume);
    s.setValue("isMuted", isMuted);
    s.setValue("fader1Volume", fader1Volume);
    s.setValue("fader2Volume", fader2Volume);
    s.setValue("fader3Volume", fader3Volume);
    s.setValue("fader4Volume", fader4Volume);

    s.setValue("fader1Muted", fader1Muted);
    s.setValue("fader2Muted", fader2Muted);
    s.setValue("fader3Muted", fader3Muted);
    s.setValue("fader4Muted", fader4Muted);

    s.setValue("silenceThreshold", silenceThreshold);
    s.setValue("silenceTimeout", silenceTimeout);
    s.setValue("logLevel", logLevel);

    s.setValue("show_levels_in_dashboard", showLevelMetersInDashboard);
    s.setValue("show_spectrum_in_dashboard", showSpectrumInDashboard);
    s.setValue("show_spectrogram_in_dashboard", showSpectrogramInDashboard);
    s.setValue("show_vectorscope_in_dashboard", showVectorScopeInDashboard);
    s.setValue("show_analog_vu_in_dashboard", showAnalogVUInDashboard);
    s.setValue("show_signal_graph_in_dashboard", showSignalGraphInDashboard);
    s.sync();
    emit settingsChanged();
}

void AudioSettings::saveFaderPreferences() {
    QSettings s;
    s.setValue("volume", volume);
    s.setValue("isMuted", isMuted);
    s.setValue("fader1Volume", fader1Volume);
    s.setValue("fader2Volume", fader2Volume);
    s.setValue("fader3Volume", fader3Volume);
    s.setValue("fader4Volume", fader4Volume);
    s.setValue("fader1Muted", fader1Muted);
    s.setValue("fader2Muted", fader2Muted);
    s.setValue("fader3Muted", fader3Muted);
    s.setValue("fader4Muted", fader4Muted);
}
