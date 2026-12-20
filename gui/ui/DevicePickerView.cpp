#include "ui/DevicePickerView.h"

#include "engine/EngineLink.h" // for EngineLink

#include <QFont>         // for QFont
#include <QFontDatabase> // for QFontDatabase
#include <QAbstractItemView> // for QAbstractItemView
#include <QFormLayout>   // for QFormLayout
#include <QGroupBox>     // for QGroupBox
#include <QHBoxLayout>   // for QHBoxLayout
#include <QScrollArea>   // for QScrollArea
#include <QShowEvent>    // for QShowEvent
#include <QString>       // for QString
#include <QVBoxLayout>   // for QVBoxLayout

namespace {
QLabel* makeNote(const QString& text, QWidget* parent) {
    auto label = new QLabel(text, parent);
    label->setWordWrap(true);
    label->setObjectName("secondaryLabel");
    QFont font = label->font();
    font.setPointSize(11);
    label->setFont(font);
    return label;
}

QString stateText(ProcessingState state) {
    switch (state) {
    case ProcessingState::Running:
        return QObject::tr("🟢 Running");
    case ProcessingState::Paused:
        return QObject::tr("🟡 Paused (silence)");
    case ProcessingState::Stalled:
        return QObject::tr("🟠 Stalled");
    case ProcessingState::Starting:
        return QObject::tr("🟡 Starting");
    case ProcessingState::Inactive:
        break;
    }
    return QObject::tr("🔴 Inactive");
}
} // namespace

DevicePickerView::DevicePickerView(std::shared_ptr<AudioDeviceManager> devices,
                                   std::shared_ptr<AudioSettings> settings, QWidget* parent)
    : QWidget(parent), m_devices(std::move(devices)), m_settings(std::move(settings)) {
    setupUi();
    refreshInstances();
    refreshDevices();
    refreshStatus();

    if (m_devices) {
        connect(m_devices.get(), &AudioDeviceManager::devicesRefreshed, this, [this]() {
            refreshDevices();
            refreshStatus();
        });
        connect(m_devices.get(), &AudioDeviceManager::instancesRefreshed, this, &DevicePickerView::refreshInstances);
        connect(m_devices.get(), &AudioDeviceManager::instanceChanged, this, [this]() {
            refreshInstances();
            refreshDevices();
            refreshStatus();
        });
        connect(m_devices.get(), &AudioDeviceManager::formatChanged, this, &DevicePickerView::refreshStatus);
        connect(m_devices.get(), &AudioDeviceManager::configChanged, this, &DevicePickerView::refreshStatus);
    }
}

void DevicePickerView::showEvent(QShowEvent* event) {
    QWidget::showEvent(event);
    if (m_devices)
        m_devices->refresh();
    refreshInstances();
    refreshDevices();
    refreshStatus();
}

