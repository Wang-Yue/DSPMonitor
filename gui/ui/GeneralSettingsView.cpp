#include "ui/GeneralSettingsView.h"

#include <QFont>         // for QFont
#include <QFontDatabase> // for QFontDatabase
#include <QFormLayout>   // for QFormLayout
#include <QGroupBox>     // for QGroupBox
#include <QHBoxLayout>   // for QHBoxLayout
#include <QLabel>        // for QLabel
#include <QScrollArea>   // for QScrollArea
#include <QSlider>       // for QSlider
#include <QString>       // for QString
#include <QVBoxLayout>   // for QVBoxLayout
#include <Qt>            // for AlignmentFlag, Orientation, operator|

static void synchronizeFormLabels(const std::vector<QFormLayout*>& forms) {
    int maxW = 0;
    QList<QLabel*> labels;
    for (auto* form : forms) {
        if (!form)
            continue;
        for (int i = 0; i < form->rowCount(); ++i) {
            auto* item = form->itemAt(i, QFormLayout::LabelRole);
            if (item && item->widget()) {
                if (auto* lbl = qobject_cast<QLabel*>(item->widget())) {
                    labels.append(lbl);
                    lbl->setAlignment(Qt::AlignLeft | Qt::AlignVCenter);
                    int w = lbl->fontMetrics().horizontalAdvance(lbl->text());
                    if (w > maxW)
                        maxW = w;
                }
            }
        }
    }
    for (auto* lbl : labels) {
        lbl->setFixedWidth(maxW);
    }
}

GeneralSettingsView::GeneralSettingsView(std::shared_ptr<AudioSettings> settings,
                                         std::shared_ptr<AudioDeviceManager> devices,
                                         std::shared_ptr<MonitoringController> monitoring, QWidget* parent)
    : QWidget(parent), m_settings(settings), m_devices(devices), m_monitoring(monitoring) {
    setupUi();
    refreshUi();

    if (m_settings) {
        connect(m_settings.get(), &AudioSettings::settingsChanged, this, &GeneralSettingsView::refreshUi);
        connect(m_settings.get(), &AudioSettings::changed, this, &GeneralSettingsView::refreshUi);
    }
}

void GeneralSettingsView::showEvent(QShowEvent* event) {
    QWidget::showEvent(event);
    refreshUi();
}

