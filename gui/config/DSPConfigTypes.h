#ifndef DSP_CONFIG_TYPES_H
#define DSP_CONFIG_TYPES_H

#include "config/BiquadCoefficients.h" // for BiquadParameters

#include <QDateTime>   // for QDateTime, operator==
#include <QJsonObject> // for QJsonObject
#include <map>         // for map, operator==
#include <optional>    // for optional, operator==, nullopt, nullopt_t
#include <stdint.h>    // for uint8_t
#include <string>      // for basic_string, string, operator==
#include <utility>     // for move
#include <vector>      // for vector, operator==

enum class Fader { Main = 0, Aux1 = 1, Aux2 = 2, Aux3 = 3, Aux4 = 4 };

extern const std::vector<int> MONITOR_STANDARD_RATES;

std::string faderToString(Fader fader);
Fader stringToFader(const std::string& str);

enum class ProcessingState { Inactive, Starting, Running, Paused, Stalled };

#include "models/LogManager.h" // for LogLevel

std::string processingStateToString(ProcessingState state);
ProcessingState uint8ToProcessingState(uint8_t rawByte);
uint8_t processingStateToUint8(ProcessingState state);

std::string logLevelToStdString(LogLevel level);
LogLevel stdStringToLogLevel(const std::string& str);
uint8_t logLevelToRawByte(LogLevel level);
LogLevel rawByteToLogLevel(uint8_t rawByte);

enum class AudioBackendErrorType {
    ConfigParse,
    CommandSend,
    InvalidSamplerate,
    SpectrumCompute,
    EngineNotRunning,
    BufferEmpty
};

struct AudioBackendError {
    AudioBackendErrorType type = AudioBackendErrorType::EngineNotRunning;
    std::string message;
};

enum class StopReasonType {
    None,
    Done,
    CaptureError,
    PlaybackError,
    CaptureFormatChange,
    PlaybackFormatChange,
    UnknownError
};

struct ProcessingStopReason {
    StopReasonType type = StopReasonType::None;
    std::string message;
    int formatChangeRate = 0;

    bool operator==(const ProcessingStopReason& other) const {
        return type == other.type && message == other.message && formatChangeRate == other.formatChangeRate;
    }
    bool operator!=(const ProcessingStopReason& other) const { return !(*this == other); }
};

struct StateUpdate {
    ProcessingState state = ProcessingState::Inactive;
    ProcessingStopReason stopReason;

    bool operator==(const StateUpdate& other) const { return state == other.state && stopReason == other.stopReason; }
    bool operator!=(const StateUpdate& other) const { return !(*this == other); }
};

struct AudioDevice {
    std::string id;
    std::string name;

    bool operator==(const AudioDevice& other) const { return id == other.id && name == other.name; }
    bool operator!=(const AudioDevice& other) const { return !(*this == other); }
};

struct VuLevels {
    std::vector<float> playback_rms;
    std::vector<float> playback_peak;
    std::vector<float> capture_rms;
    std::vector<float> capture_peak;

    bool operator==(const VuLevels& other) const {
        return playback_rms == other.playback_rms && playback_peak == other.playback_peak &&
               capture_rms == other.capture_rms && capture_peak == other.capture_peak;
    }
    bool operator!=(const VuLevels& other) const { return !(*this == other); }
};

struct SpectrumData {
    std::vector<float> frequencies;
    std::vector<float> magnitudes;
    QDateTime timestamp = QDateTime::currentDateTime();

    bool operator==(const SpectrumData& other) const {
        return frequencies == other.frequencies && magnitudes == other.magnitudes && timestamp == other.timestamp;
    }
    bool operator!=(const SpectrumData& other) const { return !(*this == other); }
};

using Spectrum = SpectrumData;

struct AudioSamplesData {
    std::vector<std::vector<float>> channels;

    const std::vector<float>& left() const {
        static const std::vector<float> empty;
        return !channels.empty() ? channels[0] : empty;
    }

    const std::vector<float>& right() const {
        static const std::vector<float> empty;
        return channels.size() > 1 ? channels[1] : left();
    }

    bool operator==(const AudioSamplesData& other) const { return channels == other.channels; }
    bool operator!=(const AudioSamplesData& other) const { return !(*this == other); }
};

using AudioSamples = AudioSamplesData;

enum class TimeUnit { ms, us, s, samples };
std::string timeUnitToString(TimeUnit u);
TimeUnit stringToTimeUnit(const std::string& str);
double timeUnitToSamples(TimeUnit u, double val, double sampleRate);

enum class DelayUnit { ms, us, s, samples, mm };
std::string delayUnitToString(DelayUnit unit);
DelayUnit stringToDelayUnit(const std::string& str);
double delayUnitToSamples(DelayUnit unit, double delay, double sampleRate);

enum class GainScale { dB, linear };
std::string gainScaleToString(GainScale s);
GainScale stringToGainScale(const std::string& str);

enum class ConfigErrorType { ParseError, ValidationError, InvalidFilter, InvalidMixer, InvalidPipeline };

struct ConfigError {
    ConfigErrorType type = ConfigErrorType::ValidationError;
    std::string message;

