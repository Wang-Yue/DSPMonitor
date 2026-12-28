#include "models/PipelineStage.h"

#include "config/BiquadCoefficients.h" // for BiquadParameters, BiquadType, stringToBiquadType

#include <QJsonArray>       // for QJsonArray
#include <QJsonValue>       // for QJsonValue, QJsonValueRef
#include <QString>          // for QString, QAnyStringView::QAnyStringView, operator==
#include <algorithm>        // for max, min, sort, unique, find_if, transform
#include <cctype>           // for tolower
#include <cmath>            // for log10, pow
#include <cstdlib>          // for abs, size_t
#include <initializer_list> // for initializer_list

std::string stageCategoryToString(StageCategory cat) {
    switch (cat) {
    case StageCategory::Filters:
        return "Filters";
    case StageCategory::Mixer:
        return "Mixer";
    case StageCategory::Others:
        return "Others";
    }
    return "Filters";
}

std::string stageTypeToString(StageType type) {
    switch (type) {
    case StageType::Balance:
        return "Balance";
    case StageType::Width:
        return "Width";
    case StageType::MSProc:
        return "M/S Proc";
    case StageType::PhaseInvert:
        return "Phase Invert";
    case StageType::Crossfeed:
        return "Crossfeed";
    case StageType::SplitWidth:
        return "Split Width";
    case StageType::EQ:
        return "EQ";
    case StageType::Convolution:
        return "Convolution";
    case StageType::Loudness:
        return "Loudness";
    case StageType::Emphasis:
        return "Emphasis";
    case StageType::DCProtection:
        return "DC Protection";
    case StageType::Gain:
        return "Gain";
    case StageType::Delay:
        return "Delay";
    case StageType::Volume:
        return "Volume";
    case StageType::MatrixMixer:
        return "Matrix Mixer";
    case StageType::BiquadCombo:
        return "Biquad Combo";
    }
    return "Gain";
}

StageType stringToStageType(const std::string& str) {
    if (str == "Balance" || str == "balance")
        return StageType::Balance;
    if (str == "Width" || str == "width")
        return StageType::Width;
    if (str == "M/S Proc" || str == "msProc" || str == "msproc")
        return StageType::MSProc;
    if (str == "Phase Invert" || str == "phaseInvert" || str == "phaseinvert")
        return StageType::PhaseInvert;
    if (str == "Crossfeed" || str == "crossfeed")
        return StageType::Crossfeed;
    if (str == "Split Width" || str == "splitWidth" || str == "splitwidth")
        return StageType::SplitWidth;
    if (str == "EQ" || str == "eq")
        return StageType::EQ;
    if (str == "Convolution" || str == "convolution")
        return StageType::Convolution;
    if (str == "Loudness" || str == "loudness")
        return StageType::Loudness;
    if (str == "Emphasis" || str == "emphasis")
        return StageType::Emphasis;
    if (str == "DC Protection" || str == "dcProtection" || str == "dcprotection")
        return StageType::DCProtection;
    if (str == "Gain" || str == "gain")
        return StageType::Gain;
    if (str == "Delay" || str == "delay")
        return StageType::Delay;
    if (str == "Volume" || str == "volume")
        return StageType::Volume;
    if (str == "Matrix Mixer" || str == "mixer" || str == "matrixMixer" || str == "matrixmixer")
        return StageType::MatrixMixer;
    if (str == "Biquad Combo" || str == "biquadCombo" || str == "biquadcombo")
        return StageType::BiquadCombo;

    QString cleanInput = QString::fromStdString(str).remove(" ").remove("/").remove("-").remove("_").toLower();
    for (StageType st : {StageType::Balance,
                         StageType::Width,
                         StageType::MSProc,
                         StageType::PhaseInvert,
                         StageType::Crossfeed,
                         StageType::SplitWidth,
                         StageType::EQ,
                         StageType::Convolution,
                         StageType::Loudness,
                         StageType::Emphasis,
                         StageType::DCProtection,
                         StageType::Gain,
                         StageType::Delay,
                         StageType::Volume,
                         StageType::MatrixMixer,
                         StageType::BiquadCombo}) {
        QString targetStr =
            QString::fromStdString(stageTypeToString(st)).remove(" ").remove("/").remove("-").remove("_").toLower();
        if (targetStr == cleanInput)
            return st;
    }
    return StageType::Gain;
}

StageCategory stageTypeToCategory(StageType type) {
    switch (type) {
    case StageType::EQ:
    case StageType::Convolution:
    case StageType::BiquadCombo:
    case StageType::Gain:
    case StageType::Delay:
    case StageType::Volume:
    case StageType::Loudness:
        return StageCategory::Filters;
    case StageType::MatrixMixer:
        return StageCategory::Mixer;
    case StageType::Balance:
    case StageType::Width:
    case StageType::MSProc:
    case StageType::PhaseInvert:
    case StageType::Crossfeed:
    case StageType::DCProtection:
    case StageType::Emphasis:
    case StageType::SplitWidth:
        return StageCategory::Others;
    }
    return StageCategory::Filters;
}

std::string crossfeedLevelToString(CrossfeedLevel l) {
    switch (l) {
    case CrossfeedLevel::Off:
        return "Off";
    case CrossfeedLevel::L1:
        return "L1";
    case CrossfeedLevel::L2:
        return "L2";
    case CrossfeedLevel::L3:
        return "L3";
    case CrossfeedLevel::L4:
        return "L4";
    case CrossfeedLevel::L5:
        return "L5";
    }
    return "Off";
}

