/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "logger.h"

#include <QDir>
#include <QFile>
#include <QLoggingCategory>
#include <QTemporaryDir>
#include <QTest>

using namespace OCC;
using namespace Qt::StringLiterals;

namespace
{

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
    }

    void init()
    {
        Logger::instance()->setLogRules({});
        QVERIFY(!nextcloudDebugEnabled());
    }

    void cleanup()
    {
        auto logger = Logger::instance();
        logger->disableTemporaryFolderLogDir();
        logger->setLogDebug(false);
        logger->setLogFile({});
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

        logger->setupTemporaryFolderLogDir();
        QVERIFY(category.isDebugEnabled());

        logger->disableTemporaryFolderLogDir();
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

        logger->setupTemporaryFolderLogDir();
        QVERIFY(nextcloudDebugEnabled());

        logger->disableTemporaryFolderLogDir();
        QVERIFY(!nextcloudDebugEnabled());
        QVERIFY(!isDebugEnabled("sync.vfs.openvfs"));
    }

    void testReenablingTemporaryFolderLogging()
    {
        auto logger = Logger::instance();
        const auto logFileName = u"nextcloud.log"_s;

        logger->setupTemporaryFolderLogDir();
        logger->enterNextLogFile(logFileName, Logger::LogType::Log);
        QVERIFY(logger->isLoggingToFile());

        logger->disableTemporaryFolderLogDir();
        QVERIFY(!logger->isLoggingToFile());
        QVERIFY(logger->logDir().isEmpty());
        QVERIFY(!nextcloudDebugEnabled());

        logger->setupTemporaryFolderLogDir();
        logger->enterNextLogFile(logFileName, Logger::LogType::Log);
        QVERIFY(logger->isLoggingToFile());
        QVERIFY(nextcloudDebugEnabled());
    }

    void testDisablingTemporaryFolderLogDirKeepsRequestedDebug()
    {
        auto logger = Logger::instance();
        logger->setLogDebug(true);

        logger->setupTemporaryFolderLogDir();
        logger->disableTemporaryFolderLogDir();

        QVERIFY(logger->logDebug());
        QVERIFY(nextcloudDebugEnabled());
    }

    void testTemporaryFolderLogDirKeepsDebugWhenDebugIsSetOff()
    {
        auto logger = Logger::instance();
        logger->setupTemporaryFolderLogDir();

        logger->setLogDebug(false);

        QVERIFY(nextcloudDebugEnabled());
    }
};

QTEST_GUILESS_MAIN(TestLoggerDebug)
#include "testloggerdebug.moc"