    bool operator==(const ConfigError& other) const { return type == other.type && message == other.message; }
    bool operator!=(const ConfigError& other) const { return !(*this == other); }
};

/// The `device` section: which device the engine processes and how. The
/// sample rate and channel count come from the device itself.
struct DeviceSettings {
    static constexpr int defaultChunkSize = 1024;
    /// The device to process (Linux: a sink's node name); unset follows the
    /// default device.
    std::optional<std::string> name;
    /// Frames per processing chunk. Unset on Windows, where the audio
    /// engine decides.
    std::optional<int> chunksize;
    /// Pause processing after `silenceTimeout` seconds below this level (dB).
    std::optional<double> silenceThreshold;
    std::optional<double> silenceTimeout;
    /// The main fader follows the device's own volume, read only.
    bool followSystemVolume = false;

    QJsonObject toJson() const;
    static DeviceSettings fromJson(const QJsonObject& json);

    bool operator==(const DeviceSettings& o) const {
        return name == o.name && chunksize == o.chunksize && silenceThreshold == o.silenceThreshold &&
               silenceTimeout == o.silenceTimeout && followSystemVolume == o.followSystemVolume;
    }
    bool operator!=(const DeviceSettings& o) const { return !(*this == o); }
};

enum class FilterType {
    Gain,
    Volume,
    Loudness,
    Biquad,
    Conv,
    Delay,
    BiquadCombo
};
std::string filterTypeToString(FilterType t);
FilterType stringToFilterType(const std::string& str);

struct GainParameters {
    std::optional<double> gain;
    std::optional<GainScale> scale;
    std::optional<bool> inverted;
    std::optional<bool> mute;
    QJsonObject toJson() const;
    static GainParameters fromJson(const QJsonObject& json);

    bool operator==(const GainParameters& o) const {
        return gain == o.gain && scale == o.scale && inverted == o.inverted && mute == o.mute;
    }
    bool operator!=(const GainParameters& o) const { return !(*this == o); }
};

struct LoudnessParameters {
    std::optional<double> referenceLevel;
    std::optional<double> highBoost;
    std::optional<double> lowBoost;
    std::optional<bool> attenuateMid;
    std::optional<Fader> fader;
    QJsonObject toJson() const;
    static LoudnessParameters fromJson(const QJsonObject& json);

    bool operator==(const LoudnessParameters& o) const {
        return referenceLevel == o.referenceLevel && highBoost == o.highBoost && lowBoost == o.lowBoost &&
               attenuateMid == o.attenuateMid && fader == o.fader;
    }
    bool operator!=(const LoudnessParameters& o) const { return !(*this == o); }
};

enum class ConvType { Values, Wav, Raw, Dummy };

struct ConvParameters {
    ConvType type = ConvType::Raw;
    std::vector<double> values;
    std::string filename;
    std::string format;
    std::optional<int> channel;
    std::optional<int> length;
    std::optional<int> skipBytesLines;
    std::optional<int> readBytesLines;
    QJsonObject toJson() const;
    static ConvParameters fromJson(const QJsonObject& json);

    bool operator==(const ConvParameters& o) const {
        return type == o.type && values == o.values && filename == o.filename && format == o.format &&
               channel == o.channel && length == o.length && skipBytesLines == o.skipBytesLines &&
               readBytesLines == o.readBytesLines;
    }
    bool operator!=(const ConvParameters& o) const { return !(*this == o); }
};

struct DelayParameters {
    double delay = 0.0;
    DelayUnit delayUnit = DelayUnit::ms;
    std::optional<DelayUnit> unit;
    std::optional<bool> subsample;
    QJsonObject toJson() const;
    static DelayParameters fromJson(const QJsonObject& json);

    bool operator==(const DelayParameters& o) const {
        return delay == o.delay && (delayUnit == o.delayUnit || unit == o.unit) && subsample == o.subsample;
    }
    bool operator!=(const DelayParameters& o) const { return !(*this == o); }
};

struct PeqBand {
    double freq = 1000.0;
    double q = 1.0;
    double gain = 0.0;
    QJsonObject toJson() const;
    static PeqBand fromJson(const QJsonObject& json);

    bool operator==(const PeqBand& o) const { return freq == o.freq && q == o.q && gain == o.gain; }
    bool operator!=(const PeqBand& o) const { return !(*this == o); }
};

enum class BiquadComboType {
    ButterworthHighpass,
    ButterworthLowpass,
    LinkwitzRileyHighpass,
    LinkwitzRileyLowpass,
    Tilt,
    NPointPeq,
    GraphicEqualizer
};
std::string biquadComboTypeToString(BiquadComboType t);
BiquadComboType stringToBiquadComboType(const std::string& str);

struct BiquadComboParameters {
    BiquadComboType type = BiquadComboType::ButterworthLowpass;
    std::optional<double> freq;
    std::optional<int> order;
    std::optional<double> gain;
    std::vector<PeqBand> bands;
    std::optional<double> freqMin, freqMax;
    std::vector<double> gains;
    QJsonObject toJson() const;
    static BiquadComboParameters fromJson(const QJsonObject& json);

