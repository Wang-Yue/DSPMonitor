// The engines the app can control, one per device: on Windows each playback
// device DSPMonitor is installed on (by endpoint GUID), on Linux the default
// daemon and each named instance (`dspmonitor --instance <name>`). Each has
// its own shared block, configuration file and saved faders (see
// dspm_block_name), and the app keeps its pipeline per instance too.

#ifndef ENGINE_INSTANCES_H
#define ENGINE_INSTANCES_H

#include <QString>  // for QString
#include <QVariant> // for QVariant
#include <string>   // for string
#include <vector>   // for vector

struct EngineInstance {
    /// "" for the default engine; else the Windows endpoint GUID ("{...}",
    /// lowercase) or the Linux instance name.
    std::string id;
    /// What a person reads.
    std::string name;
    /// The device is connected (Windows) or the daemon runs (Linux).
    bool available = false;

    bool operator==(const EngineInstance& other) const {
        return id == other.id && name == other.name && available == other.available;
    }
    bool operator!=(const EngineInstance& other) const { return !(*this == other); }
};

namespace EngineInstances {

/// The engines there are, in a stable order. Never empty on Linux (the
/// default daemon is always listed); on Windows empty if DSPMonitor is
/// installed on no device.
std::vector<EngineInstance> list();

/// The instance to pick when none is saved, or the saved one is gone: on
/// Windows the default playback device if DSPMonitor is on it, else the
/// first available one; on Linux the default daemon.
std::string preferred(const std::vector<EngineInstance>& instances);

/// `instance`'s shared block name (see dspm_block_name); "" if unusable.
std::string blockName(const std::string& instance);

/// The configuration file `instance`'s engine reads by default.
std::string configPath(const std::string& instance);

/// Where the app saves impulse responses, created if missing. The engine
/// must be able to read them: on Windows it runs as LOCAL SERVICE, which
/// has no access to the user's profile, so they go next to the configs.
QString impulseResponseDirectory();

/// The settings key for `name` scoped to the current instance:
/// `name` itself for the default one, `instances/<id>/<name>` otherwise.
QString key(const QString& name);
/// The current instance's `name`, else the app-wide one (what every
/// instance shared before each had its own), else `fallback`.
QVariant value(const QString& name, const QVariant& fallback = {});
/// The current instance's `name` only (no app-wide fallback).
QVariant ownValue(const QString& name, const QVariant& fallback = {});
void setValue(const QString& name, const QVariant& value);

/// The instance the app works on (settings scope); see AudioDeviceManager.
const std::string& current();
void setCurrent(const std::string& instance);

} // namespace EngineInstances

#endif // ENGINE_INSTANCES_H
