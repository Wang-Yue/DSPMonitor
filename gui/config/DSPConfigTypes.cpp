#include "config/DSPConfigTypes.h"

#include <QByteArray>    // for QByteArray
#include <QJsonArray>    // for QJsonArray
#include <QJsonDocument> // for QJsonDocument
#include <QJsonValue>    // for QJsonValueRef, QJsonValue
#include <QString>       // for QString
#include <algorithm>     // for transform
#include <cctype>        // for tolower

const std::vector<int> MONITOR_STANDARD_RATES = {5512,  8000,  11025,  16000,  22050,  32000,  44100,  48000, 64000,
                                                 88200, 96000, 176400, 192000, 352800, 384000, 705600, 768000};

std::string faderToString(Fader fader) {
    switch (fader) {
    case Fader::Main:
        return "Main";
    case Fader::Aux1:
        return "Aux1";
    case Fader::Aux2:
        return "Aux2";
    case Fader::Aux3:
        return "Aux3";
    case Fader::Aux4:
        return "Aux4";
    }
    return "Main";
}

Fader stringToFader(const std::string& str) {
    if (str == "Aux1" || str == "aux1")
        return Fader::Aux1;
    if (str == "Aux2" || str == "aux2")
        return Fader::Aux2;
    if (str == "Aux3" || str == "aux3")
        return Fader::Aux3;
    if (str == "Aux4" || str == "aux4")
        return Fader::Aux4;
    return Fader::Main;
}

std::string processingStateToString(ProcessingState state) {
    switch (state) {
    case ProcessingState::Inactive:
        return "Inactive";
    case ProcessingState::Starting:
        return "Starting";
    case ProcessingState::Running:
        return "Running";
    case ProcessingState::Paused:
        return "Paused";
    case ProcessingState::Stalled:
        return "Stalled";
    }
    return "Inactive";
}

ProcessingState uint8ToProcessingState(uint8_t rawByte) {
    switch (rawByte) {
    case 1:
        return ProcessingState::Starting;
    case 2:
        return ProcessingState::Running;
    case 3:
        return ProcessingState::Paused;
    case 4:
        return ProcessingState::Stalled;
    default:
        return ProcessingState::Inactive;
    }
}

uint8_t processingStateToUint8(ProcessingState state) {
    switch (state) {
    case ProcessingState::Inactive:
        return 0;
    case ProcessingState::Starting:
        return 1;
    case ProcessingState::Running:
        return 2;
    case ProcessingState::Paused:
        return 3;
    case ProcessingState::Stalled:
        return 4;
    }
    return 0;
}

std::string logLevelToStdString(LogLevel level) {
    switch (level) {
    case LogLevel::Off:
        return "Off";
    case LogLevel::Error:
        return "Error";
    case LogLevel::Warn:
        return "Warn";
    case LogLevel::Info:
        return "Info";
    case LogLevel::Debug:
        return "Debug";
    case LogLevel::Trace:
        return "Trace";
    }
    return "Info";
}

LogLevel stdStringToLogLevel(const std::string& str) {
    if (str == "Off" || str == "off")
        return LogLevel::Off;
    if (str == "Error" || str == "error")
        return LogLevel::Error;
    if (str == "Warn" || str == "warn")
        return LogLevel::Warn;
    if (str == "Debug" || str == "debug")
        return LogLevel::Debug;
    if (str == "Trace" || str == "trace")
        return LogLevel::Trace;
    return LogLevel::Info;
}

uint8_t logLevelToRawByte(LogLevel level) {
    switch (level) {
    case LogLevel::Off:
        return 0;
    case LogLevel::Error:
        return 1;
    case LogLevel::Warn:
        return 2;
    case LogLevel::Info:
        return 3;
    case LogLevel::Debug:
        return 4;
    case LogLevel::Trace:
        return 5;
    }
    return 3;
}

LogLevel rawByteToLogLevel(uint8_t rawByte) {
    switch (rawByte) {
    case 0:
        return LogLevel::Off;
    case 1:
        return LogLevel::Error;
    case 2:
        return LogLevel::Warn;
    case 4:
        return LogLevel::Debug;
    case 5:
        return LogLevel::Trace;
    default:
        return LogLevel::Info;
    }
}

