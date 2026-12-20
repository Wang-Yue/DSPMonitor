#include "models/DSPEngineController.h"

#include "engine/EngineInstances.h" // for ownValue, setValue
#include "models/LogManager.h"      // for info, error
#include "models/PipelineStage.h" // for StageBuildResult

#include <QSettings>        // for QSettings
#include <QString>          // for QString
#include <cmath>            // for abs
#include <functional>       // for function
#include <initializer_list> // for initializer_list
#include <map>              // for map
#include <optional>         // for optional
#include <vector>           // for vector

DSPEngineController::DSPEngineController(std::shared_ptr<EngineLink> engine,
                                         std::shared_ptr<AudioDeviceManager> devices,
                                         std::shared_ptr<AudioSettings> settings,
                                         std::shared_ptr<PipelineStore> pipeline,
                                         std::shared_ptr<MonitoringController> monitoring,
                                         std::shared_ptr<LevelState> levels, QObject* parent)
    : QObject(parent), m_engine(engine), m_devices(devices), m_settings(settings), m_pipeline(pipeline),
      m_monitoring(monitoring), m_levels(levels) {

    m_applyConfigTimer.setSingleShot(true);
    connect(&m_applyConfigTimer, &QTimer::timeout, this, &DSPEngineController::applyConfigNow);

    if (m_monitoring) {
        setMonitoringController(m_monitoring);
    }

    if (m_devices) {
        connect(m_devices.get(), &AudioDeviceManager::configChanged, this, &DSPEngineController::applyConfig);
    }
    if (m_pipeline) {
        connect(m_pipeline.get(), &PipelineStore::pipelineChanged, this, &DSPEngineController::applyConfig);
    }
    if (m_devices) {
        // Another engine: its own pipeline and bypass (writing its
        // configuration follows from pipelineChanged).
        connect(m_devices.get(), &AudioDeviceManager::instanceChanged, this, [this] {
            bool bypassed = EngineInstances::ownValue("engine/bypassed", false).toBool();
            if (bypassed != m_bypassed) {
                m_bypassed = bypassed;
                emit bypassChanged(bypassed);
            }
            if (m_pipeline)
                m_pipeline->reloadStages();
            else
                applyConfig();
        });
    }
    if (m_settings) {
        connect(m_settings.get(), &AudioSettings::changed, this, &DSPEngineController::applyConfig);
    }

    m_bypassed = EngineInstances::ownValue("engine/bypassed", false).toBool();
}

void DSPEngineController::setMonitoringController(std::shared_ptr<MonitoringController> monitoring) {
    m_monitoring = monitoring;
    if (m_monitoring) {
        m_monitoring->onStatusChange = [this](ProcessingState newStatus) {
            if (newStatus != status) {
                status = newStatus;
                emit statusChanged(status);
            }
        };
        m_monitoring->onStatusUpdated = [this](ProcessingState newStatus, const ProcessingStopReason& stopReason) {
            if (m_engine && m_engine->connectionCount() != m_seenConnection) {
                m_seenConnection = m_engine->connectionCount();
                // The engine owns the fader levels; the app owns the
                // pipeline, which a fresh engine may not be running yet.
                pullFadersFromEngine();
                applyConfig();
            }
            adoptLinkedMain();
            bool stateChanged = (newStatus != status);
            status = newStatus;
            lastStopReason = stopReason;
            if (stateChanged) {
                emit statusChanged(status);
            }
            emit statusUpdated(status, stopReason);
        };
        m_monitoring->onRestartEngine = nullptr;
    }
}

