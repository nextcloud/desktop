/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "logger.h"

#include <QDir>
#include <QFile>
#include <QLoggingCategory>
#include <QScopeGuard>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTest>

#include <array>
#include <memory>
#include <optional>
#include <utility>
#include <vector>

using namespace Qt::StringLiterals;
using namespace OCC;

namespace
{

// Same category name as OCC::lcPermanentLog, which the logger routes into the permanent delete log.
Q_LOGGING_CATEGORY(lcTestPermanentLog, "nextcloud.log.permanent")

constexpr auto MainLogBaseFileName = "nextcloud.log"_L1;
constexpr auto PermanentDeleteLogBaseFileName = "permanent_delete.log"_L1;

// QDir::tempPath() reads TMPDIR on Unix and TMP on Windows.
constexpr std::array TemporaryDirEnvironmentVariables{"TMPDIR", "TMP"};

QByteArray readFile(const QString &path)
{
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly)) {
        return {};
    }
    return file.readAll();
}

}

class TestLogger : public QObject
{
    Q_OBJECT

    std::unique_ptr<QTemporaryDir> _tempDir;

    [[nodiscard]] QString logDirPath() const
    {
        return _tempDir->filePath(u"logs"_s);
    }

    [[nodiscard]] bool hasLogFile(QLatin1StringView baseFileName) const
    {
        return !QDir(logDirPath()).entryList({u"*%1.*"_s.arg(baseFileName)}, QDir::Files).isEmpty();
    }

    [[nodiscard]] QByteArray permanentDeleteLogContent() const
    {
        const QDir dir(logDirPath());
        QByteArray content;
        const auto files = dir.entryList({u"*%1.*"_s.arg(PermanentDeleteLogBaseFileName)}, QDir::Files);
        for (const auto &fileName : files) {
            content += readFile(dir.filePath(fileName));
        }
        return content;
    }

    static void enterNextLogFiles()
    {
        Logger::instance()->enterNextLogFile(MainLogBaseFileName, Logger::LogType::Log);
        Logger::instance()->enterNextLogFile(PermanentDeleteLogBaseFileName, Logger::LogType::DeleteLog);
    }

private Q_SLOTS:
    void initTestCase()
    {
        QStandardPaths::setTestModeEnabled(true);
        Logger::instance()->setLogFlush(true);
    }

    void init()
    {
        _tempDir = std::make_unique<QTemporaryDir>();
        QVERIFY(_tempDir->isValid());
        Logger::instance()->setLogDir(logDirPath());
    }

    void cleanup()
    {
        auto logger = Logger::instance();
        logger->setLogDir({});
        logger->setLogToFileForced(false);
        logger->setLogToFile(true);
        logger->setLogFile({});
        logger->setPermanentDeleteLogFile({});
        _tempDir.reset();
    }

    void enabledSettingWritesLogFiles()
    {
        enterNextLogFiles();
        qInfo() << "written-with-default-setting";

        QVERIFY(Logger::instance()->isLoggingToFile());
        QVERIFY(readFile(Logger::instance()->logFile()).contains("written-with-default-setting"));
        QVERIFY(hasLogFile(MainLogBaseFileName));
        QVERIFY(hasLogFile(PermanentDeleteLogBaseFileName));
    }

    void disabledSettingWritesOnlyThePermanentDeleteLog()
    {
        Logger::instance()->setLogToFile(false);

        enterNextLogFiles();
        qInfo() << "must-not-be-written";
        qCInfo(lcTestPermanentLog) << "deletion-recorded-with-setting-off";

        QVERIFY(!Logger::instance()->isLoggingToFile());
        QVERIFY(!hasLogFile(MainLogBaseFileName));
        QVERIFY(permanentDeleteLogContent().contains("deletion-recorded-with-setting-off"));
    }

    void disabledSettingIgnoresAnExplicitLogFile()
    {
        Logger::instance()->setLogToFile(false);
        const auto logFilePath = _tempDir->filePath(u"explicit.log"_s);

        Logger::instance()->setLogFile(logFilePath);
        qInfo() << "must-not-be-written";

        QVERIFY(!Logger::instance()->isLoggingToFile());
        QVERIFY(!QFile::exists(logFilePath));
    }