std::string timeUnitToString(TimeUnit u) {
    switch (u) {
    case TimeUnit::ms:
        return "ms";
    case TimeUnit::us:
        return "us";
    case TimeUnit::s:
        return "s";
    case TimeUnit::samples:
        return "samples";
    }
    return "ms";
}

TimeUnit stringToTimeUnit(const std::string& str) {
    if (str == "us")
        return TimeUnit::us;
    if (str == "s")
        return TimeUnit::s;
    if (str == "samples")
        return TimeUnit::samples;
    return TimeUnit::ms;
}

double timeUnitToSamples(TimeUnit u, double val, double sampleRate) {
    switch (u) {
    case TimeUnit::ms:
        return val / 1000.0 * sampleRate;
    case TimeUnit::us:
        return val / 1000000.0 * sampleRate;
    case TimeUnit::s:
        return val * sampleRate;
    case TimeUnit::samples:
        return val;
    }
    return val / 1000.0 * sampleRate;
}

std::string delayUnitToString(DelayUnit unit) {
    switch (unit) {
    case DelayUnit::ms:
        return "ms";
    case DelayUnit::us:
        return "us";
    case DelayUnit::s:
        return "s";
    case DelayUnit::samples:
        return "samples";
    case DelayUnit::mm:
        return "mm";
    }
    return "ms";
}

DelayUnit stringToDelayUnit(const std::string& str) {
    if (str == "us")
        return DelayUnit::us;
    if (str == "s")
        return DelayUnit::s;
    if (str == "samples")
        return DelayUnit::samples;
    if (str == "mm")
        return DelayUnit::mm;
    return DelayUnit::ms;
}

double delayUnitToSamples(DelayUnit unit, double delay, double sampleRate) {
    switch (unit) {
    case DelayUnit::ms:
        return delay / 1000.0 * sampleRate;
    case DelayUnit::us:
        return delay / 1000000.0 * sampleRate;
    case DelayUnit::s:
        return delay * sampleRate;
    case DelayUnit::samples:
        return delay;
    case DelayUnit::mm:
        return delay / 1000.0 * sampleRate / 343.0;
    }
    return delay / 1000.0 * sampleRate;
}

std::string gainScaleToString(GainScale s) {
    return s == GainScale::linear ? "linear" : "dB";
}

GainScale stringToGainScale(const std::string& str) {
    return str == "linear" ? GainScale::linear : GainScale::dB;
}

std::string filterTypeToString(FilterType t) {
    switch (t) {
    case FilterType::Gain:
        return "Gain";
    case FilterType::Volume:
        return "Volume";
    case FilterType::Loudness:
        return "Loudness";
    case FilterType::Biquad:
        return "Biquad";
    case FilterType::Conv:
        return "Conv";
    case FilterType::Delay:
        return "Delay";
    case FilterType::BiquadCombo:
        return "BiquadCombo";
    }
    return "Gain";
}

FilterType stringToFilterType(const std::string& str) {
    if (str == "Volume")
        return FilterType::Volume;
    if (str == "Loudness")
        return FilterType::Loudness;
    if (str == "Biquad")
        return FilterType::Biquad;
    if (str == "Conv")
        return FilterType::Conv;
    if (str == "Delay")
        return FilterType::Delay;
    if (str == "BiquadCombo")
        return FilterType::BiquadCombo;
    return FilterType::Gain;
}

std::string biquadComboTypeToString(BiquadComboType t) {
    switch (t) {
    case BiquadComboType::ButterworthHighpass:
        return "ButterworthHighpass";
    case BiquadComboType::ButterworthLowpass:
        return "ButterworthLowpass";
    case BiquadComboType::LinkwitzRileyHighpass:
        return "LinkwitzRileyHighpass";
    case BiquadComboType::LinkwitzRileyLowpass:
        return "LinkwitzRileyLowpass";
    case BiquadComboType::Tilt:
        return "Tilt";
    case BiquadComboType::NPointPeq:
        return "NPointPeq";
    case BiquadComboType::GraphicEqualizer:
        return "GraphicEqualizer";
    }
    return "ButterworthLowpass";
}

