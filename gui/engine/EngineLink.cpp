#include "engine/EngineLink.h"

#include "engine/EngineInstances.h" // for blockName, configPath, key

#include "DSPSharedMap.h"   // for dspm_map, dspm_unmap, dspm_read_text
#include "DSPSharedState.h" // for dspm_shared, dspm_load32, ...
#include "room_correction/MeasurementFFT.h"

#include <QByteArray>
#include <QCryptographicHash>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QSaveFile>
#include <QSettings>
#include <QString>
#include <QStringList>
#include <algorithm> // for min, max
#include <chrono>    // for steady_clock
#include <cmath>     // for log10, sqrt, cos, pow, floor, ceil
#include <mutex>     // for mutex, lock_guard
#include <utility>   // for move

namespace {

constexpr float kSilentDb = -100.0f;
/// Frames a reader may trust behind the newest (the engine writes up to
/// DSPM_HISTORY_MAX_WRITE frames ahead of what it has published).
constexpr uint64_t kTrustedFrames = DSPM_HISTORY_FRAMES - DSPM_HISTORY_MAX_WRITE;
constexpr uint64_t kMaxLevelFrames = 16384;
/// The engine beats every 250 ms; after this long without a beat it is gone.
constexpr auto kStaleAfter = std::chrono::milliseconds(2000);
constexpr auto kReconnectEvery = std::chrono::milliseconds(1000);

std::mutex s_logMutex;
EngineLink::LogCallback s_logCallback;

float toDb(double value) {
    if (!(value > 0.0) || !std::isfinite(value))
        return kSilentDb;
    return std::max(static_cast<float>(20.0 * std::log10(value)), kSilentDb);
}

dspm_side* side(dspm_shared* block, bool isCapture) {
    return isCapture ? dspm_capture(block) : dspm_playback(block);
}

/// The latest `n` frames of one channel (oldest first), zero-padded at the
/// start if the engine has written fewer.
void readLatest(dspm_side* s, int channel, uint64_t end, size_t n, float* out) {
    const uint32_t* history = dspm_side_history(s, channel);
    for (size_t i = 0; i < n; ++i) {
        uint64_t back = n - i;
        if (back > end) {
            out[i] = 0.0f;
            continue;
        }
        uint64_t at = (end - back) & (DSPM_HISTORY_FRAMES - 1);
        out[i] = dspm_bits_to_float(dspm_load32_relaxed(&history[at]));
    }
}

int stateOf(dspm_shared* block) {
    return static_cast<int>(dspm_load32(&block->state));
}

} // namespace

EngineLink::EngineLink() {
    connect();
}

EngineLink::~EngineLink() {
    disconnect();
}

void EngineLink::log(const std::string& level, const std::string& message) {
    LogCallback cb;
    {
        std::lock_guard<std::mutex> lock(s_logMutex);
        cb = s_logCallback;
    }
    if (cb)
        cb(level, "Link", message, 0);
}

void EngineLink::readEngineLog() {
    LogCallback cb;
    {
        std::lock_guard<std::mutex> lock(s_logMutex);
        cb = s_logCallback;
    }
    uint32_t count = dspm_load32(&m_block->log_count);
    // Lines already overwritten are gone.
    if (count - m_logNext > DSPM_LOG_LINES)
        m_logNext = count - DSPM_LOG_LINES;
    std::string text(DSPM_LOG_BYTES, '\0');
    while (m_logNext != count) {
        uint32_t level = 0;
        uint64_t timeMs = 0;
        int read = dspm_log_read(m_block, m_logNext, &level, &timeMs, text.data());
        if (read == 0)
            break; // still being written
        ++m_logNext;
        if (read < 0 || !cb)
            continue;
        std::string line(text.c_str());
        // "label: message"
        std::string label;
        auto colon = line.find(": ");
        if (colon != std::string::npos && colon > 0 && line.find(' ') >= colon) {
            label = line.substr(0, colon);
            line.erase(0, colon + 2);
        }
        const char* name = level == DSPM_LOG_ERROR   ? "ERROR"
                           : level == DSPM_LOG_WARN  ? "WARN"
                           : level == DSPM_LOG_DEBUG ? "DEBUG"
                           : level == DSPM_LOG_TRACE ? "TRACE"
                                                     : "INFO";
        cb(name, label, line, static_cast<int64_t>(timeMs));
    }
}