CrossfeedLevel stringToCrossfeedLevel(const std::string& str) {
    std::string s = str;
    std::transform(s.begin(), s.end(), s.begin(), ::tolower);
    if (s == "l1" || s == "level1" || s == "1")
        return CrossfeedLevel::L1;
    if (s == "l2" || s == "level2" || s == "2")
        return CrossfeedLevel::L2;
    if (s == "l3" || s == "level3" || s == "3")
        return CrossfeedLevel::L3;
    if (s == "l4" || s == "level4" || s == "4")
        return CrossfeedLevel::L4;
    if (s == "l5" || s == "level5" || s == "5")
        return CrossfeedLevel::L5;
    if (s == "off" || s == "0")
        return CrossfeedLevel::Off;
    return CrossfeedLevel::L1;
}

std::string crossfeedLevelDescription(CrossfeedLevel l) {
    switch (l) {
    case CrossfeedLevel::Off:
        return "";
    case CrossfeedLevel::L1:
        return "Just a touch";
    case CrossfeedLevel::L2:
        return "Jan Meier";
    case CrossfeedLevel::L3:
        return "Chu Moy";
    case CrossfeedLevel::L4:
        return "30° 3m";
    case CrossfeedLevel::L5:
        return "Strong";
    }
    return "";
}

std::string emphasisModeToString(EmphasisMode m) {
    switch (m) {
    case EmphasisMode::Off:
        return "Off";
    case EmphasisMode::DeEmphasis:
        return "De-Emphasis";
    case EmphasisMode::PreEmphasis:
        return "Pre-Emphasis";
    }
    return "Off";
}

EmphasisMode stringToEmphasisMode(const std::string& str) {
    if (str == "De-Emphasis" || str == "deEmphasis")
        return EmphasisMode::DeEmphasis;
    if (str == "Pre-Emphasis" || str == "preEmphasis")
        return EmphasisMode::PreEmphasis;
    return EmphasisMode::Off;
}

std::string emphasisModeDescription(EmphasisMode m) {
    switch (m) {
    case EmphasisMode::Off:
        return "";
    case EmphasisMode::DeEmphasis:
        return "Highshelf at 5200 Hz, -9.5 dB, Q 0.5 (undo pre-emphasis)";
    case EmphasisMode::PreEmphasis:
        return "Highshelf at 5200 Hz, +9.5 dB, Q 0.5 (boost highs)";
    }
    return "";
}

PipelineStage::PipelineStage() : id(QUuid::createUuid()), type(StageType::Gain), name("Gain"), isEnabled(false) {}

PipelineStage::PipelineStage(StageType type, const std::string& name, bool isEnabled, const std::vector<int>& channels)
    : id(QUuid::createUuid()), type(type), name(name.empty() ? stageTypeToString(type) : name), isEnabled(isEnabled),
      channels(channels) {
    if (type == StageType::Balance || type == StageType::Width || type == StageType::MSProc ||
        type == StageType::Crossfeed || type == StageType::SplitWidth) {
        leftChannel = 0;
        rightChannel = 1;
    }

    if (type == StageType::MatrixMixer) {
        mixerChannelsIn = 2;
        mixerChannelsOut = 2;
        MixerMapping m0;
        m0.dest = 0;
        m0.sources.push_back(MixerSource{0, 0.0, false});
        MixerMapping m1;
        m1.dest = 1;
        m1.sources.push_back(MixerSource{1, 0.0, false});
        mixerMappings = {m0, m1};
    }
}

double PipelineStage::getMixerSourceGain(int mappingIndex, int sourceIndex) const {
    if (mappingIndex < 0 || mappingIndex >= static_cast<int>(mixerMappings.size())) {
        return 0.0;
    }
    const auto& sources = mixerMappings[mappingIndex].sources;
    if (sourceIndex < 0 || sourceIndex >= static_cast<int>(sources.size())) {
        return 0.0;
    }
    return sources[sourceIndex].gain.value_or(0.0);
}

void PipelineStage::setMixerSourceGain(int mappingIndex, int sourceIndex, double gain) {
    if (mappingIndex >= 0 && mappingIndex < static_cast<int>(mixerMappings.size())) {
        auto& sources = mixerMappings[mappingIndex].sources;
        if (sourceIndex >= 0 && sourceIndex < static_cast<int>(sources.size())) {
            sources[sourceIndex].gain = gain;
        }
    }
}

int PipelineStage::balanceLeftPercent() const {
    return static_cast<int>((1.0 - std::max(0.0, balancePosition)) * 100.0);
}

int PipelineStage::balanceRightPercent() const {
    return static_cast<int>((1.0 + std::min(0.0, balancePosition)) * 100.0);
}

int PipelineStage::widthPercent() const {
    return static_cast<int>(widthAmount * 100.0);
}

std::string PipelineStage::widthDescription() const {
    if (widthAmount == 1.0)
        return "Normal stereo (passthrough)";
    if (widthAmount == 0.0)
        return "Mono — L and R summed equally";
    if (widthAmount == -1.0)
        return "Fully swapped — L and R exchanged";
    if (widthAmount < 0.0)
        return "Partially swapped with crossfeed";
    if (widthAmount < 1.0)
        return "Narrowed stereo image";
    return "Enhanced stereo — wider than original";
}

bool PipelineStage::isActive() const {
    if (!isEnabled)
        return false;
    switch (type) {
    case StageType::Width:
        return widthAmount != 1.0;
    case StageType::Balance:
        return balancePosition != 0.0;
    case StageType::Crossfeed:
        return crossfeedLevel != CrossfeedLevel::Off;
    case StageType::Emphasis:
        return emphasisMode != EmphasisMode::Off;
    case StageType::Convolution:
        return convPresetId.has_value();
    case StageType::EQ:
        return eqPresetId.has_value();
    default:
        return true;
    }
}