BiquadComboType stringToBiquadComboType(const std::string& str) {
    if (str == "ButterworthHighpass")
        return BiquadComboType::ButterworthHighpass;
    if (str == "ButterworthLowpass")
        return BiquadComboType::ButterworthLowpass;
    if (str == "LinkwitzRileyHighpass")
        return BiquadComboType::LinkwitzRileyHighpass;
    if (str == "LinkwitzRileyLowpass")
        return BiquadComboType::LinkwitzRileyLowpass;
    if (str == "Tilt")
        return BiquadComboType::Tilt;
    if (str == "NPointPeq")
        return BiquadComboType::NPointPeq;
    if (str == "GraphicEqualizer")
        return BiquadComboType::GraphicEqualizer;
    return BiquadComboType::ButterworthLowpass;
}

DeviceSettings DeviceSettings::fromJson(const QJsonObject& json) {
    DeviceSettings d;
    if (json.contains("name") && json["name"].isString() && !json["name"].toString().isEmpty())
        d.name = json["name"].toString().toStdString();
    if (json.contains("chunksize") && json["chunksize"].isDouble())
        d.chunksize = json["chunksize"].toInt(defaultChunkSize);
    if (json.contains("silence_threshold"))
        d.silenceThreshold = json["silence_threshold"].toDouble();
    if (json.contains("silence_timeout"))
        d.silenceTimeout = json["silence_timeout"].toDouble();
    d.followSystemVolume = json["follow_system_volume"].toBool(false);
    return d;
}

QJsonObject DeviceSettings::toJson() const {
    QJsonObject obj;
    if (name.has_value() && !name->empty())
        obj["name"] = QString::fromStdString(*name);
    if (chunksize.has_value())
        obj["chunksize"] = *chunksize;
    if (silenceThreshold.has_value())
        obj["silence_threshold"] = *silenceThreshold;
    if (silenceTimeout.has_value())
        obj["silence_timeout"] = *silenceTimeout;
    if (followSystemVolume)
        obj["follow_system_volume"] = true;
    return obj;
}

GainParameters GainParameters::fromJson(const QJsonObject& json) {
    GainParameters p;
    if (json.contains("gain"))
        p.gain = json["gain"].toDouble();
    if (json.contains("scale"))
        p.scale = stringToGainScale(json["scale"].toString().toStdString());
    if (json.contains("inverted"))
        p.inverted = json["inverted"].toBool();
    if (json.contains("mute"))
        p.mute = json["mute"].toBool();
    return p;
}

QJsonObject GainParameters::toJson() const {
    QJsonObject obj;
    obj["gain"] = gain.value_or(0.0);
    if (scale.has_value())
        obj["scale"] = QString::fromStdString(gainScaleToString(scale.value()));
    if (inverted.has_value())
        obj["inverted"] = inverted.value();
    if (mute.has_value())
        obj["mute"] = mute.value();
    return obj;
}

LoudnessParameters LoudnessParameters::fromJson(const QJsonObject& json) {
    LoudnessParameters p;
    if (json.contains("reference_level"))
        p.referenceLevel = json["reference_level"].toDouble();
    if (json.contains("high_boost"))
        p.highBoost = json["high_boost"].toDouble();
    if (json.contains("low_boost"))
        p.lowBoost = json["low_boost"].toDouble();
    if (json.contains("attenuate_mid"))
        p.attenuateMid = json["attenuate_mid"].toBool();
    if (json.contains("fader")) {
        if (json["fader"].isDouble())
            p.fader = static_cast<Fader>(json["fader"].toInt());
        else
            p.fader = stringToFader(json["fader"].toString().toStdString());
    }
    return p;
}

QJsonObject LoudnessParameters::toJson() const {
    QJsonObject obj;
    obj["reference_level"] = referenceLevel.value_or(0.0);
    if (highBoost.has_value())
        obj["high_boost"] = highBoost.value();
    if (lowBoost.has_value())
        obj["low_boost"] = lowBoost.value();
    if (attenuateMid.has_value())
        obj["attenuate_mid"] = attenuateMid.value();
    if (fader.has_value())
        obj["fader"] = QString::fromStdString(faderToString(fader.value()));
    return obj;
}