void EngineLink::setLogCallback(LogCallback callback) {
    std::lock_guard<std::mutex> lock(s_logMutex);
    s_logCallback = std::move(callback);
}

void EngineLink::connect() {
    m_lastConnectAttempt = std::chrono::steady_clock::now();
    char error[256] = {0};
    std::string name = EngineInstances::blockName(m_instance);
    if (name.empty())
        return;
    dspm_shared* block = dspm_map(name.c_str(), 0, nullptr, error, sizeof(error));
    if (!block)
        return;
    m_block = block;
    // Alive once the heartbeat moves: a block can outlive its engine.
    m_alive = false;
    m_lastEngineBeat = dspm_load32(&block->engine_heartbeat);
    m_lastBeatChange = std::chrono::steady_clock::now();
    // Start with the lines the engine has kept.
    uint32_t logCount = dspm_load32(&block->log_count);
    m_logNext = logCount > DSPM_LOG_LINES ? logCount - DSPM_LOG_LINES : 0;
    m_levelIndex[0] = m_levelIndex[1] = 0;
}

void EngineLink::disconnect() {
    if (m_block) {
        dspm_unmap(m_block);
        m_block = nullptr;
    }
    m_alive = false;
}

void EngineLink::setInstance(const std::string& instance) {
    EngineInstances::setCurrent(instance);
    if (instance == m_instance)
        return;
    m_instance = instance;
    disconnect();
    // Map the new block on the next poll.
    m_lastConnectAttempt = {};
}

void EngineLink::poll() {
    auto now = std::chrono::steady_clock::now();
    if (!m_block) {
        if (now - m_lastConnectAttempt >= kReconnectEvery)
            connect();
        if (!m_block)
            return;
    }

    uint32_t beat = dspm_load32(&m_block->engine_heartbeat);
    if (beat != m_lastEngineBeat) {
        m_lastEngineBeat = beat;
        m_lastBeatChange = now;
        if (!m_alive) {
            log("INFO", "Connected to the engine (process " + std::to_string(m_block->engine_pid) + ")");
            ++m_connectionCount;
        }
        m_alive = true;
    } else if (now - m_lastBeatChange > kStaleAfter) {
        // The engine has stopped; map again until one is back.
        if (m_alive)
            log("WARN", "The engine stopped responding");
        disconnect();
        return;
    }

    // Keep telemetry flowing while the app runs.
    dspm_add32(&m_block->viewer_heartbeat, 1);

    // The engine's own log, which says what each configuration load did.
    readEngineLog();
}

std::string EngineLink::readText(int field) const {
    if (!m_block)
        return {};
    std::string text(DSPM_TEXT_BYTES, '\0');
    dspm_read_text(m_block, field, text.data());
    text.resize(std::char_traits<char>::length(text.c_str()));
    return text;
}

// MARK: Configuration

std::string EngineLink::defaultConfigPath() const {
    return EngineInstances::configPath(m_instance);
}

std::string EngineLink::configPath() const {
#if defined(_WIN32)
    // A device without its own file runs the shared config.json; editing it
    // here gives the device its own file rather than changing every device.
    if (!m_instance.empty())
        return defaultConfigPath();
#endif
    std::string path = readText(DSPM_TEXT_CONFIG_PATH);
    return path.empty() ? defaultConfigPath() : path;
}