void DevicePickerView::setupUi() {
    auto scroll = new QScrollArea(this);
    scroll->setWidgetResizable(true);
    scroll->setFrameShape(QFrame::NoFrame);

    auto container = new QWidget(scroll);
    auto mainLayout = new QVBoxLayout(container);
    mainLayout->setContentsMargins(24, 24, 24, 24);
    mainLayout->setSpacing(16);

    const QFont monoFont = QFontDatabase::systemFont(QFontDatabase::FixedFont);

    // 1. Device
    auto deviceGroup = new QGroupBox(tr("Output Device"), container);
    auto deviceForm = new QFormLayout(deviceGroup);
    deviceForm->setFieldGrowthPolicy(QFormLayout::AllNonFixedFieldsGrow);

    m_instanceCombo = new QComboBox(deviceGroup);
    m_instanceCombo->setSizeAdjustPolicy(QComboBox::AdjustToMinimumContentsLengthWithIcon);
    connect(m_instanceCombo, QOverload<int>::of(&QComboBox::currentIndexChanged), this, [this](int index) {
        if (m_refreshing || !m_devices || index < 0)
            return;
        m_devices->setInstance(m_instanceCombo->itemData(index).toString().toStdString());
    });
#if defined(_WIN32)
    deviceForm->addRow(tr("Device:"), m_instanceCombo);
    deviceForm->addRow(makeNote(tr("DSPMonitor runs inside each playback device it is installed on, at the "
                                   "device's own format, and each device has its own pipeline and faders. "
                                   "Pick the one to work on. To add or remove a device, run Install.cmd or "
                                   "Uninstall.cmd in the DSPMonitor folder."),
                                deviceGroup));
#else
    deviceForm->addRow(tr("Engine:"), m_instanceCombo);
    deviceForm->addRow(makeNote(tr("Each DSPMonitor daemon filters one device, with its own pipeline and "
                                   "faders. To filter another device as well, start a named one: "
                                   "systemctl --user enable --now dspmonitor@<name>.service"),
                                deviceGroup));
#endif

    if (AudioDeviceManager::canChooseDevice()) {
        m_deviceCombo = new QComboBox(deviceGroup);
        m_deviceCombo->setSizeAdjustPolicy(QComboBox::AdjustToMinimumContentsLengthWithIcon);
        connect(m_deviceCombo, QOverload<int>::of(&QComboBox::currentIndexChanged), this, [this](int index) {
            if (m_refreshing || !m_devices || index < 0)
                return;
            m_devices->setDeviceName(m_deviceCombo->itemData(index).toString().toStdString());
        });
        deviceForm->addRow(tr("Device:"), m_deviceCombo);
        deviceForm->addRow(makeNote(tr("DSPMonitor processes everything played on this device. "
                                       "\"Follow default\" moves with the system's default output."),
                                    deviceGroup));
    }

    m_followVolumeCheck = new QCheckBox(tr("Main fader follows system volume"), deviceGroup);
    connect(m_followVolumeCheck, &QCheckBox::toggled, this, [this](bool on) {
        if (m_refreshing || !m_devices)
            return;
        m_devices->setFollowSystemVolume(on);
    });
    deviceForm->addRow(QString(), m_followVolumeCheck);
    deviceForm->addRow(makeNote(tr("The main fader shows the device's own volume and mute, and the device applies "
                                   "them: DSPMonitor does not change the level again, so Loudness compensation "
                                   "sees the real listening level. Devices without a volume control keep the "
                                   "fader as it is."),
                                deviceGroup));
    mainLayout->addWidget(deviceGroup);

    // 2. What the engine runs
    auto engineGroup = new QGroupBox(tr("Engine"), container);
    auto engineForm = new QFormLayout(engineGroup);
    engineForm->setFieldGrowthPolicy(QFormLayout::AllNonFixedFieldsGrow);

    m_stateLabel = new QLabel(engineGroup);
    engineForm->addRow(tr("State:"), m_stateLabel);
    m_engineDeviceLabel = new QLabel(engineGroup);
    m_engineDeviceLabel->setTextInteractionFlags(Qt::TextSelectableByMouse);
    engineForm->addRow(tr("Device:"), m_engineDeviceLabel);
    m_formatLabel = new QLabel(engineGroup);
    m_formatLabel->setFont(monoFont);
    engineForm->addRow(tr("Format:"), m_formatLabel);
    m_chunkLabel = new QLabel(engineGroup);
    m_chunkLabel->setFont(monoFont);
    engineForm->addRow(tr("Chunk Size:"), m_chunkLabel);
#if defined(_WIN32)
    engineForm->addRow(makeNote(tr("Frames per cycle, as the Windows audio engine runs the device."), engineGroup));
#else
    engineForm->addRow(makeNote(tr("Frames per cycle, as PipeWire runs the graph. DSPMonitor processes each "
                                   "cycle as it comes and adds no latency of its own."),
                                engineGroup));
#endif
    m_configPathLabel = new QLabel(engineGroup);
    m_configPathLabel->setFont(monoFont);
    m_configPathLabel->setWordWrap(true);
    m_configPathLabel->setTextInteractionFlags(Qt::TextSelectableByMouse);
    engineForm->addRow(tr("Configuration:"), m_configPathLabel);
    m_configMessageLabel = new QLabel(engineGroup);
    m_configMessageLabel->setWordWrap(true);
    m_configMessageLabel->setTextInteractionFlags(Qt::TextSelectableByMouse);
    engineForm->addRow(tr("Last Load:"), m_configMessageLabel);
    mainLayout->addWidget(engineGroup);

    mainLayout->addStretch();
    scroll->setWidget(container);

    auto outer = new QVBoxLayout(this);
    outer->setContentsMargins(0, 0, 0, 0);
    outer->addWidget(scroll);
}

