/*
 * SPDX-FileCopyrightText: 2018 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2012 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef LOGGER_H
#define LOGGER_H

#include <QObject>
#include <QList>
#include <QDateTime>
#include <QFile>
#include <QTextStream>
#include <QRecursiveMutex>

#include <memory>

#include "common/utility.h"
#include "guinotificationcontext.h"
#include "owncloudlib.h"

namespace OCC {

/**
 * @brief The Logger class
 * @ingroup libsync
 */
class OWNCLOUDSYNC_EXPORT Logger : public QObject
{
    Q_OBJECT
public:
    enum class LogType {
        Log,
        DeleteLog,
    };
    Q_ENUM(LogType)

    [[nodiscard]] bool isLoggingToFile() const;

    void doLog(QtMsgType type, const QMessageLogContext &ctx, const QString &message);

    static Logger *instance();

    void postGuiLog(const QString &title, const QString &message, const OCC::GuiNotificationContext &context = {});
    void postGuiMessage(const QString &title, const QString &message);

    [[nodiscard]] QString logFile() const;
    void setLogFile(const QString &name);

    void setPermanentDeleteLogFile(const QString &name);

    void setLogExpire(int expire);

    [[nodiscard]] QString logDir() const;
    void setLogDir(const QString &dir);

    void setLogFlush(bool flush);

    [[nodiscard]] bool logDebug() const
    {
        return _logDebug;
    }
    /** Enables or disables debug messages for the client's logging categories.
     *
     * They stay enabled while the temporary folder log dir is set up.
     */
    void setLogDebug(bool debug);

    /** Returns where the automatic logdir would be */
    [[nodiscard]] QString temporaryFolderLogDirPath() const;

    [[nodiscard]] QString lastTemporaryLogDir() const;
    [[nodiscard]] bool isLoggingToTemporaryFolder() const;
    [[nodiscard]] QString explicitLogDir() const;

    // Returns the active explicit file, or an empty string when using directory logging.
    QString configureLogOutput(const QString &logFile, const QString &logDir, int logExpire, bool temporaryFolder, const QString &logDirOverride = {});

    void addLogRule(const QSet<QString> &rules) {
        setLogRules(_logRules + rules);
    }
    void removeLogRule(const QSet<QString> &rules) {
        setLogRules(_logRules - rules);
    }
    void setLogRules(const QSet<QString> &rules);

Q_SIGNALS:
    void logWindowLog(const QString &);

    void guiLog(const QString &title, const QString &message, const OCC::GuiNotificationContext &context);
    void guiMessage(const QString &, const QString &);

public Q_SLOTS:
    void enterNextLogFile(const QString &baseFileName, OCC::Logger::LogType type);

private:
    Logger(QObject *parent = nullptr);
    ~Logger() override;

    void closeNoLock();
    void dumpCrashLog();
    bool configureLogOverrideNoLock(const QString &logFile, const QString &logDir, int expiry);
    bool configureLogDirectoryNoLock(const QString &directory, int expiry, bool temporary);
    bool enterNextLogFileNoLock(const QString &directory, int expiry, const QString &baseFileName, LogType type);
    bool setLogFileNoLock(const QString &name, LogType type, QIODevice::OpenMode openMode = QIODevice::WriteOnly);
    void applyLogRules();

    std::unique_ptr<QFile> _logFile;
    bool _doFileFlush = false;
    int _linesCounter = 0;
    int _logExpire = 0;
    bool _logDebug = false;
    QScopedPointer<QTextStream> _logstream;
    mutable QRecursiveMutex _mutex;
    QString _logDirectory;
    QString _explicitLogFile;
    QString _explicitLogDir;
    QString _lastTemporaryLogDir;
    bool _temporaryFolderLogDir = false;
    QSet<QString> _logRules;
    QVector<QString> _crashLog;
    int _crashLogIndex = 0;
    std::unique_ptr<QFile> _permanentDeleteLogFile;
    QScopedPointer<QTextStream> _permanentDeleteLogStream;
    bool _didShowLogWriteError = false;
};

} // namespace OCC

#endif // LOGGER_H