ConvParameters ConvParameters::fromJson(const QJsonObject& json) {
    ConvParameters p;
    std::string typeStr = json["type"].toString().toStdString();
    if (typeStr == "Values")
        p.type = ConvType::Values;
    else if (typeStr == "Wav")
        p.type = ConvType::Wav;
    else if (typeStr == "Dummy")
        p.type = ConvType::Dummy;
    else
        p.type = ConvType::Raw;

    if (json.contains("values")) {
        QJsonArray arr = json["values"].toArray();
        for (const auto& v : arr)
            p.values.push_back(v.toDouble());
    }
    if (json.contains("filename"))
        p.filename = json["filename"].toString().toStdString();
    if (json.contains("format"))
        p.format = json["format"].toString().toStdString();
    if (json.contains("channel"))
        p.channel = json["channel"].toInt();
    if (json.contains("length"))
        p.length = json["length"].toInt();
    if (json.contains("skip_bytes_lines"))
        p.skipBytesLines = json["skip_bytes_lines"].toInt();
    if (json.contains("read_bytes_lines"))
        p.readBytesLines = json["read_bytes_lines"].toInt();
    return p;
}

QJsonObject ConvParameters::toJson() const {
    QJsonObject obj;
    std::string typeStr = "Raw";
    switch (type) {
    case ConvType::Values:
        typeStr = "Values";
        break;
    case ConvType::Wav:
        typeStr = "Wav";
        break;
    case ConvType::Raw:
        typeStr = "Raw";
        break;
    case ConvType::Dummy:
        typeStr = "Dummy";
        break;
    }
    obj["type"] = QString::fromStdString(typeStr);
    switch (type) {
    case ConvType::Values:
        if (!values.empty()) {
            QJsonArray arr;
            for (double v : values)
                arr.append(v);
            obj["values"] = arr;
        }
        break;
    case ConvType::Wav:
        if (!filename.empty())
            obj["filename"] = QString::fromStdString(filename);
        if (channel.has_value())
            obj["channel"] = channel.value();
        break;
    case ConvType::Raw:
        if (!filename.empty())
            obj["filename"] = QString::fromStdString(filename);
        if (!format.empty())
            obj["format"] = QString::fromStdString(format);
        if (skipBytesLines.has_value())
            obj["skip_bytes_lines"] = skipBytesLines.value();
        if (readBytesLines.has_value())
            obj["read_bytes_lines"] = readBytesLines.value();
        break;
    case ConvType::Dummy:
        if (length.has_value())
            obj["length"] = length.value();
        break;
    }
    return obj;
}

DelayParameters DelayParameters::fromJson(const QJsonObject& json) {
    DelayParameters p;
    if (json.contains("delay"))
        p.delay = json["delay"].toDouble();
    if (json.contains("delay_unit")) {
        p.delayUnit = stringToDelayUnit(json["delay_unit"].toString().toStdString());
        p.unit = p.delayUnit;
    } else if (json.contains("unit")) {
        p.delayUnit = stringToDelayUnit(json["unit"].toString().toStdString());
        p.unit = p.delayUnit;
    }
    if (json.contains("subsample"))
        p.subsample = json["subsample"].toBool();
    return p;
}

QJsonObject DelayParameters::toJson() const {
    QJsonObject obj;
    obj["delay"] = delay;
    obj["delay_unit"] = QString::fromStdString(delayUnitToString(delayUnit));
    if (subsample.has_value())
        obj["subsample"] = subsample.value();
    return obj;
}

PeqBand PeqBand::fromJson(const QJsonObject& json) {
    PeqBand b;
    if (json.contains("freq"))
        b.freq = json["freq"].toDouble();
    if (json.contains("q"))
        b.q = json["q"].toDouble();
    if (json.contains("gain"))
        b.gain = json["gain"].toDouble();
    return b;
}

QJsonObject PeqBand::toJson() const {
    QJsonObject obj;
    obj["freq"] = freq;
    obj["q"] = q;
    obj["gain"] = gain;
    return obj;
}

