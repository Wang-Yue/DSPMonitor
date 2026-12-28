#include "models/ConvolutionPreset.h"

#include <QJsonValue> // for QJsonValue, QJsonValueRef
#include <QString>    // for QString, QAnyStringView::QAnyStringView
#include <cmath>      // for log
#include <cstdlib>    // for abs
#include <utility>    // for get

ConvolutionPreset::ConvolutionPreset() : id(QUuid::createUuid()), name("Untitled IR") {}

ConvolutionPreset::ConvolutionPreset(const std::string& name, const std::map<int, std::string>& irPaths, int taps,
                                     const std::string& kindLabel)
    : id(QUuid::createUuid()), name(name), irPaths(irPaths), taps(taps), kindLabelStr(kindLabel) {}

std::string ConvolutionPreset::irPath(int sampleRate) const {
    if (irPaths.empty())
        return "";
    auto it = irPaths.find(sampleRate);
    if (it != irPaths.end())
        return it->second;

    double targetLog = std::log(static_cast<double>(sampleRate));
    int bestRate = irPaths.begin()->first;
    double minDiff = std::abs(std::log(static_cast<double>(bestRate)) - targetLog);

    for (const auto& [rate, path] : irPaths) {
        double diff = std::abs(std::log(static_cast<double>(rate)) - targetLog);
        if (diff < minDiff) {
            minDiff = diff;
            bestRate = rate;
        }
    }
    return irPaths.at(bestRate);
}

std::string ConvolutionPreset::irFilename(int sampleRate) const {
    auto it = irPaths.find(sampleRate);
    if (irPaths.size() > 1 && it != irPaths.end()) {
        const std::string& exact = it->second;
        const std::string rateStr = std::to_string(sampleRate);
        const auto pos = exact.rfind(rateStr);
        if (pos != std::string::npos) {
            std::string tmpl = exact;
            tmpl.replace(pos, rateStr.size(), "$samplerate$");
            bool allMatch = true;
            for (const auto& [r, p] : irPaths) {
                std::string expanded = tmpl;
                const auto tokPos = expanded.find("$samplerate$");
                if (tokPos != std::string::npos) {
                    expanded.replace(tokPos, 12, std::to_string(r));
                }
                if (expanded != p) {
                    allMatch = false;
                    break;
                }
            }
            if (allMatch) {
                return tmpl;
            }
        }
    }
    return irPath(sampleRate);
}

std::vector<int> ConvolutionPreset::availableSampleRates() const {
    std::vector<int> rates;
    for (const auto& [rate, path] : irPaths) {
        rates.push_back(rate);
    }
    return rates;
}

double ConvolutionPreset::latencyMilliseconds(int sampleRate) const {
    if (sampleRate <= 0 || kindLabelStr != "Linear-phase")
        return 0.0;
    return (static_cast<double>(taps) / 2.0 / static_cast<double>(sampleRate)) * 1000.0;
}

QJsonObject ConvolutionPreset::toJson() const {
    QJsonObject obj;
    obj["id"] = id.toString();
    obj["name"] = QString::fromStdString(name);
    obj["taps"] = taps;
    obj["kindLabel"] = QString::fromStdString(kindLabelStr);

    QJsonObject pathsObj;
    for (const auto& [rate, path] : irPaths) {
        pathsObj[QString::number(rate)] = QString::fromStdString(path);
    }
    obj["irPaths"] = pathsObj;

    return obj;
}

ConvolutionPreset ConvolutionPreset::fromJson(const QJsonObject& json) {
    ConvolutionPreset preset;
    if (json.contains("id"))
        preset.id = QUuid::fromString(json["id"].toString());
    if (json.contains("name"))
        preset.name = json["name"].toString().toStdString();
    if (json.contains("taps"))
        preset.taps = json["taps"].toInt();
    if (json.contains("kindLabel"))
        preset.kindLabelStr = json["kindLabel"].toString().toStdString();

    if (json.contains("irPaths")) {
        QJsonObject pathsObj = json["irPaths"].toObject();
        for (auto it = pathsObj.begin(); it != pathsObj.end(); ++it) {
            int rate = it.key().toInt();
            preset.irPaths[rate] = it.value().toString().toStdString();
        }
    } else if (json.contains("irPath") && json.contains("sampleRate")) {
        std::string oldPath = json["irPath"].toString().toStdString();
        int oldRate = json["sampleRate"].toInt();
        if (!oldPath.empty() && oldRate > 0) {
            preset.irPaths[oldRate] = oldPath;
        }
    }
    return preset;
}

bool ConvolutionPreset::operator==(const ConvolutionPreset& other) const {
    return id == other.id && name == other.name && taps == other.taps && kindLabelStr == other.kindLabelStr &&
           irPaths == other.irPaths;
}
