// The device page: which device the engine processes and what it runs.
//
// On Linux the engine is a filter in front of one sink: pick it (or follow
// the default) and the chunk size. On Windows the engine runs inside every
// device it is installed on, so the page only reports what it sees.

#ifndef DEVICE_PICKER_VIEW_H
#define DEVICE_PICKER_VIEW_H

#include "models/AudioDeviceManager.h" // for AudioDeviceManager
#include "models/AudioSettings.h"      // for AudioSettings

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
    void refreshStatus();

    std::shared_ptr<AudioDeviceManager> m_devices;
    std::shared_ptr<AudioSettings> m_settings;

    QComboBox* m_deviceCombo = nullptr;
    QComboBox* m_chunkCombo = nullptr;
    QLabel* m_latencyLabel = nullptr;

    QLabel* m_stateLabel = nullptr;
    QLabel* m_engineDeviceLabel = nullptr;
    QLabel* m_formatLabel = nullptr;
    QLabel* m_configPathLabel = nullptr;
    QLabel* m_configMessageLabel = nullptr;

    bool m_refreshing = false;
};

#endif // DEVICE_PICKER_VIEW_H
