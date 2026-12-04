/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "configfile.h"
#include "logbrowser.h"
#include "logger.h"

#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QLoggingCategory>
#include <QTemporaryDir>
#include <QTest>

using namespace OCC;
using namespace Qt::StringLiterals;

namespace
{

constexpr int LogRetentionHours = 48;

bool isDebugEnabled(const char *categoryName)
{
    const QLoggingCategory category(categoryName, QtInfoMsg);
    return category.isDebugEnabled();
}

bool nextcloudDebugEnabled()
{
    return isDebugEnabled("nextcloud.sync.something");
}

}

class TestLoggerDebug : public QObject
{
    Q_OBJECT

    QTemporaryDir _tempDir;

private Q_SLOTS:
    void initTestCase()
    {
        QVERIFY(_tempDir.isValid());
        // QDir::tempPath() reads TMPDIR on Unix and TMP on Windows; this keeps the temporary
        // folder log dir away from the one a running client uses.
        qputenv("TMPDIR", QFile::encodeName(_tempDir.path()));
        qputenv("TMP", QFile::encodeName(_tempDir.path()));
        QCOMPARE(QDir::temp().canonicalPath(), QDir(_tempDir.path()).canonicalPath());
    }

    void init()
    {
        Logger::instance()->setLogRules({});
        QVERIFY(!nextcloudDebugEnabled());
    }

    void cleanup()
    {
        auto logger = Logger::instance();
        logger->configureLogOutput({}, {}, LogRetentionHours, false);
        logger->setLogDebug(false);
        logger->setLogFlush(false);
        logger->setLogRules({});
    }

    void testDisablingDebugTurnsOffCategories()
    {
        auto logger = Logger::instance();

        logger->setLogDebug(true);
        QVERIFY(logger->logDebug());
        QVERIFY(nextcloudDebugEnabled());
        QVERIFY(isDebugEnabled("sync.vfs.openvfs"));

        logger->setLogDebug(false);
        QVERIFY(!logger->logDebug());
        QVERIFY(!nextcloudDebugEnabled());
        QVERIFY(!isDebugEnabled("sync.vfs.openvfs"));
    }

    void testDefaultDebugCategoriesFollowSetting_data()
    {
        QTest::addColumn<QByteArray>("categoryName");
        QTest::newRow("current prefix") << QByteArray("nextcloud.gui.systray");
        QTest::newRow("legacy prefix") << QByteArray("com.nextcloud.sharemodel");
    }

    void testDefaultDebugCategoriesFollowSetting()
    {
        QFETCH(QByteArray, categoryName);
        const auto category = QLoggingCategory(categoryName.constData());
        auto logger = Logger::instance();

        logger->setLogDebug(true);
        QVERIFY(category.isDebugEnabled());

        logger->setLogDebug(false);
        QVERIFY(!category.isDebugEnabled());
        QVERIFY(category.isInfoEnabled());

        logger->configureLogOutput({}, {}, LogRetentionHours, true);
        QVERIFY(category.isDebugEnabled());

        logger->configureLogOutput({}, {}, LogRetentionHours, false);
        QVERIFY(!category.isDebugEnabled());
        QVERIFY(category.isInfoEnabled());
    }

    void testDisablingDebugKeepsOtherRules()
    {
        auto logger = Logger::instance();
        logger->addLogRule({u"sync.httplogger=true"_s, u"nextcloud.sync.explicit-debug.debug=true"_s});

        logger->setLogDebug(true);
        logger->setLogDebug(false);

        QVERIFY(!nextcloudDebugEnabled());
        QVERIFY(isDebugEnabled("sync.httplogger"));
        QVERIFY(isDebugEnabled("nextcloud.sync.explicit-debug"));
    }

    void testDisablingDebugTwiceIsHarmless()
    {
        auto logger = Logger::instance();
        logger->addLogRule({QStringLiteral("sync.httplogger=true")});

        logger->setLogDebug(false);
        logger->setLogDebug(false);

        QVERIFY(!nextcloudDebugEnabled());
        QVERIFY(isDebugEnabled("sync.httplogger"));
    }

    void testDisablingTemporaryFolderLogDirTurnsOffDebug()
    {
        auto logger = Logger::instance();

        logger->configureLogOutput({}, {}, LogRetentionHours, true);
        QVERIFY(nextcloudDebugEnabled());

        logger->configureLogOutput({}, {}, LogRetentionHours, false);
        QVERIFY(!nextcloudDebugEnabled());
        QVERIFY(!isDebugEnabled("sync.vfs.openvfs"));
    }

    void testReenablingTemporaryFolderLogging_data()
    {
        QTest::addColumn<bool>("requestedDebug");
        QTest::newRow("debug off") << false;
        QTest::newRow("debug requested") << true;
    }