BiquadComboParameters BiquadComboParameters::fromJson(const QJsonObject& json) {
    BiquadComboParameters p;
    if (json.contains("type"))
        p.type = stringToBiquadComboType(json["type"].toString().toStdString());
    if (json.contains("freq"))
        p.freq = json["freq"].toDouble();
    if (json.contains("order"))
        p.order = json["order"].toInt();
    if (json.contains("gain"))
        p.gain = json["gain"].toDouble();
    if (json.contains("bands")) {
        QJsonArray arr = json["bands"].toArray();
        for (const auto& v : arr) {
            if (v.isObject())
                p.bands.push_back(PeqBand::fromJson(v.toObject()));
        }
    }
    if (json.contains("freq_min"))
        p.freqMin = json["freq_min"].toDouble();
    if (json.contains("freq_max"))
        p.freqMax = json["freq_max"].toDouble();
    if (json.contains("gains")) {
        QJsonArray arr = json["gains"].toArray();
        for (const auto& v : arr)
            p.gains.push_back(v.toDouble());
    }
    return p;
}

QJsonObject BiquadComboParameters::toJson() const {
    QJsonObject obj;
    obj["type"] = QString::fromStdString(biquadComboTypeToString(type));
    switch (type) {
    case BiquadComboType::ButterworthHighpass:
    case BiquadComboType::ButterworthLowpass:
    case BiquadComboType::LinkwitzRileyHighpass:
    case BiquadComboType::LinkwitzRileyLowpass:
        if (freq.has_value())
            obj["freq"] = freq.value();
        if (order.has_value())
            obj["order"] = order.value();
        break;
    case BiquadComboType::Tilt:
        obj["gain"] = gain.value_or(0.0);
        break;
    case BiquadComboType::NPointPeq: {
        QJsonArray arr;
        for (const auto& b : bands)
            arr.append(b.toJson());
        obj["bands"] = arr;
        break;
    }
    case BiquadComboType::GraphicEqualizer:
        if (freqMin.has_value())
            obj["freq_min"] = freqMin.value();
        if (freqMax.has_value())
            obj["freq_max"] = freqMax.value();
        {
            QJsonArray arr;
            for (double g : gains)
                arr.append(g);
            obj["gains"] = arr;
        }
        break;
    }
    return obj;
}

VolumeParameters VolumeParameters::fromJson(const QJsonObject& json) {
    VolumeParameters p;
    if (json.contains("ramp_time"))
        p.rampTime = json["ramp_time"].toDouble();
    if (json.contains("limit"))
        p.limit = json["limit"].toDouble();
    if (json.contains("fader")) {
        if (json["fader"].isDouble())
            p.fader = static_cast<Fader>(json["fader"].toInt());
        else
            p.fader = stringToFader(json["fader"].toString().toStdString());
    }
    return p;
}

QJsonObject VolumeParameters::toJson() const {
    QJsonObject obj;
    if (rampTime.has_value())
        obj["ramp_time"] = rampTime.value();
    if (limit.has_value())
        obj["limit"] = limit.value();
    obj["fader"] = QString::fromStdString(faderToString(fader.value_or(Fader::Aux1)));
    return obj;
}

FilterConfig FilterConfig::fromJson(const QJsonObject& json) {
    FilterConfig f;
    f.type = stringToFilterType(json["type"].toString().toStdString());
    QJsonObject pObj = json["parameters"].toObject();
    switch (f.type) {
    case FilterType::Gain:
        f.gainParams = GainParameters::fromJson(pObj);
        break;
    case FilterType::Volume:
        f.volumeParams = VolumeParameters::fromJson(pObj);
        break;
    case FilterType::Loudness:
        f.loudnessParams = LoudnessParameters::fromJson(pObj);
        break;
    case FilterType::Biquad:
        f.biquadParams = BiquadParameters::fromJson(pObj);
        break;
    case FilterType::Conv:
        f.convParams = ConvParameters::fromJson(pObj);
        break;
    case FilterType::Delay:
        f.delayParams = DelayParameters::fromJson(pObj);
        break;
    case FilterType::BiquadCombo:
        f.comboParams = BiquadComboParameters::fromJson(pObj);
        break;
    }
    return f;
}

