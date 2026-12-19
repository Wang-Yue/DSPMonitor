// The device page: which device the engine processes and what it runs.
//
// There is one engine per device (see EngineInstances); the page picks the
// one the app controls. On Windows that is a playback device DSPMonitor is
// installed on. On Linux it is a daemon (the default one or a named
// instance), a filter in front of one sink: pick the sink (or follow the
// default) and the chunk size.

#ifndef DEVICE_PICKER_VIEW_H
#define DEVICE_PICKER_VIEW_H

#include "models/AudioDeviceManager.h" // for AudioDeviceManager
#include "models/AudioSettings.h"      // for AudioSettings

#include <QCheckBox>        // for QCheckBox
#include <QComboBox>        // for QComboBox
#include <QLabel>           // for QLabel
#include <QObject>          // for Q_OBJECT
#include <QWidget>          // for QWidget
#include <QtCore/qglobal.h> // for Q_DISABLE_COPY
#include <memory>           // for shared_ptr

class DevicePickerView : public QWidget {
    Q_OBJECT
    Q_DISABLE_COPY(DevicePickerView)

public:
    DevicePickerView(std::shared_ptr<AudioDeviceManager> devices, std::shared_ptr<AudioSettings> settings,
                     QWidget* parent = nullptr);

protected:
    void showEvent(QShowEvent* event) override;

private:
    void setupUi();
    void refreshDevices();
    void refreshInstances();
    void refreshStatus();

    std::shared_ptr<AudioDeviceManager> m_devices;
    std::shared_ptr<AudioSettings> m_settings;

    QComboBox* m_instanceCombo = nullptr;
    QComboBox* m_deviceCombo = nullptr;
    QComboBox* m_chunkCombo = nullptr;
    QCheckBox* m_followVolumeCheck = nullptr;
    QLabel* m_latencyLabel = nullptr;

    QLabel* m_stateLabel = nullptr;
    QLabel* m_engineDeviceLabel = nullptr;
    QLabel* m_formatLabel = nullptr;
    QLabel* m_configPathLabel = nullptr;
    QLabel* m_configMessageLabel = nullptr;

    bool m_refreshing = false;
};

#endif // DEVICE_PICKER_VIEW_H