DSPConfiguration DSPEngineController::buildConfiguration() const {
    DSPConfiguration config;

    int sampleRate = m_devices ? m_devices->sampleRate() : AudioDeviceManager::fallbackSampleRate;
    int channelCount = m_devices ? m_devices->channels() : AudioDeviceManager::fallbackChannels;

    if (m_devices) {
        if (!m_devices->deviceName().empty())
            config.device.name = m_devices->deviceName();
        if (AudioDeviceManager::canChooseDevice())
            config.device.chunksize = m_devices->chunkSize();
        config.device.followSystemVolume = m_devices->followSystemVolume();
    }
    if (m_settings && m_settings->silenceTimeout > 0) {
        config.device.silenceThreshold = static_cast<double>(m_settings->silenceThreshold);
        config.device.silenceTimeout = static_cast<double>(m_settings->silenceTimeout);
    }

    if (m_pipeline && !m_bypassed) {
        auto buildRes = m_pipeline->buildPipeline(sampleRate, channelCount);
        config.filters = buildRes.filters;
        config.mixers = buildRes.mixers;
        config.pipeline = buildRes.steps;
    }

    return config;
}

void DSPEngineController::setBypassed(bool bypassed) {
    if (bypassed == m_bypassed)
        return;
    m_bypassed = bypassed;
    EngineInstances::setValue("engine/bypassed", bypassed);
    AppLogger::info("DSPEngineController", bypassed ? "Processing bypassed." : "Processing restored.");
    emit bypassChanged(bypassed);
    applyConfig();
}

void DSPEngineController::applyConfig() {
    m_applyConfigTimer.stop();
    m_applyConfigTimer.start(10); // coalesce bursts of edits into one write
}

void DSPEngineController::applyConfigNow() {
    if (m_pipeline) {
        m_pipeline->save();
    }

    DSPConfiguration config = buildConfiguration();
    std::string jsonStr = config.toJsonString();

    std::string err;
    bool ok = m_engine->setConfig(jsonStr, err);
    if (ok) {
        lastErrorMessage.clear();
        emit configApplied();
    } else {
        lastErrorMessage = err;
        lastStopReason.type = StopReasonType::UnknownError;
        lastStopReason.message = err;
        emit statusUpdated(status, lastStopReason);
        AppLogger::error("DSPEngineController", QString::fromStdString("Writing the configuration failed: " + err));
    }
}

void DSPEngineController::setFaderVolume(Fader fader, float db, bool instant) {
    // Linked, the main fader only shows the system volume.
    if (fader == Fader::Main && m_settings && m_settings->mainFollowsSystem)
        return;
    if (m_settings) {
        m_settings->setVolume(db, fader);
    }
    if (m_engine) {
        m_engine->setFaderVolume(fader, db, instant);
    }
}

void DSPEngineController::setFaderMute(Fader fader, bool mute) {
    if (fader == Fader::Main && m_settings && m_settings->mainFollowsSystem)
        return;
    if (m_settings) {
        m_settings->setMuted(mute, fader);
    }
    if (m_engine) {
        m_engine->setFaderMute(fader, mute);
    }
}

// The engine keeps the faders across restarts, so it is the source of truth:
// adopt its levels whenever we (re)connect.
void DSPEngineController::pullFadersFromEngine() {
    if (!m_settings || !m_engine || !m_engine->isConnected())
        return;
    for (Fader f : {Fader::Main, Fader::Aux1, Fader::Aux2, Fader::Aux3, Fader::Aux4}) {
        m_settings->setVolume(m_engine->getFaderVolume(f), f);
        m_settings->setMuted(m_engine->isFaderMuted(f), f);
    }
}

// While the engine links the main fader to the system volume, it writes the
// level into the block; show it. Unlinked, it resets the fader to 0 dB.
void DSPEngineController::adoptLinkedMain() {
    if (!m_settings || !m_engine)
        return;
    bool linked = m_engine->isMainLinked();
    bool wasLinked = m_settings->mainFollowsSystem;
    if (!linked && !wasLinked)
        return;
    m_settings->mainFollowsSystem = linked;
    float db = m_engine->getFaderVolume(Fader::Main);
    bool muted = m_engine->isFaderMuted(Fader::Main);
    if (linked != wasLinked || std::abs(db - m_settings->volume) > 0.05f || muted != m_settings->isMuted) {
        m_settings->volume = db;
        m_settings->setMuted(muted, Fader::Main); // saves, tells the views
    }
}

void DSPEngineController::toggleFaderMute(Fader fader) {
    if (!m_settings)
        return;
    bool currentMute = m_settings->getMuted(fader);
    setFaderMute(fader, !currentMute);
}