CrossfeedParamsResult PipelineStage::computeCrossfeed(double fc, double db) {
    double gd = -5.0 * db / 6.0 - 3.0;
    double adH = db / 6.0 - 3.0;
    double aH = std::pow(10.0, adH / 20.0);
    double gH = 1.0 - aH;
    double gdH = 20.0 * std::log10(std::max(gH, 1e-10));
    double fcH = fc * std::pow(2.0, (gd - gdH) / 12.0) / std::pow(10.0, -adH / 80.0 / 0.5);
    return {fcH, adH, 0.5, fc, gd};
}

CrossfeedParamsResult PipelineStage::activeCrossfeedParams() const {
    if (cxCustomEnabled)
        return computeCrossfeed(cxFc, cxDb);
    double fc = 700.0;
    double db = 6.0;
    switch (crossfeedLevel) {
    case CrossfeedLevel::L1:
        fc = 650.0;
        db = 13.5;
        break;
    case CrossfeedLevel::L2:
        fc = 650.0;
        db = 9.5;
        break;
    case CrossfeedLevel::L3:
        fc = 700.0;
        db = 6.0;
        break;
    case CrossfeedLevel::L4:
        fc = 700.0;
        db = 4.5;
        break;
    case CrossfeedLevel::L5:
        fc = 700.0;
        db = 3.0;
        break;
    case CrossfeedLevel::Off:
        break;
    }
    return computeCrossfeed(fc, db);
}

QJsonObject PipelineStage::toJson() const {
    QJsonObject obj;
    obj["id"] = id.toString(QUuid::WithoutBraces);
    obj["name"] = QString::fromStdString(name);
    obj["type"] = QString::fromStdString(stageTypeToString(type));
    obj["stageType"] = QString::fromStdString(stageTypeToString(type));
    obj["isEnabled"] = isEnabled;

    QJsonArray chArr;
    for (int c : channels)
        chArr.append(c);
    obj["channels"] = chArr;

    obj["leftChannel"] = leftChannel;
    obj["rightChannel"] = rightChannel;
    obj["balancePosition"] = balancePosition;
    obj["widthAmount"] = widthAmount;
    obj["crossfeedLevel"] = QString::fromStdString(crossfeedLevelToString(crossfeedLevel));
    obj["cxCustomEnabled"] = cxCustomEnabled;
    obj["cxFc"] = cxFc;
    obj["cxDb"] = cxDb;

    if (eqPresetId.has_value())
        obj["eqPresetID"] = eqPresetId.value().toString(QUuid::WithoutBraces);
    if (convPresetId.has_value())
        obj["convPresetID"] = convPresetId.value().toString(QUuid::WithoutBraces);

    obj["emphasisMode"] = QString::fromStdString(emphasisModeToString(emphasisMode));
    obj["loudnessReference"] = loudnessReference;
    obj["loudnessHighBoost"] = loudnessHighBoost;
    obj["loudnessLowBoost"] = loudnessLowBoost;
    obj["loudnessFader"] = static_cast<int>(loudnessFader);
    obj["loudnessAttenuateMid"] = loudnessAttenuateMid;

    obj["gainValue"] = gainValue;
    obj["gainInverted"] = gainInverted;
    obj["gainMuted"] = gainMuted;

    obj["volumeRampTime"] = volumeRampTime;
    obj["volumeLimit"] = volumeLimit;
    obj["volumeFader"] = static_cast<int>(volumeFader);

    obj["delayValue"] = delayValue;
    obj["delayUnit"] = QString::fromStdString(delayUnitToString(delayUnit));
    obj["delaySubsample"] = delaySubsample;


    obj["mixerChannelsIn"] = mixerChannelsIn;
    obj["mixerChannelsOut"] = mixerChannelsOut;
    QJsonArray mapArr;
    for (const auto& m : mixerMappings)
        mapArr.append(m.toJson());
    obj["mixerMappings"] = mapArr;






    obj["comboType"] = QString::fromStdString(biquadComboTypeToString(comboType));
    obj["comboFreq"] = comboFreq;
    obj["comboOrder"] = comboOrder;
    obj["comboGain"] = comboGain;
    obj["comboFreqMin"] = comboFreqMin;
    obj["comboFreqMax"] = comboFreqMax;
    if (!comboGains.empty()) {
        QJsonArray gainsArr;
        for (double g : comboGains)
            gainsArr.append(g);
        obj["comboGains"] = gainsArr;
    }
    if (!comboBands.empty()) {
        QJsonArray bandsArr;
        for (const auto& b : comboBands)
            bandsArr.append(b.toJson());
        obj["comboBands"] = bandsArr;
    }


    obj["splitWidthCrossover"] = splitWidthCrossover;
    obj["splitWidthAmount"] = splitWidthAmount;

    return obj;
}