bool EngineLink::start(const std::string& configJson, std::string& errorMessage) {
    errorMessage.clear();
    QString path = QString::fromStdString(configPath());
    QByteArray content = QByteArray::fromStdString(configJson);

    QByteArray existing;
    {
        QFile current(path);
        if (current.open(QIODevice::ReadOnly))
            existing = current.readAll();
    }
    if (existing == content)
        return true;

    // Keep a copy of a configuration the app did not write (hand-edited,
    // say) before replacing it.
    QSettings settings;
    QString hashKey = EngineInstances::key("engine/lastWrittenHash");
    QByteArray lastWritten = settings.value(hashKey).toByteArray();
    QByteArray existingHash = QCryptographicHash::hash(existing, QCryptographicHash::Sha256).toHex();
    if (!existing.isEmpty() && existingHash != lastWritten) {
        QString backup = path + ".bak";
        QFile::remove(backup);
        if (QFile::copy(path, backup))
            log("INFO", "Saved the previous configuration as " + backup.toStdString());
    }

    QDir().mkpath(QFileInfo(path).absolutePath());
#if defined(_WIN32)
    // In place: the file carries the permissions that let this user write
    // it, which a replacement file would not.
    QFile file(path);
    if (!file.open(QIODevice::WriteOnly | QIODevice::Truncate) || file.write(content) != content.size()) {
        errorMessage = "Cannot write " + path.toStdString() + ": " + file.errorString().toStdString();
        log("ERROR", errorMessage);
        return false;
    }
    file.close();
#else
    QSaveFile file(path);
    if (!file.open(QIODevice::WriteOnly) || file.write(content) != content.size() || !file.commit()) {
        errorMessage = "Cannot write " + path.toStdString() + ": " + file.errorString().toStdString();
        log("ERROR", errorMessage);
        return false;
    }
#endif
    settings.setValue(hashKey,
                      QCryptographicHash::hash(content, QCryptographicHash::Sha256).toHex());
    log("DEBUG", "Wrote " + path.toStdString());
    return true;
}

bool EngineLink::setConfig(const std::string& configJson, std::string& errorMessage) {
    return start(configJson, errorMessage);
}

// MARK: Faders

void EngineLink::setFaderVolume(Fader fader, float db, bool) {
    if (!m_block)
        return;
    int i = static_cast<int>(fader);
    dspm_store32(dspm_fader_volume(m_block, i), dspm_float_to_bits(db));
    dspm_add32(&m_block->fader_generation, 1);
}

void EngineLink::setFaderMute(Fader fader, bool mute) {
    if (!m_block)
        return;
    int i = static_cast<int>(fader);
    dspm_store32(dspm_fader_muted(m_block, i), mute ? 1u : 0u);
    dspm_add32(&m_block->fader_generation, 1);
}

float EngineLink::getFaderVolume(Fader fader) const {
    if (!m_block)
        return 0.0f;
    return dspm_bits_to_float(dspm_load32(dspm_fader_volume(m_block, static_cast<int>(fader))));
}

bool EngineLink::isFaderMuted(Fader fader) const {
    if (!m_block)
        return false;
    return dspm_load32(dspm_fader_muted(m_block, static_cast<int>(fader))) != 0;
}

bool EngineLink::isMainLinked() const {
    return isConnected() && dspm_load32(&m_block->main_linked) != 0;
}

// MARK: Status

StateUpdate EngineLink::getStatus() const {
    StateUpdate res;
    if (!isConnected()) {
        res.state = ProcessingState::Inactive;
        res.stopReason.type = StopReasonType::UnknownError;
#if defined(_WIN32)
        res.stopReason.message = "Waiting for the audio engine: DSPMonitor starts with the first sound played on a "
                                 "device it is installed on.";
#else
        res.stopReason.message = "The DSPMonitor service is not running. Start it with: systemctl --user start " +
                                 (m_instance.empty() ? std::string("dspmonitor") : "dspmonitor@" + m_instance);
#endif
        return res;
    }
    switch (stateOf(m_block)) {
    case DSPM_STATE_STARTING:
        res.state = ProcessingState::Starting;
        break;
    case DSPM_STATE_RUNNING:
        res.state = ProcessingState::Running;
        break;
    case DSPM_STATE_PAUSED:
        res.state = ProcessingState::Paused;
        break;
    case DSPM_STATE_STALLED:
        res.state = ProcessingState::Stalled;
        break;
    default:
        res.state = ProcessingState::Inactive;
        break;
    }
    if (dspm_load32(&m_block->config_status) == DSPM_CONFIG_REJECTED) {
        res.stopReason.type = StopReasonType::UnknownError;
        res.stopReason.message = "Configuration not applied: " + readText(DSPM_TEXT_MESSAGE);
    }
    return res;
}

