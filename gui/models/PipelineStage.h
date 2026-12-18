#ifndef PIPELINE_STAGE_H
#define PIPELINE_STAGE_H

#include "config/DSPConfigTypes.h"    // for MixerMapping, DelayUnit, Fader, PipelineStep, BiquadComboType
#include "models/ConvolutionPreset.h" // for ConvolutionPreset
#include "models/EQPreset.h"          // for EQPreset

#include <QJsonObject> // for QJsonObject
#include <QUuid>       // for QUuid
#include <map>         // for map
#include <optional>    // for optional
#include <string>      // for basic_string, string
#include <vector>      // for vector

enum class StageCategory { Filters, Mixer, Others };

enum class StageType {
    Balance,
    Width,
    MSProc,
    PhaseInvert,
    Crossfeed,
    SplitWidth,
    EQ,
    Convolution,
    Loudness,
    Emphasis,
    DCProtection,
    Gain,
    Delay,
    Volume,
    MatrixMixer,
    BiquadCombo
};

std::string stageCategoryToString(StageCategory cat);
std::string stageTypeToString(StageType type);
StageType stringToStageType(const std::string& str);
StageCategory stageTypeToCategory(StageType type);

enum class CrossfeedLevel { Off, L1, L2, L3, L4, L5 };
std::string crossfeedLevelToString(CrossfeedLevel l);
CrossfeedLevel stringToCrossfeedLevel(const std::string& str);
std::string crossfeedLevelDescription(CrossfeedLevel l);

enum class EmphasisMode { Off, DeEmphasis, PreEmphasis };
std::string emphasisModeToString(EmphasisMode m);
EmphasisMode stringToEmphasisMode(const std::string& str);
std::string emphasisModeDescription(EmphasisMode m);

struct CrossfeedParamsResult {
    double hiFreq;
    double hiGain;
    double hiQ;
    double loFreq;
    double loGain;
};

class PipelineStage {
public:
    QUuid id;
    StageType type;
    std::string name;
    bool isEnabled = false;

    // Dynamic channel mapping
    std::vector<int> channels = {0, 1};

    // Stereo-specific channel routing
    int leftChannel = 0;
    int rightChannel = 1;

    // Stage-specific parameters
    double balancePosition = 0.0;
    double widthAmount = 1.0;
    CrossfeedLevel crossfeedLevel = CrossfeedLevel::L1;
    bool cxCustomEnabled = false;
    double cxFc = 650.0;
    double cxDb = 13.5;

    std::optional<QUuid> eqPresetId;
    std::optional<QUuid> convPresetId;
    EmphasisMode emphasisMode = EmphasisMode::DeEmphasis;
    double loudnessReference = -25.0;
    double loudnessHighBoost = 10.0;
    double loudnessLowBoost = 10.0;
    Fader loudnessFader = Fader::Main;
    bool loudnessAttenuateMid = false;

    double gainValue = 0.0;
    bool gainInverted = false;
    bool gainMuted = false;

    double volumeRampTime = 400.0;
    double volumeLimit = 10.0;
    Fader volumeFader = Fader::Aux1;

    double delayValue = 0.0;
    DelayUnit delayUnit = DelayUnit::ms;
    bool delaySubsample = false;

    int mixerChannelsIn = 2;
    int mixerChannelsOut = 2;
    std::vector<MixerMapping> mixerMappings;

    BiquadComboType comboType = BiquadComboType::ButterworthLowpass;
    double comboFreq = 1000.0;
    int comboOrder = 2;
    double comboGain = 0.0;
    std::vector<PeqBand> comboBands = {
        {80.0, 0.707, 0.0}, {200.0, 0.707, 0.0}, {1000.0, 0.707, 0.0}, {4000.0, 0.707, 0.0}, {12000.0, 0.707, 0.0}};
    double comboFreqMin = 20.0;
    double comboFreqMax = 20000.0;
    std::vector<double> comboGains = std::vector<double>(31, 0.0);

    double splitWidthCrossover = 150.0;
    double splitWidthAmount = 1.5;

    PipelineStage();
    explicit PipelineStage(StageType type, const std::string& name = "", bool isEnabled = false,
                           const std::vector<int>& channels = {0, 1});

    double getMixerSourceGain(int mappingIndex, int sourceIndex) const;
    void setMixerSourceGain(int mappingIndex, int sourceIndex, double gain);

    int balanceLeftPercent() const;
    int balanceRightPercent() const;
    int widthPercent() const;
    std::string widthDescription() const;
    bool isActive() const;

    static CrossfeedParamsResult computeCrossfeed(double fc, double db);
    CrossfeedParamsResult activeCrossfeedParams() const;

    QJsonObject toJson() const;
    static PipelineStage fromJson(const QJsonObject& json);
    static std::vector<PipelineStage> defaultStages();

    bool operator==(const PipelineStage& other) const;
};

struct StageBuildResult {
    std::map<std::string, FilterConfig> filters;
    std::map<std::string, MixerConfig> mixers;
    std::vector<PipelineStep> steps;
};

class StageBuilders {
public:
    static StageBuildResult buildStage(const PipelineStage& stage, int sampleRate, int channelCount,
                                       const std::map<QUuid, EQPreset>& eqPresets,
                                       const std::map<QUuid, ConvolutionPreset>& convPresets);
};

#endif // PIPELINE_STAGE_H