    void testReenablingTemporaryFolderLogging()
    {
        QFETCH(bool, requestedDebug);
        auto logger = Logger::instance();
        const auto regularLogDir = _tempDir.filePath(u"regular-logs"_s);
        logger->setLogDebug(requestedDebug);
        logger->setLogFlush(true);

        logger->configureLogOutput({}, regularLogDir, LogRetentionHours, false);
        QCOMPARE(QFileInfo(logger->logFile()).absolutePath(), regularLogDir);

        QFile retainedLog(QDir(regularLogDir).filePath(u"older_nextcloud.log.0"_s));
        QVERIFY(retainedLog.open(QIODevice::WriteOnly));
        QVERIFY(retainedLog.setFileTime(QDateTime::currentDateTime().addDays(-1), QFileDevice::FileModificationTime));
        retainedLog.close();

        logger->configureLogOutput({}, regularLogDir, LogRetentionHours, true);
        QCOMPARE(QFileInfo(logger->logFile()).absolutePath(), logger->temporaryFolderLogDirPath());
        QVERIFY(nextcloudDebugEnabled());

        logger->configureLogOutput({}, regularLogDir, LogRetentionHours, false);
        QVERIFY(logger->isLoggingToFile());
        QCOMPARE(logger->logDir(), regularLogDir);
        QCOMPARE(QFileInfo(logger->logFile()).absolutePath(), regularLogDir);
        QCOMPARE(nextcloudDebugEnabled(), requestedDebug);
        QVERIFY(retainedLog.exists());

        const auto message = u"Message after restoring regular logging"_s;
        logger->doLog(QtInfoMsg, QMessageLogContext(), message);
        QFile restoredLog(logger->logFile());
        QVERIFY(restoredLog.open(QIODevice::ReadOnly));
        QVERIFY(restoredLog.readAll().contains(message.toUtf8()));
        restoredLog.close();

        logger->configureLogOutput({}, regularLogDir, LogRetentionHours, true);
        QVERIFY(logger->isLoggingToFile());
        QCOMPARE(QFileInfo(logger->logFile()).absolutePath(), logger->temporaryFolderLogDirPath());
        QVERIFY(nextcloudDebugEnabled());
    }

    void testFailedDestinationSwitchKeepsCurrentLog()
    {
        auto logger = Logger::instance();
        const auto blockedPath = _tempDir.filePath(u"blocked-directory"_s);
        QFile blocker(blockedPath);
        QVERIFY(blocker.open(QIODevice::WriteOnly));
        blocker.close();

        logger->configureLogOutput({}, {}, LogRetentionHours, true);
        const auto activeLogFile = logger->logFile();
        const auto activeLogDir = logger->logDir();
        QVERIFY(logger->isLoggingToFile());

        logger->configureLogOutput({}, blockedPath, LogRetentionHours, false);

        QVERIFY(logger->isLoggingToFile());
        QCOMPARE(logger->logFile(), activeLogFile);
        QCOMPARE(logger->logDir(), activeLogDir);
        QVERIFY(nextcloudDebugEnabled());
    }

    void testRejectedExplicitFileFallsBackToTemporaryLogging()
    {
        auto logger = Logger::instance();
        const auto invalidLogFile = _tempDir.filePath(u"missing-parent/explicit.log"_s);
        QVERIFY(logger->configureLogOutput(invalidLogFile, {}, LogRetentionHours, true).isEmpty());

        QVERIFY(logger->isLoggingToFile());
        QCOMPARE(logger->logDir(), logger->temporaryFolderLogDirPath());
        QVERIFY(nextcloudDebugEnabled());
    }

    void testRejectedExplicitDirectoryFallsBackToTemporaryLogging()
    {
        auto logger = Logger::instance();
        QFile blockedDirectory(_tempDir.filePath(u"blocked-override"_s));
        QVERIFY(blockedDirectory.open(QIODevice::WriteOnly));
        blockedDirectory.close();

        logger->configureLogOutput({}, {}, LogRetentionHours, true, blockedDirectory.fileName());

        QVERIFY(logger->isLoggingToFile());
        QCOMPARE(logger->logDir(), logger->temporaryFolderLogDirPath());
        QVERIFY(logger->explicitLogDir().isEmpty());
        QVERIFY(nextcloudDebugEnabled());
    }

    void testRejectedExplicitDirectoryKeepsCurrentOutput_data()
    {
        QTest::addColumn<bool>("hasExplicitDirectory");
        QTest::newRow("configured directory") << false;
        QTest::newRow("accepted directory override") << true;
    }