int EngineLink::sampleRate() const {
    return isConnected() ? static_cast<int>(dspm_load32(&m_block->sample_rate)) : 0;
}

int EngineLink::channels() const {
    return isConnected() ? static_cast<int>(dspm_load32(&m_block->channels)) : 0;
}

int EngineLink::chunkSize() const {
    return isConnected() ? static_cast<int>(dspm_load32(&m_block->chunk_size)) : 0;
}

std::string EngineLink::deviceDescription() const {
    return isConnected() ? readText(DSPM_TEXT_DEVICE) : std::string();
}

std::string EngineLink::configMessage() const {
    return isConnected() ? readText(DSPM_TEXT_MESSAGE) : std::string();
}

std::vector<AudioDevice> EngineLink::availableDevices() const {
    std::vector<AudioDevice> devices;
    const QStringList lines = QString::fromStdString(readText(DSPM_TEXT_DEVICES)).split('\n', Qt::SkipEmptyParts);
    for (const QString& line : lines) {
        QStringList parts = line.split('\t');
        if (parts.size() < 2)
            continue;
        devices.push_back(AudioDevice{parts[1].toStdString(), parts[0].toStdString()});
    }
    return devices;
}

// MARK: Telemetry

VuLevels EngineLink::getVuLevels() {
    VuLevels res;
    if (!isConnected())
        return res;
    bool running = stateOf(m_block) == DSPM_STATE_RUNNING;
    for (int which = 0; which < 2; ++which) {
        bool isCapture = which == 0;
        dspm_side* s = side(m_block, isCapture);
        int channels = std::min<int>(dspm_load32_relaxed(&s->channels), DSPM_MAX_CHANNELS);
        uint64_t end = dspm_load64(&s->write_index);
        uint64_t& from = m_levelIndex[which];
        if (from > end || end - from > kTrustedFrames)
            from = end > kMaxLevelFrames ? end - kMaxLevelFrames : 0;
        size_t n = static_cast<size_t>(std::min<uint64_t>(end - from, kMaxLevelFrames));

        std::vector<float>& peaks = m_lastPeak[which];
        std::vector<float>& rmss = m_lastRms[which];
        if (n == 0 && running && static_cast<int>(peaks.size()) == channels) {
            // No new frames since the last call: keep showing the last levels.
        } else {
            peaks.assign(channels, kSilentDb);
            rmss.assign(channels, kSilentDb);
            std::vector<float> frames(n);
            for (int ch = 0; ch < channels && n > 0; ++ch) {
                readLatest(s, ch, end, n, frames.data());
                double sum = 0.0, peak = 0.0;
                for (float x : frames) {
                    sum += static_cast<double>(x) * x;
                    peak = std::max(peak, static_cast<double>(std::fabs(x)));
                }
                peaks[ch] = toDb(peak);
                rmss[ch] = toDb(std::sqrt(sum / static_cast<double>(n)));
            }
        }
        from = end;
        if (!running) {
            peaks.assign(channels, kSilentDb);
            rmss.assign(channels, kSilentDb);
        }
        if (isCapture) {
            res.capture_peak = peaks;
            res.capture_rms = rmss;
        } else {
            res.playback_peak = peaks;
            res.playback_rms = rmss;
        }
    }
    return res;
}

bool EngineLink::getSamples(bool isCapture, size_t nFrames, AudioSamplesData& outSamples) const {
    outSamples.channels.clear();
    if (!isConnected() || nFrames == 0)
        return false;
    dspm_side* s = side(m_block, isCapture);
    int channels = std::min<int>(dspm_load32_relaxed(&s->channels), DSPM_MAX_CHANNELS);
    uint64_t end = dspm_load64(&s->write_index);
    if (channels == 0 || end == 0)
        return false;
    nFrames = static_cast<size_t>(std::min<uint64_t>(nFrames, std::min<uint64_t>(end, kTrustedFrames)));
    outSamples.channels.resize(channels);
    for (int ch = 0; ch < channels; ++ch) {
        outSamples.channels[ch].resize(nFrames);
        readLatest(s, ch, end, nFrames, outSamples.channels[ch].data());
    }
    return true;
}

