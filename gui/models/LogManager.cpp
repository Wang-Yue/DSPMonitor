#include "models/LogManager.h"

#include "engine/EngineLink.h" // for EngineLink

#include <QMetaObject> // for QMetaObject
#include <QMetaType>   // for qRegisterMetaType
#include <QSettings>   // for QSettings
#include <QVariant>    // for QVariant
#include <Qt>          // for ConnectionType
#include <cstdio>      // for fprintf
#include <string>      // for string, basic_string

QString logLevelToString(LogLevel level) {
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

LogLevel stringToLogLevel(const QString& str) {
    QString u = str.toUpper();
    if (u == "OFF")
        return LogLevel::Off;
    if (u == "ERROR")
        return LogLevel::Error;
    if (u == "WARN" || u == "WARNING")
        return LogLevel::Warn;
    if (u == "DEBUG")
        return LogLevel::Debug;
    if (u == "TRACE")
        return LogLevel::Trace;
    return LogLevel::Info;
}

LogManager::LogManager(QObject* parent) : QObject(parent) {
    qRegisterMetaType<LogEntry>("LogEntry");
    QSettings settings;
    if (settings.contains("selectedLogLevel")) {
        m_logLevel = stringToLogLevel(settings.value("selectedLogLevel").toString());
    }
    EngineLink::setLogCallback(
        [this](const std::string& level, const std::string& label, const std::string& message, int64_t timeMs) {
            LogLevel lvl = stringToLogLevel(QString::fromStdString(level));
            if (m_logLevel == LogLevel::Off || lvl > m_logLevel) {
                return;
            }
            QDateTime timestamp = timeMs > 0 ? QDateTime::fromMSecsSinceEpoch(timeMs) : QDateTime();
            onEngineLog(lvl, QString::fromUtf8(label), QString::fromUtf8(message), timestamp);
        });
}

LogManager::~LogManager() {
    EngineLink::setLogCallback(nullptr);
}

LogManager* LogManager::instance() {
    static LogManager instance;
    return &instance;
}

void LogManager::setEngine(EngineLink* engine) {
    m_engine = engine;
    if (m_engine) {
        m_engine->setLogLevel(logLevelToString(m_logLevel).toLower().toStdString());
    }
}

void LogManager::setLogLevel(LogLevel level) {
    m_logLevel = level;
    QSettings settings;
    settings.setValue("selectedLogLevel", logLevelToString(m_logLevel));
    if (m_engine) {
        m_engine->setLogLevel(logLevelToString(m_logLevel).toLower().toStdString());
    }
}

void LogManager::appendLog(LogLevel level, const QString& message) {
    if (m_logLevel == LogLevel::Off || level > m_logLevel) {
        return;
    }
    appendLog(LogEntry{QDateTime::currentDateTime(), level, message});
}

void LogManager::appendLog(const LogEntry& entry) {
    if (m_logLevel == LogLevel::Off || entry.level > m_logLevel) {
        return;
    }
    {
        std::lock_guard<std::mutex> lock(m_mutex);
        m_entries.push_back(entry);
        while (m_entries.size() > m_maxEntries) {
            m_entries.pop_front();
        }
    }
    // Also to stderr, for running from a terminal.
    std::fprintf(stderr, "[%s] %s\n", logLevelToString(entry.level).toUpper().toUtf8().constData(),
                 entry.message.toUtf8().constData());
    std::fflush(stderr);
    emit logAppended(entry);
}

void LogManager::appendLog(const QString& message) {
    appendLog(LogLevel::Info, message);
}

void LogManager::onEngineLog(LogLevel level, const QString& component, const QString& message,
                             const QDateTime& timestamp) {
    if (m_logLevel == LogLevel::Off || level > m_logLevel) {
        return;
    }
    QString fullMsg;
    if (!component.isEmpty()) {
        fullMsg = QString("[%1] %2").arg(component, message);
    } else {
        fullMsg = message;
    }
    LogEntry entry{timestamp.isValid() ? timestamp : QDateTime::currentDateTime(), level, std::move(fullMsg)};
    QMetaObject::invokeMethod(this, [this, entry = std::move(entry)]() { appendLog(entry); }, Qt::QueuedConnection);
}

std::vector<LogEntry> LogManager::logs() const {
    std::lock_guard<std::mutex> lock(m_mutex);
    return std::vector<LogEntry>(m_entries.begin(), m_entries.end());
}

void LogManager::clear() {
    {
        std::lock_guard<std::mutex> lock(m_mutex);
        m_entries.clear();
    }
    emit logsCleared();
}

namespace AppLogger {
void log(LogLevel level, const QString& component, const QString& message) {
    QString formatted;
    if (!component.isEmpty()) {
        formatted = QString("[%1] %2").arg(component, message);
    } else {
        formatted = QString("%1").arg(message);
    }
    if (LogManager::instance()) {
        LogManager::instance()->appendLog(level, formatted);
    }
}

void info(const QString& component, const QString& message) {
    log(LogLevel::Info, component, message);
}

void warn(const QString& component, const QString& message) {
    log(LogLevel::Warn, component, message);
}

void error(const QString& component, const QString& message) {
    log(LogLevel::Error, component, message);
}

void debug(const QString& component, const QString& message) {
    log(LogLevel::Debug, component, message);
}

void trace(const QString& component, const QString& message) {
    log(LogLevel::Trace, component, message);
}
} // namespace AppLogger