    void testRejectedExplicitDirectoryKeepsCurrentOutput()
    {
        QFETCH(bool, hasExplicitDirectory);
        auto logger = Logger::instance();
        const auto regularLogDir = _tempDir.filePath(u"regular-after-override"_s);
        const auto explicitLogDir = hasExplicitDirectory ? _tempDir.filePath(u"accepted-override"_s) : QString{};
        logger->configureLogOutput({}, regularLogDir, LogRetentionHours, hasExplicitDirectory, explicitLogDir);
        const auto activeLogFile = logger->logFile();
        QCOMPARE(logger->explicitLogDir(), explicitLogDir);
        QCOMPARE(logger->logDir(), hasExplicitDirectory ? explicitLogDir : regularLogDir);
        QVERIFY(!logger->isLoggingToTemporaryFolder());

        QFile blockedDirectory(_tempDir.filePath(u"rejected-override"_s));
        QVERIFY(blockedDirectory.open(QIODevice::WriteOnly));
        blockedDirectory.close();
        logger->configureLogOutput({}, regularLogDir, LogRetentionHours, true, blockedDirectory.fileName());

        QCOMPARE(logger->logFile(), activeLogFile);
        QCOMPARE(logger->explicitLogDir(), explicitLogDir);
        const auto message = u"Written after rejecting a directory override"_s;
        logger->setLogFlush(true);
        logger->doLog(QtInfoMsg, QMessageLogContext(), message);
        QFile activeLog(activeLogFile);
        QVERIFY(activeLog.open(QIODevice::ReadOnly));
        QVERIFY(activeLog.readAll().contains(message.toUtf8()));
    }

    void testExplicitFileTakesPrecedenceOverTemporaryLogging()
    {
        auto logger = Logger::instance();
        const auto logFile = _tempDir.filePath(u"explicit.log"_s);
        const auto regularLogDir = _tempDir.filePath(u"regular-logs"_s);

        logger->configureLogOutput({}, regularLogDir, LogRetentionHours, true);
        QVERIFY(nextcloudDebugEnabled());

        QCOMPARE(logger->configureLogOutput(logFile, regularLogDir, LogRetentionHours, true), logFile);
        QVERIFY(logger->isLoggingToFile());
        QCOMPARE(logger->logFile(), logFile);
        QVERIFY(logger->logDir().isEmpty());
        QVERIFY(!nextcloudDebugEnabled());

        logger->setLogFlush(true);
        const auto message = u"Written before reapplying the explicit destination"_s;
        logger->doLog(QtInfoMsg, QMessageLogContext(), message);
        QCOMPARE(logger->configureLogOutput(logFile, regularLogDir, LogRetentionHours, true), logFile);
        QFile explicitLog(logFile);
        QVERIFY(explicitLog.open(QIODevice::ReadOnly));
        QVERIFY(explicitLog.readAll().contains(message.toUtf8()));
    }

    void testLogBrowserShowsEffectiveTemporaryLogging()
    {
        QVERIFY(ConfigFile::setConfDir(_tempDir.filePath(u"profile"_s)));
        ConfigFile().setAutomaticLogDir(true);
        auto logger = Logger::instance();
        const auto regularLogDir = _tempDir.filePath(u"regular-dialog-logs"_s);

        logger->configureLogOutput({}, regularLogDir, LogRetentionHours, false);
        LogBrowser regularBrowser;
        const auto regularCheckbox = regularBrowser.findChild<QCheckBox *>();
        QVERIFY(regularCheckbox);
        QVERIFY(!regularCheckbox->isChecked());
        QVERIFY(ConfigFile().automaticLogDir());

        logger->configureLogOutput({}, regularLogDir, LogRetentionHours, true);
        LogBrowser temporaryBrowser;
        const auto temporaryCheckbox = temporaryBrowser.findChild<QCheckBox *>();
        QVERIFY(temporaryCheckbox);
        QVERIFY(temporaryCheckbox->isChecked());
    }

    void testDisablingTemporaryFolderLogDirKeepsRequestedDebug()
    {
        auto logger = Logger::instance();
        logger->setLogDebug(true);

        logger->configureLogOutput({}, {}, LogRetentionHours, true);
        logger->configureLogOutput({}, {}, LogRetentionHours, false);

        QVERIFY(logger->logDebug());
        QVERIFY(nextcloudDebugEnabled());
    }

    void testTemporaryFolderLogDirKeepsDebugWhenDebugIsSetOff()
    {
        auto logger = Logger::instance();
        logger->configureLogOutput({}, {}, LogRetentionHours, true);

        logger->setLogDebug(false);

        QVERIFY(nextcloudDebugEnabled());
    }
};

QTEST_MAIN(TestLoggerDebug)
#include "testloggerdebug.moc"