    bool operator==(const BiquadComboParameters& o) const {
        return type == o.type && freq == o.freq && order == o.order && gain == o.gain && bands == o.bands &&
               freqMin == o.freqMin && freqMax == o.freqMax && gains == o.gains;
    }
    bool operator!=(const BiquadComboParameters& o) const { return !(*this == o); }
};

struct VolumeParameters {
    std::optional<double> rampTime;
    std::optional<double> limit;
    std::optional<Fader> fader;
    QJsonObject toJson() const;
    static VolumeParameters fromJson(const QJsonObject& json);

    bool operator==(const VolumeParameters& o) const {
        return rampTime == o.rampTime && limit == o.limit && fader == o.fader;
    }
    bool operator!=(const VolumeParameters& o) const { return !(*this == o); }
};

struct FilterConfig {
    FilterType type = FilterType::Gain;
    GainParameters gainParams;
    VolumeParameters volumeParams;
    LoudnessParameters loudnessParams;
    BiquadParameters biquadParams;
    ConvParameters convParams;
    DelayParameters delayParams;
    BiquadComboParameters comboParams;

    QJsonObject toJson() const;
    static FilterConfig fromJson(const QJsonObject& json);

    bool operator==(const FilterConfig& o) const {
        return type == o.type && gainParams == o.gainParams && volumeParams == o.volumeParams &&
               loudnessParams == o.loudnessParams && biquadParams == o.biquadParams && convParams == o.convParams &&
               delayParams == o.delayParams && comboParams == o.comboParams;
    }
    bool operator!=(const FilterConfig& o) const { return !(*this == o); }
};

struct MixerSource {
    int channel = 0;
    std::optional<double> gain;
    std::optional<bool> inverted;
    std::optional<bool> mute;
    std::optional<GainScale> scale;

    MixerSource() = default;
    MixerSource(int ch, std::optional<double> g = std::nullopt, std::optional<bool> inv = std::nullopt,
                std::optional<bool> m = std::nullopt, std::optional<GainScale> sc = std::nullopt)
        : channel(ch), gain(g), inverted(inv), mute(m), scale(sc) {}

    double gainValue() const { return gain.value_or(0.0); }
    QJsonObject toJson() const;
    static MixerSource fromJson(const QJsonObject& json);

    bool operator==(const MixerSource& o) const {
        return channel == o.channel && gain == o.gain && inverted == o.inverted && mute == o.mute && scale == o.scale;
    }
    bool operator!=(const MixerSource& o) const { return !(*this == o); }
};

struct MixerMapping {
    int dest = 0;
    std::vector<MixerSource> sources;
    std::optional<bool> mute;

    MixerMapping() = default;
    MixerMapping(int d, std::vector<MixerSource> src = {}, std::optional<bool> m = std::nullopt)
        : dest(d), sources(std::move(src)), mute(m) {}

    QJsonObject toJson() const;
    static MixerMapping fromJson(const QJsonObject& json);

    bool operator==(const MixerMapping& o) const { return dest == o.dest && sources == o.sources && mute == o.mute; }
    bool operator!=(const MixerMapping& o) const { return !(*this == o); }
};

struct MixerConfig {
    int channelsIn = 2;
    int channelsOut = 2;
    std::vector<MixerMapping> mapping;
    std::optional<std::string> description;
    std::vector<std::string> labels;
    QJsonObject toJson() const;
    static MixerConfig fromJson(const QJsonObject& json);

    bool operator==(const MixerConfig& o) const {
        return channelsIn == o.channelsIn && channelsOut == o.channelsOut && mapping == o.mapping &&
               description == o.description && labels == o.labels;
    }
    bool operator!=(const MixerConfig& o) const { return !(*this == o); }
};

enum class PipelineStepType { Filter, Mixer };

struct PipelineStep {
    PipelineStepType type = PipelineStepType::Filter;
    std::optional<int> channel;
    std::vector<int> channels;
    std::optional<std::string> name;
    std::vector<std::string> names;
    std::optional<bool> bypassed;

    QJsonObject toJson() const;
    static PipelineStep fromJson(const QJsonObject& json);

    bool operator==(const PipelineStep& o) const {
        return type == o.type && channel == o.channel && channels == o.channels && name == o.name && names == o.names &&
               bypassed == o.bypassed;
    }
    bool operator!=(const PipelineStep& o) const { return !(*this == o); }
};

struct DSPConfiguration {
    DeviceSettings device;
    std::map<std::string, FilterConfig> filters;
    std::map<std::string, MixerConfig> mixers;
    std::vector<PipelineStep> pipeline;

    std::string toJsonString() const;
    QJsonObject toJsonObject() const;
    static DSPConfiguration fromJsonObject(const QJsonObject& json);
    static DSPConfiguration fromJsonString(const std::string& jsonStr);

    bool operator==(const DSPConfiguration& o) const {
        return device == o.device && filters == o.filters && mixers == o.mixers && pipeline == o.pipeline;
    }
    bool operator!=(const DSPConfiguration& o) const { return !(*this == o); }
};

#endif // DSP_CONFIG_TYPES_H
