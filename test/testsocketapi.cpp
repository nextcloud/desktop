/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "configfile.h"
#include "folderman.h"
#include "socketapi/socketapi.h"

#include <QLocalSocket>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QUuid>
#include <QtTest>

using namespace Qt::StringLiterals;

namespace OCC
{

class TestSocketApi : public QObject
{
    Q_OBJECT

    QTemporaryDir _configDir;

private Q_SLOTS:
    void initTestCase()
    {
        QVERIFY(_configDir.isValid());
        QStandardPaths::setTestModeEnabled(true);
        ConfigFile::setConfDir(_configDir.path());
        // SocketApi includes USERNAME in the Windows pipe name.
        QVERIFY(qputenv("USERNAME", QUuid::createUuid().toByteArray(QUuid::Id128)));
        // On Linux the socket is in the runtime directory, where a running client has its own.
        QVERIFY(qputenv("XDG_RUNTIME_DIR", _configDir.path().toLocal8Bit()));
    }

    void repliesToImmediateAndFragmentedCommands()
    {
        QLocalSocket client;
        client.connectToServer(FolderMan::instance()->socketApi()->socketPath());
        QVERIFY2(client.waitForConnected(), qPrintable(client.errorString()));

        const auto firstWrite = "VERSION:\nVERS"_ba;
        QCOMPARE(client.write(firstWrite), firstWrite.size());

        QTRY_VERIFY(client.canReadLine());
        const auto version = client.readLine();
        const auto fields = version.trimmed().split(':');
        QCOMPARE(fields.size(), 4);
        QCOMPARE(fields.front(), "VERSION"_ba);
        QVERIFY(!fields.at(1).isEmpty());
        QVERIFY(!fields.at(2).isEmpty());
        QCOMPARE(fields.at(3).toLongLong(), QCoreApplication::applicationPid());

        const auto remainder = "ION:\n"_ba;
        QCOMPARE(client.write(remainder), remainder.size());
        QTRY_VERIFY(client.canReadLine());
        QCOMPARE(client.readLine(), version);
    }

    void cleanupTestCase()
    {
        FolderMan::resetInstance();
    }
};

} // namespace OCC

QTEST_GUILESS_MAIN(OCC::TestSocketApi)
#include "testsocketapi.moc"
