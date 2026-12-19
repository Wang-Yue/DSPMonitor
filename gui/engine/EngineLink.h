// The app's connection to the running engine: the Linux daemon or the
// Windows APO. The engine reads its configuration from a JSON file, so
// applying a configuration means writing that file. Everything live
// (state, format, faders, levels and recent samples) goes through the
// shared control block the engine publishes (Sources/CDSPShared).

#ifndef ENGINE_LINK_H
#define ENGINE_LINK_H

#include "config/DSPConfigTypes.h" // for Fader, AudioDevice, AudioSamplesData, SpectrumData, StateUpdate, VuLevels

#include <chrono>     // for steady_clock
#include <cstdint>    // for uint32_t, uint64_t, int64_t
#include <functional> // for function
#include <stddef.h>   // for size_t
#include <string>     // for string
#include <vector>     // for vector

struct dspm_shared;

class EngineLink {
public:
    /// A log line: the app's own (`timeMs` 0, now), or the engine's, read
    /// from the block (`label` is the engine's logger, `timeMs` when it was
    /// logged, in ms since 1970).
    using LogCallback = std::function<void(const std::string& level, const std::string& label,
                                           const std::string& message, int64_t timeMs)>;

    EngineLink();
    ~EngineLink();

    EngineLink(const EngineLink&) = delete;
    EngineLink& operator=(const EngineLink&) = delete;

    /// Write `configJson` to the engine's configuration file (unless it
    /// already holds it). The engine reloads the file on its own; whether
    /// it applied it shows up later in getStatus(). Returns false only if
    /// the file cannot be written.
    bool start(const std::string& configJson, std::string& errorMessage);
    bool setConfig(const std::string& configJson, std::string& errorMessage);
    /// The engine runs as a service; the app cannot stop it.
    void stop() {}
    /// Call regularly (every few tens of milliseconds) from the UI thread:
    /// keeps the connection and the telemetry alive.
    void poll();

    void setFaderVolume(Fader fader, float db, bool instant = false);
    void setFaderMute(Fader fader, bool mute);
    float getFaderVolume(Fader fader) const;
    bool isFaderMuted(Fader fader) const;
    /// The engine sets the main fader from the device's own volume: it is
    /// read only then.
    bool isMainLinked() const;

    StateUpdate getStatus() const;
    /// Levels in dBFS over the signal since the previous call.
    VuLevels getVuLevels();

    bool getSpectrum(bool isCapture, int channel, double minFreq, double maxFreq, size_t nBins,
                     SpectrumData& outSpectrum) const;
    bool getSamples(bool isCapture, size_t nFrames, AudioSamplesData& outSamples) const;

    // What the engine runs.
    bool isConnected() const { return m_block != nullptr && m_alive; }
    /// Counts connections: changes each time an engine comes alive.
    unsigned connectionCount() const { return m_connectionCount; }
    int sampleRate() const;
    int channels() const;
    int chunkSize() const;
    std::string deviceDescription() const;
    /// The last configuration result: "" until the engine reports one.
    std::string configMessage() const;
    /// The configuration file the engine reads (the instance's default one
    /// while no engine is connected).
    std::string configPath() const;
    std::string defaultConfigPath() const;

    /// Which engine to control (see EngineInstances): "" the default one.
    /// Drops the current connection; the next poll maps the new block.
    void setInstance(const std::string& instance);
    const std::string& instance() const { return m_instance; }
    /// The devices a configuration may name (Linux): id is the name the
    /// configuration holds, name what a person reads.
    std::vector<AudioDevice> availableDevices() const;

    void setLogLevel(const std::string&) {}
    static void setLogCallback(LogCallback callback);

private:
    dspm_shared* m_block = nullptr;
    std::string m_instance;
    bool m_alive = false;
    unsigned m_connectionCount = 0;
    uint32_t m_lastEngineBeat = 0;
    std::chrono::steady_clock::time_point m_lastBeatChange;
    std::chrono::steady_clock::time_point m_lastConnectAttempt;
    /// The next engine log line to read.
    uint32_t m_logNext = 0;
    uint64_t m_levelIndex[2] = {0, 0};
    std::vector<float> m_lastPeak[2];
    std::vector<float> m_lastRms[2];

    void connect();
    void disconnect();
    std::string readText(int field) const;
    void readEngineLog();
    static void log(const std::string& level, const std::string& message);
};

#endif // ENGINE_LINK_H