void GeneralSettingsView::setupUi() {
    auto scroll = new QScrollArea(this);
    scroll->setWidgetResizable(true);
    scroll->setFrameShape(QFrame::NoFrame);

    auto container = new QWidget(scroll);
    auto mainLayout = new QVBoxLayout(container);
    mainLayout->setContentsMargins(24, 24, 24, 24);
    mainLayout->setSpacing(16);

    const QFont monoFont = QFontDatabase::systemFont(QFontDatabase::FixedFont);

    // 1. Polling Rate Group
    auto pollGroup = new QGroupBox(tr("Polling Rate"), container);
    auto pollForm = new QFormLayout(pollGroup);
    pollForm->setFieldGrowthPolicy(QFormLayout::AllNonFixedFieldsGrow);

    auto pollSliderLayout = new QHBoxLayout();
    m_pollingRateSlider = new QSlider(Qt::Horizontal, pollGroup);
    m_pollingRateSlider->setRange(1, 60);
    pollSliderLayout->addWidget(m_pollingRateSlider);

    m_pollingRateLabel = new QLabel("30 Hz", pollGroup);
    m_pollingRateLabel->setFont(monoFont);
    m_pollingRateLabel->setAlignment(Qt::AlignRight | Qt::AlignVCenter);
    m_pollingRateLabel->setMinimumWidth(60);
    pollSliderLayout->addWidget(m_pollingRateLabel);

    pollForm->addRow(tr("Polling Rate:"), pollSliderLayout);

    auto pollSubLbl = new QLabel(tr("Adjust the frequency of UI updates for meters and spectrum."), pollGroup);
    pollSubLbl->setWordWrap(true);
    {
        QFont font = pollSubLbl->font();
        font.setPointSize(11);
        pollSubLbl->setFont(font);
        pollSubLbl->setObjectName("secondaryLabel");
    }
    pollForm->addRow(pollSubLbl);

    connect(m_pollingRateSlider, &QSlider::valueChanged, [this](int val) {
        if (m_monitoring) {
            m_monitoring->setPollingRate(static_cast<double>(val));
        }
        m_pollingRateLabel->setText(QString("%1 Hz").arg(val));
        if (m_settings) {
            m_settings->savePreferences();
        }
    });

    mainLayout->addWidget(pollGroup);

    // 2. Silence Detection Group
    auto silenceGroup = new QGroupBox(tr("Silence Detection"), container);
    auto silenceForm = new QFormLayout(silenceGroup);
    silenceForm->setFieldGrowthPolicy(QFormLayout::AllNonFixedFieldsGrow);

    auto threshSliderLayout = new QHBoxLayout();
    m_silenceThresholdSlider = new QSlider(Qt::Horizontal, silenceGroup);
    m_silenceThresholdSlider->setRange(-120, 0);
    threshSliderLayout->addWidget(m_silenceThresholdSlider);

    m_silenceThresholdLabel = new QLabel("-60 dB", silenceGroup);
    m_silenceThresholdLabel->setFont(monoFont);
    m_silenceThresholdLabel->setAlignment(Qt::AlignRight | Qt::AlignVCenter);
    m_silenceThresholdLabel->setMinimumWidth(60);
    threshSliderLayout->addWidget(m_silenceThresholdLabel);

    silenceForm->addRow(tr("Silence Threshold:"), threshSliderLayout);

    connect(m_silenceThresholdSlider, &QSlider::valueChanged, [this](int val) {
        if (m_settings) {
            m_settings->setSilenceThreshold(val);
        }
        m_silenceThresholdLabel->setText(QString("%1 dB").arg(val));
    });

    auto timeoutSliderLayout = new QHBoxLayout();
    m_silenceTimeoutSlider = new QSlider(Qt::Horizontal, silenceGroup);
    m_silenceTimeoutSlider->setRange(0, 60);
    timeoutSliderLayout->addWidget(m_silenceTimeoutSlider);

    m_silenceTimeoutLabel = new QLabel(tr("Disabled"), silenceGroup);
    m_silenceTimeoutLabel->setFont(monoFont);
    m_silenceTimeoutLabel->setAlignment(Qt::AlignRight | Qt::AlignVCenter);
    m_silenceTimeoutLabel->setMinimumWidth(60);
    timeoutSliderLayout->addWidget(m_silenceTimeoutLabel);

    silenceForm->addRow(tr("Silence Timeout:"), timeoutSliderLayout);

    connect(m_silenceTimeoutSlider, &QSlider::valueChanged, [this](int val) {
        if (m_settings) {
            m_settings->setSilenceTimeout(val);
        }
        if (val == 0) {
            m_silenceTimeoutLabel->setText(tr("Disabled"));
        } else {
            m_silenceTimeoutLabel->setText(QString("%1 s").arg(val));
        }
    });

    auto silenceSubLbl =
        new QLabel(tr("Pause processing if the input signal is silent for the specified duration."), silenceGroup);
    silenceSubLbl->setWordWrap(true);
    {
        QFont font = silenceSubLbl->font();
        font.setPointSize(11);
        silenceSubLbl->setFont(font);
        silenceSubLbl->setObjectName("secondaryLabel");
    }
    silenceForm->addRow(silenceSubLbl);

    mainLayout->addWidget(silenceGroup);
    mainLayout->addStretch();

    scroll->setWidget(container);

    synchronizeFormLabels({pollForm, silenceForm});

    auto outerLayout = new QVBoxLayout(this);
    outerLayout->setContentsMargins(0, 0, 0, 0);
    outerLayout->addWidget(scroll);
}

void GeneralSettingsView::refreshUi() {
    m_isRefreshing = true;

    if (m_settings) {
        // Silence settings
        if (m_silenceThresholdSlider && !m_silenceThresholdSlider->isSliderDown()) {
            m_silenceThresholdSlider->blockSignals(true);
            m_silenceThresholdSlider->setValue(m_settings->silenceThreshold);
            m_silenceThresholdSlider->blockSignals(false);
        }
        if (m_silenceThresholdLabel) {
            m_silenceThresholdLabel->setText(QString("%1 dB").arg(m_settings->silenceThreshold));
        }

        if (m_silenceTimeoutSlider && !m_silenceTimeoutSlider->isSliderDown()) {
            m_silenceTimeoutSlider->blockSignals(true);
            m_silenceTimeoutSlider->setValue(m_settings->silenceTimeout);
            m_silenceTimeoutSlider->blockSignals(false);
        }
        if (m_silenceTimeoutLabel) {
            if (m_settings->silenceTimeout == 0) {
                m_silenceTimeoutLabel->setText(tr("Disabled"));
            } else {
                m_silenceTimeoutLabel->setText(QString("%1 s").arg(m_settings->silenceTimeout));
            }
        }
    }

    if (m_monitoring) {
        int pollRate = static_cast<int>(m_monitoring->pollingRate());
        if (m_pollingRateSlider && !m_pollingRateSlider->isSliderDown()) {
            m_pollingRateSlider->blockSignals(true);
            m_pollingRateSlider->setValue(pollRate);
            m_pollingRateSlider->blockSignals(false);
        }
        if (m_pollingRateLabel) {
            m_pollingRateLabel->setText(QString("%1 Hz").arg(pollRate));
        }
    }

    m_isRefreshing = false;
}