PipelineStage PipelineStage::fromJson(const QJsonObject& json) {
    PipelineStage s;
    if (json.contains("id"))
        s.id = QUuid::fromString(json["id"].toString());
    if (json.contains("name"))
        s.name = json["name"].toString().toStdString();
    std::string typeStr;
    if (json.contains("stageType"))
        typeStr = json["stageType"].toString().toStdString();
    else if (json.contains("type"))
        typeStr = json["type"].toString().toStdString();
    if (!typeStr.empty()) {
        s.type = stringToStageType(typeStr);
    }
    if (json.contains("isEnabled"))
        s.isEnabled = json["isEnabled"].toBool();
    if (json.contains("channels")) {
        s.channels.clear();
        for (const auto& c : json["channels"].toArray())
            s.channels.push_back(c.toInt());
    }
    if (json.contains("leftChannel"))
        s.leftChannel = json["leftChannel"].toInt();
    if (json.contains("rightChannel"))
        s.rightChannel = json["rightChannel"].toInt();
    if (json.contains("balancePosition"))
        s.balancePosition = json["balancePosition"].toDouble();
    if (json.contains("widthAmount"))
        s.widthAmount = json["widthAmount"].toDouble();
    if (json.contains("crossfeedLevel"))
        s.crossfeedLevel = stringToCrossfeedLevel(json["crossfeedLevel"].toString().toStdString());
    if (json.contains("cxCustomEnabled"))
        s.cxCustomEnabled = json["cxCustomEnabled"].toBool();
    if (json.contains("cxFc"))
        s.cxFc = json["cxFc"].toDouble();
    if (json.contains("cxDb"))
        s.cxDb = json["cxDb"].toDouble();

    if (json.contains("eqPresetID"))
        s.eqPresetId = QUuid::fromString(json["eqPresetID"].toString());
    else if (json.contains("eqPresetId"))
        s.eqPresetId = QUuid::fromString(json["eqPresetId"].toString());

    if (json.contains("convPresetID"))
        s.convPresetId = QUuid::fromString(json["convPresetID"].toString());
    else if (json.contains("convPresetId"))
        s.convPresetId = QUuid::fromString(json["convPresetId"].toString());

    if (json.contains("emphasisMode"))
        s.emphasisMode = stringToEmphasisMode(json["emphasisMode"].toString().toStdString());
    if (json.contains("loudnessReference"))
        s.loudnessReference = json["loudnessReference"].toDouble();
    if (json.contains("loudnessHighBoost"))
        s.loudnessHighBoost = json["loudnessHighBoost"].toDouble();
    if (json.contains("loudnessLowBoost"))
        s.loudnessLowBoost = json["loudnessLowBoost"].toDouble();
    if (json.contains("loudnessFader")) {
        if (json["loudnessFader"].isDouble())
            s.loudnessFader = static_cast<Fader>(json["loudnessFader"].toInt());
        else
            s.loudnessFader = stringToFader(json["loudnessFader"].toString().toStdString());
    }
    if (json.contains("loudnessAttenuateMid"))
        s.loudnessAttenuateMid = json["loudnessAttenuateMid"].toBool();

    if (json.contains("gainValue"))
        s.gainValue = json["gainValue"].toDouble();
    if (json.contains("gainInverted"))
        s.gainInverted = json["gainInverted"].toBool();
    if (json.contains("gainMuted"))
        s.gainMuted = json["gainMuted"].toBool();

    if (json.contains("volumeRampTime"))
        s.volumeRampTime = json["volumeRampTime"].toDouble();
    if (json.contains("volumeLimit"))
        s.volumeLimit = json["volumeLimit"].toDouble();
    if (json.contains("volumeFader")) {
        if (json["volumeFader"].isDouble())
            s.volumeFader = static_cast<Fader>(json["volumeFader"].toInt());
        else
            s.volumeFader = stringToFader(json["volumeFader"].toString().toStdString());
    }

    if (json.contains("delayValue"))
        s.delayValue = json["delayValue"].toDouble();
    if (json.contains("delayUnit"))
        s.delayUnit = stringToDelayUnit(json["delayUnit"].toString().toStdString());
    if (json.contains("delaySubsample"))
        s.delaySubsample = json["delaySubsample"].toBool();


    if (json.contains("mixerChannelsIn"))
        s.mixerChannelsIn = json["mixerChannelsIn"].toInt();
    if (json.contains("mixerChannelsOut"))
        s.mixerChannelsOut = json["mixerChannelsOut"].toInt();
    if (json.contains("mixerMappings")) {
        s.mixerMappings.clear();
        for (const auto& v : json["mixerMappings"].toArray()) {
            s.mixerMappings.push_back(MixerMapping::fromJson(v.toObject()));
        }
    }






    if (json.contains("comboType"))
        s.comboType = stringToBiquadComboType(json["comboType"].toString().toStdString());
    if (json.contains("comboFreq"))
        s.comboFreq = json["comboFreq"].toDouble();
    if (json.contains("comboOrder"))
        s.comboOrder = json["comboOrder"].toInt();
    if (json.contains("comboGain"))
        s.comboGain = json["comboGain"].toDouble();
    if (json.contains("comboFreqMin"))
        s.comboFreqMin = json["comboFreqMin"].toDouble();
    if (json.contains("comboFreqMax"))
        s.comboFreqMax = json["comboFreqMax"].toDouble();
    if (json.contains("comboGains") && json["comboGains"].isArray()) {
        s.comboGains.clear();
        for (const auto& g : json["comboGains"].toArray())
            s.comboGains.push_back(g.toDouble());
    }

    if (json.contains("comboBands")) {
        s.comboBands.clear();
        for (const auto& v : json["comboBands"].toArray()) {
            if (v.isObject())
                s.comboBands.push_back(PeqBand::fromJson(v.toObject()));
        }
    }


    if (json.contains("splitWidthCrossover"))
        s.splitWidthCrossover = json["splitWidthCrossover"].toDouble();
    if (json.contains("splitWidthAmount"))
        s.splitWidthAmount = json["splitWidthAmount"].toDouble();

    return s;
}

bool PipelineStage::operator==(const PipelineStage& other) const {
    return id == other.id;
}

std::vector<PipelineStage> PipelineStage::defaultStages() {
    return {PipelineStage(StageType::DCProtection, "DC Protection", true), PipelineStage(StageType::EQ, "EQ", false),
            PipelineStage(StageType::Loudness, "Loudness", false)};
}