QJsonObject FilterConfig::toJson() const {
    QJsonObject obj;
    obj["type"] = QString::fromStdString(filterTypeToString(type));
    QJsonObject pObj;
    switch (type) {
    case FilterType::Gain:
        pObj = gainParams.toJson();
        break;
    case FilterType::Volume:
        pObj = volumeParams.toJson();
        break;
    case FilterType::Loudness:
        pObj = loudnessParams.toJson();
        break;
    case FilterType::Biquad:
        pObj = biquadParams.toJson();
        break;
    case FilterType::Conv:
        pObj = convParams.toJson();
        break;
    case FilterType::Delay:
        pObj = delayParams.toJson();
        break;
    case FilterType::BiquadCombo:
        pObj = comboParams.toJson();
        break;
    }
    obj["parameters"] = pObj;
    return obj;
}

MixerSource MixerSource::fromJson(const QJsonObject& json) {
    MixerSource s;
    if (json.contains("channel"))
        s.channel = json["channel"].toInt();
    if (json.contains("gain"))
        s.gain = json["gain"].toDouble();
    if (json.contains("inverted"))
        s.inverted = json["inverted"].toBool();
    if (json.contains("mute"))
        s.mute = json["mute"].toBool();
    if (json.contains("scale"))
        s.scale = stringToGainScale(json["scale"].toString().toStdString());
    return s;
}

QJsonObject MixerSource::toJson() const {
    QJsonObject obj;
    obj["channel"] = channel;
    if (gain.has_value())
        obj["gain"] = gain.value();
    if (inverted.has_value())
        obj["inverted"] = inverted.value();
    if (mute.has_value())
        obj["mute"] = mute.value();
    if (scale.has_value())
        obj["scale"] = QString::fromStdString(gainScaleToString(scale.value()));
    return obj;
}

MixerMapping MixerMapping::fromJson(const QJsonObject& json) {
    MixerMapping m;
    if (json.contains("dest"))
        m.dest = json["dest"].toInt();
    if (json.contains("sources")) {
        QJsonArray arr = json["sources"].toArray();
        for (const auto& val : arr)
            m.sources.push_back(MixerSource::fromJson(val.toObject()));
    }
    if (json.contains("mute"))
        m.mute = json["mute"].toBool();
    return m;
}

QJsonObject MixerMapping::toJson() const {
    QJsonObject obj;
    obj["dest"] = dest;
    QJsonArray srcArr;
    for (const auto& s : sources)
        srcArr.append(s.toJson());
    obj["sources"] = srcArr;
    if (mute.has_value())
        obj["mute"] = mute.value();
    return obj;
}

MixerConfig MixerConfig::fromJson(const QJsonObject& json) {
    MixerConfig mc;
    if (json.contains("channels")) {
        QJsonObject chObj = json["channels"].toObject();
        if (chObj.contains("in"))
            mc.channelsIn = chObj["in"].toInt();
        if (chObj.contains("out"))
            mc.channelsOut = chObj["out"].toInt();
    } else {
        if (json.contains("channels_in"))
            mc.channelsIn = json["channels_in"].toInt();
        if (json.contains("channels_out"))
            mc.channelsOut = json["channels_out"].toInt();
    }
    if (json.contains("mapping")) {
        QJsonArray arr = json["mapping"].toArray();
        for (const auto& val : arr)
            mc.mapping.push_back(MixerMapping::fromJson(val.toObject()));
    }
    if (json.contains("description"))
        mc.description = json["description"].toString().toStdString();
    if (json.contains("labels")) {
        QJsonArray arr = json["labels"].toArray();
        for (const auto& val : arr) {
            if (val.isNull())
                mc.labels.push_back("");
            else
                mc.labels.push_back(val.toString().toStdString());
        }
    }
    return mc;
}

QJsonObject MixerConfig::toJson() const {
    QJsonObject obj;
    QJsonObject chObj;
    chObj["in"] = channelsIn;
    chObj["out"] = channelsOut;
    obj["channels"] = chObj;

    QJsonArray mapArr;
    for (const auto& m : mapping)
        mapArr.append(m.toJson());
    obj["mapping"] = mapArr;

    if (description.has_value() && !description.value().empty()) {
        obj["description"] = QString::fromStdString(description.value());
    }
    if (!labels.empty()) {
        QJsonArray arr;
        for (const auto& l : labels)
            arr.append(QString::fromStdString(l));
        obj["labels"] = arr;
    }
    return obj;
}

