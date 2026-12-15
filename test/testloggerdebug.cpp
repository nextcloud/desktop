/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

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
    }

    void init()
    {
        Logger::instance()->setLogRules({});
        QVERIFY(!nextcloudDebugEnabled());
    }

    void cleanup()
    {
        auto logger = Logger::instance();
        logger->configureLogOutput({}, {}, LogRetentionHours);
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

    void testRegularLoggingPreservesDebugAndRetention_data()
    {
        QTest::addColumn<bool>("requestedDebug");
        QTest::newRow("debug off") << false;
        QTest::newRow("debug requested") << true;
    }

    void testRegularLoggingPreservesDebugAndRetention()
    {
        QFETCH(bool, requestedDebug);
        auto logger = Logger::instance();
        const auto regularLogDir = _tempDir.filePath(u"regular-logs"_s);
        logger->setLogDebug(requestedDebug);
        logger->setLogFlush(true);

        logger->configureLogOutput({}, regularLogDir, LogRetentionHours);
        QCOMPARE(QFileInfo(logger->logFile()).absolutePath(), regularLogDir);

        QFile retainedLog(QDir(regularLogDir).filePath(u"older_nextcloud.log.0"_s));
        QVERIFY(retainedLog.open(QIODevice::WriteOnly));
        QVERIFY(retainedLog.setFileTime(QDateTime::currentDateTime().addDays(-1), QFileDevice::FileModificationTime));
        retainedLog.close();

        logger->configureLogOutput({}, regularLogDir, LogRetentionHours);
        QVERIFY(logger->isLoggingToFile());
        QCOMPARE(logger->logDir(), regularLogDir);
        QCOMPARE(QFileInfo(logger->logFile()).absolutePath(), regularLogDir);
        QCOMPARE(nextcloudDebugEnabled(), requestedDebug);
        QVERIFY(retainedLog.exists());

        const auto message = u"Message after log rotation"_s;
        logger->doLog(QtInfoMsg, QMessageLogContext(), message);
        QFile rotatedLog(logger->logFile());
        QVERIFY(rotatedLog.open(QIODevice::ReadOnly));
        QVERIFY(rotatedLog.readAll().contains(message.toUtf8()));
    }

    void testFailedDestinationSwitchKeepsCurrentLog()
    {
        auto logger = Logger::instance();
        const auto blockedPath = _tempDir.filePath(u"blocked-directory"_s);
        QFile blocker(blockedPath);
        QVERIFY(blocker.open(QIODevice::WriteOnly));
        blocker.close();

        logger->setLogDebug(true);
        logger->configureLogOutput({}, _tempDir.filePath(u"active"_s), LogRetentionHours);
        const auto activeLogFile = logger->logFile();
        const auto activeLogDir = logger->logDir();
        QVERIFY(logger->isLoggingToFile());

        logger->configureLogOutput({}, blockedPath, LogRetentionHours);

        QVERIFY(logger->isLoggingToFile());
        QCOMPARE(logger->logFile(), activeLogFile);
        QCOMPARE(logger->logDir(), activeLogDir);
        QVERIFY(nextcloudDebugEnabled());
    }

    void testRejectedExplicitFileFallsBackToConfiguredDirectory()
    {
        auto logger = Logger::instance();
        const auto invalidLogFile = _tempDir.filePath(u"missing-parent/explicit.log"_s);
        const auto regularLogDir = _tempDir.filePath(u"file-fallback"_s);
        QVERIFY(logger->configureLogOutput(invalidLogFile, regularLogDir, LogRetentionHours).isEmpty());

        QVERIFY(logger->isLoggingToFile());
        QCOMPARE(logger->logDir(), regularLogDir);
        QVERIFY(!nextcloudDebugEnabled());
    }

    void testRejectedExplicitDirectoryFallsBackToConfiguredDirectory()
    {
        auto logger = Logger::instance();
        QFile blockedDirectory(_tempDir.filePath(u"blocked-override"_s));
        QVERIFY(blockedDirectory.open(QIODevice::WriteOnly));
        blockedDirectory.close();

        const auto regularLogDir = _tempDir.filePath(u"directory-fallback"_s);
        logger->configureLogOutput({}, regularLogDir, LogRetentionHours, blockedDirectory.fileName());

        QVERIFY(logger->isLoggingToFile());
        QCOMPARE(logger->logDir(), regularLogDir);
        QVERIFY(logger->explicitLogDir().isEmpty());
        QVERIFY(!nextcloudDebugEnabled());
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
        logger->configureLogOutput({}, regularLogDir, LogRetentionHours, explicitLogDir);
        const auto activeLogFile = logger->logFile();
        QCOMPARE(logger->explicitLogDir(), explicitLogDir);
        QCOMPARE(logger->logDir(), hasExplicitDirectory ? explicitLogDir : regularLogDir);

        QFile blockedDirectory(_tempDir.filePath(u"rejected-override"_s));
        QVERIFY(blockedDirectory.open(QIODevice::WriteOnly));
        blockedDirectory.close();
        logger->configureLogOutput({}, regularLogDir, LogRetentionHours, blockedDirectory.fileName());

        QCOMPARE(logger->logFile(), activeLogFile);
        QCOMPARE(logger->explicitLogDir(), explicitLogDir);
        const auto message = u"Written after rejecting a directory override"_s;
        logger->setLogFlush(true);
        logger->doLog(QtInfoMsg, QMessageLogContext(), message);
        QFile activeLog(activeLogFile);
        QVERIFY(activeLog.open(QIODevice::ReadOnly));
        QVERIFY(activeLog.readAll().contains(message.toUtf8()));
    }

    void testExplicitFileTakesPrecedenceOverConfiguredDirectory()
    {
        auto logger = Logger::instance();
        const auto logFile = _tempDir.filePath(u"explicit.log"_s);
        const auto regularLogDir = _tempDir.filePath(u"regular-logs"_s);

        logger->configureLogOutput({}, regularLogDir, LogRetentionHours);
        QCOMPARE(logger->logDir(), regularLogDir);

        QCOMPARE(logger->configureLogOutput(logFile, regularLogDir, LogRetentionHours), logFile);
        QVERIFY(logger->isLoggingToFile());
        QCOMPARE(logger->logFile(), logFile);
        QVERIFY(logger->logDir().isEmpty());
        QVERIFY(!nextcloudDebugEnabled());

        logger->setLogFlush(true);
        const auto message = u"Written before reapplying the explicit destination"_s;
        logger->doLog(QtInfoMsg, QMessageLogContext(), message);
        QCOMPARE(logger->configureLogOutput(logFile, regularLogDir, LogRetentionHours), logFile);
        QFile explicitLog(logFile);
        QVERIFY(explicitLog.open(QIODevice::ReadOnly));
        QVERIFY(explicitLog.readAll().contains(message.toUtf8()));
    }
};

QTEST_MAIN(TestLoggerDebug)
#include "testloggerdebug.moc"
