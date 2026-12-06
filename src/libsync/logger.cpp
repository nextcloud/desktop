/*
 * SPDX-FileCopyrightText: 2018 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2012 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "logger.h"

#include "config.h"

#include <QDir>
#include <QRegularExpression>
#include <QStringList>
#include <QtGlobal>
#include <QTextCodec>
#include <qmetaobject.h>

#include <iostream>

#ifdef ZLIB_FOUND
#include <zlib.h>
#endif

#ifdef Q_OS_WIN
#include <io.h> // for stdout
#endif

using namespace Qt::StringLiterals;

namespace {

constexpr int TemporaryLogRetentionHours = 4;
constexpr int CrashLogSize = 20;
constexpr auto MaxLogLinesCount = 50000;
constexpr auto MaxLogLinesBeforeFlush = 10;

static QtMessageHandler s_originalMessageHandler = nullptr;

static bool compressLog(const QString &originalName, const QString &targetName)
{
#ifdef ZLIB_FOUND
    QFile original(originalName);
    if (!original.open(QIODevice::ReadOnly)) {
        return false;
    }
    auto compressed = gzopen(targetName.toUtf8(), "wb");
    if (!compressed) {
        return false;
    }

    while (!original.atEnd()) {
        auto data = original.read(1024 * 1024);
        auto written = gzwrite(compressed, data.data(), data.size());
        if (written != data.size()) {
            gzclose(compressed);
            return false;
        }
    }
    gzclose(compressed);
    return true;
#else
    return false;
#endif
}

}

namespace OCC {

Q_LOGGING_CATEGORY(lcPermanentLog, "nextcloud.log.permanent")

Logger *Logger::instance()
{
    static Logger log;
    return &log;
}

Logger::Logger(QObject *parent)
    : QObject(parent)
{
    qSetMessagePattern(QStringLiteral("%{time yyyy-MM-dd hh:mm:ss:zzz} [ %{type} %{category} %{file}:%{line} "
                                      "]%{if-debug}\t[ %{function} ]%{endif}:\t%{message}"));
    _crashLog.resize(CrashLogSize);
#ifndef NO_MSG_HANDLER
    s_originalMessageHandler = qInstallMessageHandler([](QtMsgType type, const QMessageLogContext &ctx, const QString &message) {
        Logger::instance()->doLog(type, ctx, message);
    });
#endif
}

Logger::~Logger()
{
    if (_logstream) {
        _logstream->flush();
    }
#ifndef NO_MSG_HANDLER
    qInstallMessageHandler(nullptr);
#endif
}

void Logger::postGuiLog(const QString &title, const QString &message, const GuiNotificationContext &context)
{
    Q_EMIT guiLog(title, message, context);
}

void Logger::postGuiMessage(const QString &title, const QString &message)
{
    Q_EMIT guiMessage(title, message);
}

bool Logger::isLoggingToFile() const
{
    QMutexLocker lock(&_mutex);
    return !_logstream.isNull();
}

void Logger::doLog(QtMsgType type, const QMessageLogContext &ctx, const QString &message)
{
    static long long int linesCounter = 0;
    const auto &msg = qFormatLogMessage(type, ctx, message);
#if defined Q_OS_WIN && ((defined NEXTCLOUD_DEV && NEXTCLOUD_DEV) || defined QT_DEBUG)
    // write logs to Output window of Visual Studio
    {
        const auto msgW = QStringLiteral("%1\n").arg(msg).toStdWString();
        OutputDebugString(msgW.c_str());
    }
#elif defined Q_OS_MACOS && defined QT_DEBUG
    // write logs to Xcode console (stderr)
    {
        std::cerr << msg.toStdString() << std::endl;
    }
#endif
    {
        QMutexLocker lock(&_mutex);

        if (!_logDirectory.isEmpty() && _logstream && linesCounter >= MaxLogLinesCount) {
            linesCounter = 0;
            enterNextLogFileNoLock(_logDirectory, _logExpire, u"nextcloud.log"_s, LogType::Log);
        }
        ++linesCounter;

        _crashLogIndex = (_crashLogIndex + 1) % CrashLogSize;
        _crashLog[_crashLogIndex] = msg;

        if (_logstream) {
            (*_logstream) << msg << "\n";
            ++_linesCounter;
            if (_doFileFlush ||
                _linesCounter >= MaxLogLinesBeforeFlush ||
                type == QtMsgType::QtWarningMsg || type == QtMsgType::QtCriticalMsg || type == QtMsgType::QtFatalMsg) {
                _logstream->flush();
                _linesCounter = 0;
            }
        }
        if (_permanentDeleteLogStream && ctx.category && strcmp(ctx.category, lcPermanentLog().categoryName()) == 0) {
            (*_permanentDeleteLogStream) << msg << "\n";
            _permanentDeleteLogStream->flush();
            if (_permanentDeleteLogFile->size() > 10LL * 1024LL) {
                enterNextLogFileNoLock(_logDirectory, _logExpire, u"permanent_delete.log"_s, LogType::DeleteLog);
            }
        }
        if (type == QtFatalMsg) {
            dumpCrashLog();
            closeNoLock();
            s_originalMessageHandler(type, ctx, message);
        }
    }
    Q_EMIT logWindowLog(msg);
}

void Logger::closeNoLock()
{
    if (_logstream)
    {
        _logstream->flush();
        _logFile->close();
        _logstream.reset();
    }
}

QString Logger::logFile() const
{
    QMutexLocker locker(&_mutex);
    return _logFile ? _logFile->fileName() : QString{};
}

void Logger::setLogFile(const QString &name)
{
    QMutexLocker locker(&_mutex);
    setLogFileNoLock(name, LogType::Log);
}

void Logger::setPermanentDeleteLogFile(const QString &name)
{
    QMutexLocker locker(&_mutex);
    setLogFileNoLock(name, LogType::DeleteLog);
}

void Logger::setLogExpire(int expire)
{
    _logExpire = expire;
}

QString Logger::logDir() const
{
    return _logDirectory;
}

void Logger::setLogDir(const QString &dir)
{
    _logDirectory = dir;
}

void Logger::setLogFlush(bool flush)
{
    _doFileFlush = flush;
}

void Logger::setLogDebug(bool debug)
{
    _logDebug = debug;
    applyLogRules();
}

QString Logger::temporaryFolderLogDirPath() const
{
    return QDir::temp().filePath(QStringLiteral(APPLICATION_SHORTNAME "-logdir"));
}

QString Logger::lastTemporaryLogDir() const
{
    const auto lock = QMutexLocker(&_mutex);
    return _lastTemporaryLogDir;
}

bool Logger::isLoggingToTemporaryFolder() const
{
    const auto lock = QMutexLocker(&_mutex);
    return _temporaryFolderLogDir;
}

QString Logger::explicitLogDir() const
{
    const auto lock = QMutexLocker(&_mutex);
    return _explicitLogDir;
}

QString Logger::configureLogOutput(const QString &logFile, const QString &logDir, int logExpire, bool temporaryFolder, const QString &logDirOverride)
{
    QString explicitLogFile;
    {
        const auto lock = QMutexLocker(&_mutex);
        const auto overrideRequested = !logFile.isEmpty() || !logDirOverride.isEmpty();
        if (!configureLogOverrideNoLock(logFile, logDirOverride, logExpire) && (!overrideRequested || !_logstream)) {
            auto temporaryConfigured = false;
            if (temporaryFolder) {
                const auto temporaryDir = temporaryFolderLogDirPath();
                if (QDir().mkpath(temporaryDir)) {
                    // Restrict access to logs in the temporary folder to the owner.
                    QFile(temporaryDir).setPermissions(QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner);
                    temporaryConfigured = configureLogDirectoryNoLock(temporaryDir, TemporaryLogRetentionHours, true);
                }
            }
            if (!temporaryConfigured && (!temporaryFolder || !_logstream)) {
                configureLogDirectoryNoLock(logDir, logExpire, false);
            }
        }
        explicitLogFile = _explicitLogFile;
    }
    applyLogRules();
    return explicitLogFile;
}

bool Logger::configureLogOverrideNoLock(const QString &logFile, const QString &logDir, int expiry)
{
    const auto sameExplicitFile = _explicitLogFile == logFile && _logstream;
    if (!logFile.isEmpty() && (sameExplicitFile || setLogFileNoLock(logFile, LogType::Log))) {
        _explicitLogFile = logFile;
        _explicitLogDir.clear();
        _logDirectory.clear();
        _logExpire = expiry;
        _temporaryFolderLogDir = false;
        setLogFileNoLock({}, LogType::DeleteLog);
        return true;
    }

    if (!logDir.isEmpty() && configureLogDirectoryNoLock(logDir, expiry, false)) {
        _explicitLogDir = logDir;
        return true;
    }
    return false;
}

bool Logger::configureLogDirectoryNoLock(const QString &directory, int expiry, bool temporary)
{
    if (directory.isEmpty()) {
        setLogFileNoLock({}, LogType::Log);
        setLogFileNoLock({}, LogType::DeleteLog);
    } else if (!enterNextLogFileNoLock(directory, expiry, u"nextcloud.log"_s, LogType::Log)) {
        return false;
    }

    _logDirectory = directory;
    _logExpire = expiry;
    _temporaryFolderLogDir = temporary;
    _explicitLogFile.clear();
    _explicitLogDir.clear();
    if (temporary) {
        _lastTemporaryLogDir = directory;
    }

    if (!directory.isEmpty()) {
        enterNextLogFileNoLock(directory, expiry, u"permanent_delete.log"_s, LogType::DeleteLog);
    }
    return true;
}

void Logger::setLogRules(const QSet<QString> &rules)
{
    _logRules = rules;
    applyLogRules();
}

void Logger::applyLogRules()
{
    const auto debugEnabled = _logDebug || _temporaryFolderLogDir;
    const auto debugValue = debugEnabled ? u"true\n"_s : u"false\n"_s;
    QString rules;
    QTextStream out(&rules);
    out << u"nextcloud.*.debug="_s << debugValue;
    out << u"com.nextcloud.*.debug="_s << debugValue;
    if (debugEnabled) {
        out << u"sync.vfs.openvfs=true\n"_s;
    }

    // Put caller-supplied rules last so they can override the debug defaults.
    for (const auto &rule : _logRules) {
        out << rule << u'\n';
    }
    qDebug() << rules;
    QLoggingCategory::setFilterRules(rules);
}

void Logger::dumpCrashLog()
{
    QFile logFile(QDir::tempPath() + QStringLiteral("/" APPLICATION_NAME "-crash.log"));
    if (logFile.open(QFile::WriteOnly)) {
        QTextStream out(&logFile);
        for (int i = 1; i <= CrashLogSize; ++i) {
            out << _crashLog[(_crashLogIndex + i) % CrashLogSize] << QLatin1Char('\n');
        }
    }
    qDebug() << "crash log written in" << logFile.fileName();
}

bool Logger::enterNextLogFileNoLock(const QString &directory, int expiry, const QString &baseFileName, LogType type)
{
    if (!directory.isEmpty()) {
        QDir dir(directory);
        if (!dir.exists()) {
            dir.mkpath(".");
        }

        // Tentative new log name, will be adjusted if one like this already exists
        const auto now = QDateTime::currentDateTime();
        const auto cLocale = QLocale::c(); // Some system locales generate strings that are incompatible with filesystem
        QString newLogName = cLocale.toString(now, QStringLiteral("yyyyMMdd_HHmm")) + QStringLiteral("_%1").arg(baseFileName);

        // Expire old log files and deal with conflicts
        const auto files = dir.entryList({QStringLiteral("*owncloud.log.*"), QStringLiteral("*%1.*").arg(baseFileName)}, QDir::Files, QDir::Name);
        const auto regexpText = QString{"%1\\.(\\d+).*"}.arg(QRegularExpression::escape(newLogName));
        const auto anchoredPatternRegexpText = QRegularExpression::anchoredPattern(regexpText);
        const QRegularExpression rx(regexpText);
        int maxNumber = -1;
        const auto collidingFileNames = dir.entryList({QStringLiteral("%1.*").arg(newLogName)}, QDir::Files, QDir::Name);
        for (const auto &fileName : collidingFileNames) {
            const auto rxMatch = rx.match(fileName);
            if (rxMatch.hasMatch()) {
                maxNumber = qMax(maxNumber, rxMatch.captured(1).toInt());
            }
        }
        newLogName.append("." + QString::number(maxNumber + 1));

        const auto &currentFile = type == LogType::Log ? _logFile : _permanentDeleteLogFile;
        const auto previousLog = currentFile && !_logDirectory.isEmpty() ? currentFile->fileName() : QString{};
        if (!setLogFileNoLock(dir.filePath(newLogName), type, QIODevice::WriteOnly | QIODevice::NewOnly)) {
            return false;
        }

        for (const auto &s : files) {
            if (expiry > 0) {
                QFileInfo fileInfo(dir.absoluteFilePath(s));
                if (fileInfo.lastModified().addSecs(60 * 60 * expiry) < now) {
                    dir.remove(s);
                }
            }
        }

        // Compress the previous log file. On a restart this can be the most recent
        // log file.
        auto logToCompress = previousLog;
        if (logToCompress.isEmpty() && files.size() > 0 && !files.last().endsWith(".gz")) {
            logToCompress = dir.absoluteFilePath(files.last());
        }
        if (!logToCompress.isEmpty()) {
            QString compressedName = logToCompress + ".gz";
            if (compressLog(logToCompress, compressedName)) {
                QFile::remove(logToCompress);
            } else {
                QFile::remove(compressedName);
            }
        }
        return true;
    }
    return false;
}

bool Logger::setLogFileNoLock(const QString &name, LogType type, QIODevice::OpenMode openMode)
{
    auto &file = type == LogType::Log ? _logFile : _permanentDeleteLogFile;
    auto &stream = type == LogType::Log ? _logstream : _permanentDeleteLogStream;

    if (name.isEmpty()) {
        stream.reset();
        file.reset();
        return true;
    }

    auto replacement = std::make_unique<QFile>();
    const auto standardOutput = name == u"-"_s;
    if (!standardOutput) {
        replacement->setFileName(name);
    }
    const auto opened = standardOutput ? replacement->open(stdout, openMode) : replacement->open(openMode);
    if (!opened) {
        if (!_didShowLogWriteError) {
            _didShowLogWriteError = true;
            //: %1 is the path of the log file the client could not open.
            const auto message = tr("<nobr>File \"%1\"<br/>cannot be opened for writing.<br/><br/>"
                                    "The log output <b>cannot</b> be saved!</nobr>")
                                     .arg(name);
            postGuiMessage(tr("Error"), message);
        }
        return false;
    }

    _didShowLogWriteError = false;
    stream.reset();
    file = std::move(replacement);
    stream.reset(new QTextStream(file.get()));
    return true;
}

void Logger::enterNextLogFile(const QString &baseFileName, LogType type)
{
    QMutexLocker locker(&_mutex);
    enterNextLogFileNoLock(_logDirectory, _logExpire, baseFileName, type);
}

} // namespace OCC