// Log-binned magnitude spectrum of the recent signal: an FFT of the next
// power of two of samplerate / minFreq frames (one channel, or the average
// of all), Hann window, magnitudes scaled by 2 / sum(window) (DC and
// Nyquist by half that) in dBFS. Each of the nBins log-spaced bins from
// minFreq to maxFreq is the maximum over the FFT bins it covers, or the
// nearest FFT bin if it covers none.
bool EngineLink::getSpectrum(bool isCapture, int channel, double minFreq, double maxFreq, size_t nBins,
                             SpectrumData& outSpectrum) const {
    outSpectrum.frequencies.clear();
    outSpectrum.magnitudes.clear();
    int rate = sampleRate();
    if (!isConnected() || rate <= 0 || nBins < 2 || minFreq <= 0 || maxFreq <= minFreq || minFreq >= rate)
        return false;
    dspm_side* s = side(m_block, isCapture);
    int channels = std::min<int>(dspm_load32_relaxed(&s->channels), DSPM_MAX_CHANNELS);
    uint64_t end = dspm_load64(&s->write_index);
    if (channels == 0 || end == 0 || channel >= channels)
        return false;

    size_t length = static_cast<size_t>(std::ceil(rate / minFreq));
    size_t n = 1;
    while (n < length)
        n <<= 1;
    n = std::min<size_t>(n, 16384);

    std::vector<float> frames(n);
    std::vector<double> mono(n, 0.0);
    int first = channel >= 0 ? channel : 0;
    int last = channel >= 0 ? channel : channels - 1;
    for (int ch = first; ch <= last; ++ch) {
        readLatest(s, ch, end, n, frames.data());
        for (size_t i = 0; i < n; ++i)
            mono[i] += frames[i];
    }
    double count = static_cast<double>(last - first + 1);
    double windowSum = 0.0;
    for (size_t i = 0; i < n; ++i) {
        double w = n > 1 ? 0.5 * (1.0 - std::cos(2.0 * M_PI * static_cast<double>(i) / static_cast<double>(n - 1)))
                         : 1.0;
        windowSum += w;
        mono[i] = mono[i] / count * w;
    }

    std::vector<double> re, im;
    MeasurementFFT::forward(mono, re, im);
    size_t half = n / 2;
    std::vector<float> db(half + 1);
    double scale = 2.0 / windowSum;
    for (size_t k = 0; k <= half && k < re.size(); ++k) {
        double magnitude = scale * std::sqrt(re[k] * re[k] + im[k] * im[k]);
        if (k == 0 || k == half)
            magnitude *= 0.5;
        db[k] = static_cast<float>(20.0 * std::log10(std::max(magnitude, 1e-12)));
    }

    double ratio = std::pow(maxFreq / minFreq, 1.0 / static_cast<double>(nBins - 1));
    double sqrtRatio = std::sqrt(ratio);
    double resolution = static_cast<double>(rate) / static_cast<double>(n);
    auto clamp = [half](double v) { return static_cast<size_t>(std::min(std::max(v, 0.0), static_cast<double>(half))); };
    outSpectrum.frequencies.resize(nBins);
    outSpectrum.magnitudes.resize(nBins);
    for (size_t i = 0; i < nBins; ++i) {
        double centre = minFreq * std::pow(ratio, static_cast<double>(i));
        double lowF = i == 0 ? minFreq : centre / sqrtRatio;
        double highF = i == nBins - 1 ? maxFreq : centre * sqrtRatio;
        size_t low = clamp(std::floor(lowF / resolution));
        size_t high = clamp(std::ceil(highF / resolution));
        size_t nearest = clamp(std::round(centre / resolution));
        float value = db[nearest];
        if (low <= high) {
            value = db[low];
            for (size_t k = low + 1; k <= high; ++k)
                value = std::max(value, db[k]);
        }
        outSpectrum.frequencies[i] = static_cast<float>(centre);
        outSpectrum.magnitudes[i] = value;
    }
    outSpectrum.timestamp = QDateTime::currentDateTime();
    return true;
}