PipelineStep PipelineStep::fromJson(const QJsonObject& json) {
    PipelineStep step;
    std::string typeStr = json["type"].toString().toStdString();
    if (typeStr == "Mixer")
        step.type = PipelineStepType::Mixer;
    else
        step.type = PipelineStepType::Filter;

    if (json.contains("channel"))
        step.channel = json["channel"].toInt();
    if (json.contains("channels")) {
        QJsonArray arr = json["channels"].toArray();
        for (const auto& val : arr)
            step.channels.push_back(val.toInt());
    }
    if (json.contains("name"))
        step.name = json["name"].toString().toStdString();
    if (json.contains("names")) {
        QJsonArray arr = json["names"].toArray();
        for (const auto& val : arr)
            step.names.push_back(val.toString().toStdString());
    }
    if (json.contains("bypassed"))
        step.bypassed = json["bypassed"].toBool();
    return step;
}

QJsonObject PipelineStep::toJson() const {
    QJsonObject obj;
    if (bypassed.has_value())
        obj["bypassed"] = bypassed.value();

    switch (type) {
    case PipelineStepType::Filter: {
        obj["type"] = "Filter";
        QJsonArray chArr;
        if (!channels.empty()) {
            for (int c : channels)
                chArr.append(c);
        } else if (channel.has_value()) {
            chArr.append(channel.value());
        }
        if (!chArr.isEmpty())
            obj["channels"] = chArr;

        QJsonArray nameArr;
        if (!names.empty()) {
            for (const auto& n : names)
                nameArr.append(QString::fromStdString(n));
        } else if (name.has_value()) {
            nameArr.append(QString::fromStdString(name.value()));
        }
        obj["names"] = nameArr;
        break;
    }
    case PipelineStepType::Mixer: {
        obj["type"] = "Mixer";
        if (name.has_value())
            obj["name"] = QString::fromStdString(name.value());
        else if (!names.empty())
            obj["name"] = QString::fromStdString(names.front());
        break;
    }
    }
    return obj;
}

DSPConfiguration DSPConfiguration::fromJsonObject(const QJsonObject& json) {
    DSPConfiguration config;
    if (json.contains("device"))
        config.device = DeviceSettings::fromJson(json["device"].toObject());

    if (json.contains("filters")) {
        QJsonObject fObj = json["filters"].toObject();
        for (auto it = fObj.begin(); it != fObj.end(); ++it) {
            config.filters[it.key().toStdString()] = FilterConfig::fromJson(it.value().toObject());
        }
    }

    if (json.contains("mixers")) {
        QJsonObject mObj = json["mixers"].toObject();
        for (auto it = mObj.begin(); it != mObj.end(); ++it) {
            config.mixers[it.key().toStdString()] = MixerConfig::fromJson(it.value().toObject());
        }
    }

    if (json.contains("pipeline")) {
        QJsonArray pipeArr = json["pipeline"].toArray();
        for (const auto& val : pipeArr) {
            config.pipeline.push_back(PipelineStep::fromJson(val.toObject()));
        }
    }
    return config;
}

DSPConfiguration DSPConfiguration::fromJsonString(const std::string& jsonStr) {
    QJsonDocument doc = QJsonDocument::fromJson(QByteArray::fromStdString(jsonStr));
    return fromJsonObject(doc.object());
}

QJsonObject DSPConfiguration::toJsonObject() const {
    QJsonObject root;
    root["device"] = device.toJson();

    if (!filters.empty()) {
        QJsonObject fObj;
        for (const auto& [k, v] : filters) {
            fObj[QString::fromStdString(k)] = v.toJson();
        }
        root["filters"] = fObj;
    }

    if (!mixers.empty()) {
        QJsonObject mObj;
        for (const auto& [k, v] : mixers) {
            mObj[QString::fromStdString(k)] = v.toJson();
        }
        root["mixers"] = mObj;
    }

    if (!pipeline.empty()) {
        QJsonArray pipeArr;
        for (const auto& step : pipeline) {
            pipeArr.append(step.toJson());
        }
        root["pipeline"] = pipeArr;
    }

    return root;
}

std::string DSPConfiguration::toJsonString() const {
    QJsonDocument doc(toJsonObject());
    return doc.toJson(QJsonDocument::Compact).toStdString();
}