StageBuildResult StageBuilders::buildStage(const PipelineStage& stage, int sampleRate, int channelCount,
                                           const std::map<QUuid, EQPreset>& eqPresets,
                                           const std::map<QUuid, ConvolutionPreset>& convPresets) {
    StageBuildResult res;
    if (!stage.isActive())
        return res;

    int leftCh = (stage.leftChannel < channelCount) ? stage.leftChannel : 0;
    int rightCh = (stage.rightChannel < channelCount && stage.rightChannel != leftCh) ? stage.rightChannel
                                                                                      : (channelCount > 1 ? 1 : 0);

    if (stage.type == StageType::Balance || stage.type == StageType::Width || stage.type == StageType::MSProc ||
        stage.type == StageType::Crossfeed || stage.type == StageType::SplitWidth) {
        if (leftCh >= channelCount || rightCh >= channelCount) {
            return res;
        }
    }

    std::string prefix = QString::fromStdString(stageTypeToString(stage.type)).toLower().toStdString() + "_" +
                         stage.id.toString(QUuid::WithoutBraces).left(8).toStdString();
    std::vector<int> chList;
    for (int c : stage.channels) {
        if (c < channelCount) {
            chList.push_back(c);
        }
    }
    std::sort(chList.begin(), chList.end());
    chList.erase(std::unique(chList.begin(), chList.end()), chList.end());

    switch (stage.type) {
    case StageType::Balance: {
        double leftLin = 1.0 - std::max(0.0, stage.balancePosition);
        double rightLin = 1.0 + std::min(0.0, stage.balancePosition);
        double leftDB = leftLin > 0.0 ? 20.0 * std::log10(leftLin) : -100.0;
        double rightDB = rightLin > 0.0 ? 20.0 * std::log10(rightLin) : -100.0;

        MixerConfig mc;
        mc.channelsIn = channelCount;
        mc.channelsOut = channelCount;
        for (int i = 0; i < channelCount; ++i) {
            MixerMapping m;
            m.dest = i;
            if (i == leftCh) {
                m.sources.push_back(MixerSource{leftCh, leftDB, false});
            } else if (i == rightCh) {
                m.sources.push_back(MixerSource{rightCh, rightDB, false});
            } else {
                m.sources.push_back(MixerSource{i, 0.0, false});
            }
            mc.mapping.push_back(m);
        }
        res.mixers[prefix] = mc;

        PipelineStep step;
        step.type = PipelineStepType::Mixer;
        step.name = prefix;
        res.steps.push_back(step);
        break;
    }

    case StageType::Width: {
        double w = stage.widthAmount;
        double ll = (1.0 + w) / 2.0;
        double lr = (1.0 - w) / 2.0;
        double threshold = 1e-6;

        auto makeSources = [leftCh, rightCh, threshold](double ch0, double ch1) {
            std::vector<MixerSource> sources;
            if (std::abs(ch0) > threshold) {
                sources.push_back(MixerSource{leftCh, 20.0 * std::log10(std::abs(ch0)), ch0 < 0});
            }
            if (std::abs(ch1) > threshold) {
                sources.push_back(MixerSource{rightCh, 20.0 * std::log10(std::abs(ch1)), ch1 < 0});
            }
            return sources;
        };

        MixerConfig mc;
        mc.channelsIn = channelCount;
        mc.channelsOut = channelCount;
        for (int i = 0; i < channelCount; ++i) {
            MixerMapping m;
            m.dest = i;
            if (i == leftCh) {
                m.sources = makeSources(ll, lr);
            } else if (i == rightCh) {
                m.sources = makeSources(lr, ll);
            } else {
                m.sources.push_back(MixerSource{i, 0.0, false});
            }
            mc.mapping.push_back(m);
        }
        res.mixers[prefix] = mc;

        PipelineStep step;
        step.type = PipelineStepType::Mixer;
        step.name = prefix;
        res.steps.push_back(step);
        break;
    }

    case StageType::MSProc: {
        MixerConfig mc;
        mc.channelsIn = channelCount;
        mc.channelsOut = channelCount;
        for (int i = 0; i < channelCount; ++i) {
            MixerMapping m;
            m.dest = i;
            if (i == leftCh) {
                m.sources.push_back(MixerSource{leftCh, -6.02, false});
                m.sources.push_back(MixerSource{rightCh, -6.02, false});
            } else if (i == rightCh) {
                m.sources.push_back(MixerSource{leftCh, -6.02, false});
                m.sources.push_back(MixerSource{rightCh, -6.02, true});
            } else {
                m.sources.push_back(MixerSource{i, 0.0, false});
            }
            mc.mapping.push_back(m);
        }
        res.mixers[prefix] = mc;

        PipelineStep step;
        step.type = PipelineStepType::Mixer;
        step.name = prefix;
        res.steps.push_back(step);
        break;
    }

    case StageType::PhaseInvert: {
        FilterConfig f;
        f.type = FilterType::Gain;
        f.gainParams.gain = 0.0;
        f.gainParams.inverted = true;
        std::string filterKey = prefix + "_invert";
        res.filters[filterKey] = f;

        if (!chList.empty()) {
            PipelineStep step;
            step.type = PipelineStepType::Filter;
            step.channels = chList;
            step.names.push_back(filterKey);
            res.steps.push_back(step);
        }
        break;
    }

    case StageType::Crossfeed: {
        if (stage.crossfeedLevel == CrossfeedLevel::Off || channelCount < 2)
            break;
        auto cx = stage.activeCrossfeedParams();

        FilterConfig fHi, fLo, fLoGain;
        fHi.type = FilterType::Biquad;
        fHi.biquadParams.type = BiquadType::Lowshelf;
        fHi.biquadParams.freq = cx.hiFreq;
        fHi.biquadParams.gain = cx.hiGain;
        fHi.biquadParams.q = cx.hiQ;

        fLo.type = FilterType::Biquad;
        fLo.biquadParams.type = BiquadType::LowpassFO;
        fLo.biquadParams.freq = cx.loFreq;

        fLoGain.type = FilterType::Gain;
        fLoGain.gainParams.gain = cx.loGain;
        fLoGain.gainParams.inverted = false;

        res.filters[prefix + "_hi"] = fHi;
        res.filters[prefix + "_lo"] = fLo;
        res.filters[prefix + "_lo_gain"] = fLoGain;

        int leftCh = 0;
        int rightCh = 1;

        std::vector<int> otherChannels;
        for (int i = 0; i < channelCount; ++i) {
            if (i != leftCh && i != rightCh) {
                otherChannels.push_back(i);
            }
        }

        MixerConfig m2to4;
        m2to4.channelsIn = channelCount;
        m2to4.channelsOut = channelCount + 2;
        m2to4.mapping.push_back(MixerMapping{0, {MixerSource{leftCh, 0.0, false}}});
        m2to4.mapping.push_back(MixerMapping{1, {MixerSource{leftCh, 0.0, false}}});
        m2to4.mapping.push_back(MixerMapping{2, {MixerSource{rightCh, 0.0, false}}});
        m2to4.mapping.push_back(MixerMapping{3, {MixerSource{rightCh, 0.0, false}}});
        for (size_t idx = 0; idx < otherChannels.size(); ++idx) {
            m2to4.mapping.push_back(
                MixerMapping{static_cast<int>(idx + 4), {MixerSource{otherChannels[idx], 0.0, false}}});
        }
        res.mixers[prefix + "_2to4"] = m2to4;

        MixerConfig m4to2;
        m4to2.channelsIn = channelCount + 2;
        m4to2.channelsOut = channelCount;
        m4to2.mapping.resize(channelCount);
        m4to2.mapping[leftCh] = MixerMapping{leftCh, {MixerSource{0, 0.0, false}, MixerSource{2, 0.0, false}}};
        m4to2.mapping[rightCh] = MixerMapping{rightCh, {MixerSource{1, 0.0, false}, MixerSource{3, 0.0, false}}};
        for (size_t idx = 0; idx < otherChannels.size(); ++idx) {
            int ch = otherChannels[idx];
            m4to2.mapping[ch] = MixerMapping{ch, {MixerSource{static_cast<int>(idx + 4), 0.0, false}}};
        }
        res.mixers[prefix + "_4to2"] = m4to2;

        res.steps.push_back(
            PipelineStep{PipelineStepType::Mixer, std::nullopt, {}, prefix + "_2to4", {}, std::nullopt});
        res.steps.push_back(
            PipelineStep{PipelineStepType::Filter, std::nullopt, {0, 3}, std::nullopt, {prefix + "_hi"}, std::nullopt});
        res.steps.push_back(PipelineStep{PipelineStepType::Filter,
                                         std::nullopt,
                                         {1, 2},
                                         std::nullopt,
                                         {prefix + "_lo", prefix + "_lo_gain"},
                                         std::nullopt});
        res.steps.push_back(
            PipelineStep{PipelineStepType::Mixer, std::nullopt, {}, prefix + "_4to2", {}, std::nullopt});
        break;
    }

    case StageType::SplitWidth: {
        if (channelCount < 2)
            break;
        FilterConfig fLp, fHp;
        fLp.type = FilterType::BiquadCombo;
        fLp.comboParams.type = BiquadComboType::LinkwitzRileyLowpass;
        fLp.comboParams.freq = stage.splitWidthCrossover;
        fLp.comboParams.order = 4;

        fHp.type = FilterType::BiquadCombo;
        fHp.comboParams.type = BiquadComboType::LinkwitzRileyHighpass;
        fHp.comboParams.freq = stage.splitWidthCrossover;
        fHp.comboParams.order = 4;

        res.filters[prefix + "_lp"] = fLp;
        res.filters[prefix + "_hp"] = fHp;

        std::vector<int> otherChannels;
        for (int i = 0; i < channelCount; ++i) {
            if (i != leftCh && i != rightCh) {
                otherChannels.push_back(i);
            }
        }

        MixerConfig m2to4;
        m2to4.channelsIn = channelCount;
        m2to4.channelsOut = channelCount + 2;
        m2to4.mapping.push_back(MixerMapping{0, {MixerSource{leftCh, 0.0, false}}});
        m2to4.mapping.push_back(MixerMapping{1, {MixerSource{rightCh, 0.0, false}}});
        m2to4.mapping.push_back(MixerMapping{2, {MixerSource{leftCh, 0.0, false}}});
        m2to4.mapping.push_back(MixerMapping{3, {MixerSource{rightCh, 0.0, false}}});
        for (size_t idx = 0; idx < otherChannels.size(); ++idx) {
            m2to4.mapping.push_back(
                MixerMapping{static_cast<int>(idx + 4), {MixerSource{otherChannels[idx], 0.0, false}}});
        }
        res.mixers[prefix + "_2to4"] = m2to4;

        double c1 = 0.5 * (1.0 + stage.splitWidthAmount);
        double c2 = 0.5 * (1.0 - stage.splitWidthAmount);

        auto makeMixerSource = [](int ch, double linearGain) {
            double absGain = std::abs(linearGain);
            double gainDb = absGain > 1e-5 ? 20.0 * std::log10(absGain) : -120.0;
            bool isInverted = linearGain < 0.0;
            return MixerSource{ch, gainDb, isInverted};
        };

        MixerConfig m4to2;
        m4to2.channelsIn = channelCount + 2;
        m4to2.channelsOut = channelCount;
        m4to2.mapping.resize(channelCount);
        m4to2.mapping[leftCh] =
            MixerMapping{leftCh, {MixerSource{0, 0.0, false}, makeMixerSource(2, c1), makeMixerSource(3, c2)}};
        m4to2.mapping[rightCh] =
            MixerMapping{rightCh, {MixerSource{1, 0.0, false}, makeMixerSource(2, c2), makeMixerSource(3, c1)}};
        for (size_t idx = 0; idx < otherChannels.size(); ++idx) {
            int ch = otherChannels[idx];
            m4to2.mapping[ch] = MixerMapping{ch, {MixerSource{static_cast<int>(idx + 4), 0.0, false}}};
        }
        res.mixers[prefix + "_4to2"] = m4to2;

        res.steps.push_back(
            PipelineStep{PipelineStepType::Mixer, std::nullopt, {}, prefix + "_2to4", {}, std::nullopt});
        res.steps.push_back(
            PipelineStep{PipelineStepType::Filter, std::nullopt, {0, 1}, std::nullopt, {prefix + "_lp"}, std::nullopt});
        res.steps.push_back(
            PipelineStep{PipelineStepType::Filter, std::nullopt, {2, 3}, std::nullopt, {prefix + "_hp"}, std::nullopt});
        res.steps.push_back(
            PipelineStep{PipelineStepType::Mixer, std::nullopt, {}, prefix + "_4to2", {}, std::nullopt});
        break;
    }

    case StageType::EQ: {
        if (!stage.eqPresetId.has_value() || !eqPresets.count(stage.eqPresetId.value()) || chList.empty())
            break;
        const auto& preset = eqPresets.at(stage.eqPresetId.value());

        std::vector<std::string> names;
        FilterConfig pGain;
        pGain.type = FilterType::Gain;
        pGain.gainParams.gain = preset.preampGain;
        pGain.gainParams.inverted = false;
        res.filters[prefix + "_preamp"] = pGain;
        names.push_back(prefix + "_preamp");

        for (size_t i = 0; i < preset.bands.size(); ++i) {
            const auto& band = preset.bands[i];
            if (!band.isEnabled)
                continue;

            FilterConfig f;
            f.type = FilterType::Biquad;
            f.biquadParams.type = stringToBiquadType(eqBandTypeToString(band.type));

            switch (band.type) {
            case EQBandType::Free:
                f.biquadParams.b0 = band.b0;
                f.biquadParams.b1 = band.b1;
                f.biquadParams.b2 = band.b2;
                f.biquadParams.a1 = band.a1;
                f.biquadParams.a2 = band.a2;
                break;
            case EQBandType::GeneralNotch:
                f.biquadParams.freqZ = band.freqZ;
                f.biquadParams.freqP = band.freqP;
                f.biquadParams.qP = band.qP;
                f.biquadParams.normalizeAtDc = band.normalizeAtDc;
                break;
            case EQBandType::LinkwitzTransform:
                f.biquadParams.freqAct = band.freqAct;
                f.biquadParams.qAct = band.qAct;
                f.biquadParams.freqTarget = band.freqTarget;
                f.biquadParams.qTarget = band.qTarget;
                break;
            case EQBandType::Lowshelf:
            case EQBandType::Highshelf:
                f.biquadParams.freq = band.freq;
                f.biquadParams.gain = band.gain;
                if (band.useSlope)
                    f.biquadParams.slope = band.slope;
                else
                    f.biquadParams.q = band.q;
                break;
            case EQBandType::Notch:
            case EQBandType::Bandpass:
            case EQBandType::Allpass:
                f.biquadParams.freq = band.freq;
                if (band.useBandwidth)
                    f.biquadParams.bandwidth = band.bandwidth;
                else
                    f.biquadParams.q = band.q;
                break;
            default:
                f.biquadParams.freq = band.freq;
                if (eqBandTypeHasGain(band.type))
                    f.biquadParams.gain = band.gain;
                if (eqBandTypeHasQ(band.type))
                    f.biquadParams.q = band.q;
                break;
            }

            std::string bKey = prefix + "_" + std::to_string(i + 1);
            res.filters[bKey] = f;
            names.push_back(bKey);
        }

        res.steps.push_back(
            PipelineStep{PipelineStepType::Filter, std::nullopt, chList, std::nullopt, names, std::nullopt});
        break;
    }

    case StageType::Convolution: {
        if (!stage.convPresetId.has_value() || !convPresets.count(stage.convPresetId.value()) || chList.empty())
            break;
        const auto& preset = convPresets.at(stage.convPresetId.value());
        std::string path = preset.irFilename(sampleRate);
        if (path.empty())
            break;

        FilterConfig f;
        f.type = FilterType::Conv;
        f.convParams.type = ConvType::Raw;
        f.convParams.filename = path;
        f.convParams.format = "F64_LE";
        res.filters[prefix + "_conv"] = f;

        res.steps.push_back(PipelineStep{
            PipelineStepType::Filter, std::nullopt, chList, std::nullopt, {prefix + "_conv"}, std::nullopt});
        break;
    }

    case StageType::Loudness: {
        if (chList.empty())
            break;
        FilterConfig f;
        f.type = FilterType::Loudness;
        f.loudnessParams.referenceLevel = stage.loudnessReference;
        f.loudnessParams.highBoost = stage.loudnessHighBoost;
        f.loudnessParams.lowBoost = stage.loudnessLowBoost;
        f.loudnessParams.attenuateMid = stage.loudnessAttenuateMid;
        f.loudnessParams.fader = stage.loudnessFader;
        res.filters[prefix + "_loudness"] = f;

        res.steps.push_back(PipelineStep{
            PipelineStepType::Filter, std::nullopt, chList, std::nullopt, {prefix + "_loudness"}, std::nullopt});
        break;
    }

    case StageType::Emphasis: {
        if (chList.empty() || stage.emphasisMode == EmphasisMode::Off)
            break;
        FilterConfig f;
        f.type = FilterType::Biquad;
        f.biquadParams.type = BiquadType::Highshelf;
        f.biquadParams.freq = 5200.0;
        f.biquadParams.gain = (stage.emphasisMode == EmphasisMode::DeEmphasis) ? -9.5 : 9.5;
        f.biquadParams.q = 0.5;

        std::string fKey = prefix + ((stage.emphasisMode == EmphasisMode::DeEmphasis) ? "_deemphasis" : "_preemphasis");
        res.filters[fKey] = f;

        res.steps.push_back(
            PipelineStep{PipelineStepType::Filter, std::nullopt, chList, std::nullopt, {fKey}, std::nullopt});
        break;
    }

    case StageType::DCProtection: {
        if (chList.empty())
            break;
        FilterConfig f;
        f.type = FilterType::Biquad;
        f.biquadParams.type = BiquadType::HighpassFO;
        f.biquadParams.freq = 7.0;
        res.filters[prefix + "_dcp"] = f;

        res.steps.push_back(PipelineStep{
            PipelineStepType::Filter, std::nullopt, chList, std::nullopt, {prefix + "_dcp"}, std::nullopt});
        break;
    }

    case StageType::Gain: {
        if (chList.empty())
            break;
        FilterConfig f;
        f.type = FilterType::Gain;
        f.gainParams.gain = stage.gainValue;
        f.gainParams.scale = GainScale::dB;
        f.gainParams.inverted = stage.gainInverted;
        f.gainParams.mute = stage.gainMuted;
        res.filters[prefix + "_gain"] = f;

        res.steps.push_back(PipelineStep{
            PipelineStepType::Filter, std::nullopt, chList, std::nullopt, {prefix + "_gain"}, std::nullopt});
        break;
    }

    case StageType::Delay: {
        if (chList.empty())
            break;
        FilterConfig f;
        f.type = FilterType::Delay;
        f.delayParams.delay = stage.delayValue;
        f.delayParams.unit = stage.delayUnit;
        f.delayParams.subsample = stage.delaySubsample;
        res.filters[prefix + "_delay"] = f;

        res.steps.push_back(PipelineStep{
            PipelineStepType::Filter, std::nullopt, chList, std::nullopt, {prefix + "_delay"}, std::nullopt});
        break;
    }

    case StageType::Volume: {
        if (chList.empty())
            break;
        FilterConfig f;
        f.type = FilterType::Volume;
        f.volumeParams.rampTime = stage.volumeRampTime;
        f.volumeParams.limit = stage.volumeLimit;
        f.volumeParams.fader = stage.volumeFader;
        res.filters[prefix + "_volume"] = f;

        res.steps.push_back(PipelineStep{
            PipelineStepType::Filter, std::nullopt, chList, std::nullopt, {prefix + "_volume"}, std::nullopt});
        break;
    }


    case StageType::MatrixMixer: {
        std::vector<MixerMapping> cleanedMapping;
        for (int dest = 0; dest < stage.mixerChannelsOut; ++dest) {
            auto it = std::find_if(stage.mixerMappings.begin(), stage.mixerMappings.end(),
                                   [dest](const MixerMapping& m) { return m.dest == dest; });
            if (it != stage.mixerMappings.end()) {
                std::vector<MixerSource> cleanedSources;
                for (const auto& src : it->sources) {
                    if (src.channel < channelCount) {
                        cleanedSources.push_back(src);
                    }
                }
                cleanedMapping.push_back(MixerMapping{dest, cleanedSources, it->mute});
            } else {
                int src = dest < channelCount ? dest : 0;
                cleanedMapping.push_back(MixerMapping{dest, {MixerSource{src, 0.0, false}}, std::nullopt});
            }
        }

        res.mixers[prefix] = MixerConfig{channelCount, stage.mixerChannelsOut, cleanedMapping, std::nullopt, {}};
        res.steps.push_back(PipelineStep{PipelineStepType::Mixer, std::nullopt, {}, prefix, {}, std::nullopt});
        break;
    }







    case StageType::BiquadCombo: {
        if (chList.empty())
            break;
        FilterConfig f;
        f.type = FilterType::BiquadCombo;
        f.comboParams.type = stage.comboType;
        switch (stage.comboType) {
        case BiquadComboType::ButterworthHighpass:
        case BiquadComboType::ButterworthLowpass:
        case BiquadComboType::LinkwitzRileyHighpass:
        case BiquadComboType::LinkwitzRileyLowpass:
            f.comboParams.freq = stage.comboFreq;
            f.comboParams.order = stage.comboOrder;
            break;
        case BiquadComboType::Tilt:
            f.comboParams.freq = stage.comboFreq;
            f.comboParams.gain = stage.comboGain;
            break;
        case BiquadComboType::NPointPeq:
            f.comboParams.bands = stage.comboBands;
            break;
        case BiquadComboType::GraphicEqualizer:
            f.comboParams.freqMin = stage.comboFreqMin;
            f.comboParams.freqMax = stage.comboFreqMax;
            f.comboParams.gains = stage.comboGains;
            break;
        default:
            break;
        }
        res.filters[prefix + "_combo"] = f;

        res.steps.push_back(PipelineStep{
            PipelineStepType::Filter, std::nullopt, chList, std::nullopt, {prefix + "_combo"}, std::nullopt});
        break;
    }
    }

    return res;
}