    void forcedLoggingOverridesDisabledSetting()
    {
        Logger::instance()->setLogToFileForced(true);
        Logger::instance()->setLogToFile(false);

        enterNextLogFiles();
        qInfo() << "written-because-forced";

        QVERIFY(Logger::instance()->isLoggingToFile());
        QVERIFY(readFile(Logger::instance()->logFile()).contains("written-because-forced"));
    }

    void forcedLoggingWritesExplicitLogFileWhenSettingIsDisabled()
    {
        Logger::instance()->setLogToFile(false);
        Logger::instance()->setLogToFileForced(true);
        const auto logFilePath = _tempDir->filePath(u"explicit.log"_s);

        Logger::instance()->setLogFile(logFilePath);
        qInfo() << "written-to-explicit-file";

        QVERIFY(readFile(logFilePath).contains("written-to-explicit-file"));
    }

    void disablingSettingClosesOpenLogFile()
    {
        enterNextLogFiles();
        const auto logFilePath = Logger::instance()->logFile();
        qInfo() << "written-before-disabling";

        Logger::instance()->setLogToFile(false);
        qInfo() << "written-after-disabling";
        qCInfo(lcTestPermanentLog) << "deletion-recorded-after-disabling";

        QVERIFY(!Logger::instance()->isLoggingToFile());
        const auto content = readFile(logFilePath);
        QVERIFY(content.contains("written-before-disabling"));
        QVERIFY(!content.contains("written-after-disabling"));
        QVERIFY(permanentDeleteLogContent().contains("deletion-recorded-after-disabling"));
    }

    void reenablingSettingStartsNewLogFile()
    {
        enterNextLogFiles();
        const auto previousLogFilePath = Logger::instance()->logFile();
        Logger::instance()->setLogToFile(false);

        Logger::instance()->setLogToFile(true);
        qInfo() << "written-after-reenabling";

        QVERIFY(Logger::instance()->isLoggingToFile());
        QVERIFY(Logger::instance()->logFile() != previousLogFilePath);
        QVERIFY(readFile(Logger::instance()->logFile()).contains("written-after-reenabling"));
    }

    void endingForcedLoggingAppliesDisabledSetting()
    {
        Logger::instance()->setLogToFileForced(true);
        Logger::instance()->setLogToFile(false);
        enterNextLogFiles();
        QVERIFY(Logger::instance()->isLoggingToFile());

        Logger::instance()->setLogToFileForced(false);

        QVERIFY(!Logger::instance()->isLoggingToFile());
    }

    void temporaryFolderLoggingOverridesDisabledSetting()
    {
        auto logger = Logger::instance();
        std::vector<std::pair<const char *, std::optional<QByteArray>>> previousEnvironment;
        for (const auto name : TemporaryDirEnvironmentVariables) {
            previousEnvironment.emplace_back(name, qEnvironmentVariableIsSet(name) ? std::optional{qgetenv(name)} : std::nullopt);
            qputenv(name, QFile::encodeName(_tempDir->path()));
        }
        const auto restore = qScopeGuard([&previousEnvironment, logger] {
            for (const auto &[name, value] : previousEnvironment) {
                if (value) {
                    qputenv(name, *value);
                } else {
                    qunsetenv(name);
                }
            }
            logger->setLogDebug(false);
        });
        logger->setLogToFile(false);

        logger->setupTemporaryFolderLogDir();
        logger->enterNextLogFile(MainLogBaseFileName, Logger::LogType::Log);
        qInfo() << "written-to-temporary-folder";

        QVERIFY(logger->logFile().startsWith(logger->temporaryFolderLogDirPath()));
        QVERIFY(readFile(logger->logFile()).contains("written-to-temporary-folder"));

        logger->disableTemporaryFolderLogDir();

        QVERIFY(!logger->isLoggingToFile());
    }
};

QTEST_GUILESS_MAIN(TestLogger)
#include "testlogger.moc"