void DevicePickerView::refreshInstances() {
    if (!m_devices || !m_instanceCombo || m_instanceCombo->view()->isVisible())
        return;
    m_refreshing = true;
    const std::string chosen = m_devices->instance();
    m_instanceCombo->clear();
    bool found = false;
    for (const auto& instance : m_devices->instances()) {
        QString name = QString::fromStdString(instance.name);
#if defined(_WIN32)
        if (!instance.available)
            name = tr("%1 (not connected)").arg(name);
#else
        if (!instance.available)
            name = tr("%1 (not running)").arg(name);
#endif
        m_instanceCombo->addItem(name, QString::fromStdString(instance.id));
        found = found || instance.id == chosen;
    }
    // Keep the current one listed even if it went away.
    if (!found)
        m_instanceCombo->addItem(chosen.empty() ? tr("Default") : tr("%1 (gone)").arg(QString::fromStdString(chosen)),
                                 QString::fromStdString(chosen));
    m_instanceCombo->setCurrentIndex(m_instanceCombo->findData(QString::fromStdString(chosen)));
    m_refreshing = false;
}

void DevicePickerView::refreshDevices() {
    if (!m_devices)
        return;
    m_refreshing = true;

    // Leave the list alone while it is open.
    if (m_deviceCombo && !m_deviceCombo->view()->isVisible()) {
        const std::string chosen = m_devices->deviceName();
        m_deviceCombo->clear();
        m_deviceCombo->addItem(tr("Follow default"), QString());
        bool found = chosen.empty();
        for (const auto& device : m_devices->devices()) {
            m_deviceCombo->addItem(QString::fromStdString(device.name), QString::fromStdString(device.id));
            found = found || device.id == chosen;
        }
        // Keep a chosen device that is unplugged right now selectable.
        if (!found)
            m_deviceCombo->addItem(tr("%1 (not connected)").arg(QString::fromStdString(chosen)),
                                   QString::fromStdString(chosen));
        m_deviceCombo->setCurrentIndex(m_deviceCombo->findData(QString::fromStdString(chosen)));
    }

    m_refreshing = false;
}

void DevicePickerView::refreshStatus() {
    if (!m_devices)
        return;
    auto engine = m_devices->engine();
    bool connected = engine && engine->isConnected();

    // Per device: another device has its own choice.
    if (m_followVolumeCheck) {
        m_refreshing = true;
        m_followVolumeCheck->setChecked(m_devices->followSystemVolume());
        m_refreshing = false;
    }


    StateUpdate status = engine ? engine->getStatus() : StateUpdate{};
    m_stateLabel->setText(stateText(status.state));
    m_stateLabel->setToolTip(connected ? QString() : QString::fromStdString(status.stopReason.message));

    m_engineDeviceLabel->setText(m_devices->deviceDescription().empty()
                                     ? tr("—")
                                     : QString::fromStdString(m_devices->deviceDescription()));
    m_formatLabel->setText(m_devices->hasFormat()
                               ? tr("%1 Hz · %2 ch").arg(m_devices->sampleRate()).arg(m_devices->channels())
                               : tr("—"));
    m_chunkLabel->setText(connected && m_devices->chunkSize() > 0 && m_devices->hasFormat()
                              ? tr("%1 frames · ≈ %2 ms")
                                    .arg(m_devices->chunkSize())
                                    .arg(m_devices->latencyMs(), 0, 'f', 1)
                              : tr("—"));
    m_configPathLabel->setText(engine ? QString::fromStdString(engine->configPath()) : QString());

    if (!connected) {
        m_configMessageLabel->setText(QString::fromStdString(status.stopReason.message));
    } else {
        std::string message = engine->configMessage();
        m_configMessageLabel->setText(message.empty() ? tr("—") : QString::fromStdString(message));
    }
}
