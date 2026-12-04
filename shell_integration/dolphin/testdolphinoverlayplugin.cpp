/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "ownclouddolphinpluginhelper.h"

#include <KOverlayIconPlugin>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QLocalServer>
#include <QPluginLoader>
#include <QScopeGuard>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QtTest>

class TestDolphinOverlayPlugin : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void followsRegistrationAcrossConnections()
    {
        QTemporaryDir directory(QLatin1String("/tmp/nc-dolphin-XXXXXX"));
        QVERIFY(directory.isValid());
        QStandardPaths::setTestModeEnabled(true);
        qputenv("XDG_RUNTIME_DIR", QFile::encodeName(directory.path()));
        const auto runtimeDir = QDir(QStandardPaths::writableLocation(QStandardPaths::RuntimeLocation));
        const auto socketDir = runtimeDir.filePath(QLatin1String(APPLICATION_SHORTNAME));
        QVERIFY(QDir().mkpath(socketDir));
        const auto cleanup = qScopeGuard([&socketDir] {
            QDir().rmdir(socketDir);
        });

        const auto root = QFileInfo(directory.path()).canonicalFilePath() + QLatin1String("/root");
        const auto sibling = root + QLatin1String("-sibling");
        QVERIFY(QDir().mkdir(root));
        QVERIFY(QDir().mkdir(sibling));
        const auto file = root + QLatin1String("/test:file");
        const auto siblingFile = sibling + QLatin1String("/test:file");
        for (const auto &path : {file, siblingFile}) {
            QFile testFile(path);
            QVERIFY(testFile.open(QIODevice::WriteOnly));
        }

        const auto registerRoot = "REGISTER_PATH:" + root.toUtf8() + '\n';
        const auto registerSibling = "REGISTER_PATH:" + sibling.toUtf8() + '\n';
        const auto unregisterRoot = "UNREGISTER_PATH:" + root.toUtf8() + '\n';
        const auto statusQuery = "RETRIEVE_FILE_STATUS:" + file.toUtf8() + '\n';
        const auto siblingQuery = "RETRIEVE_FILE_STATUS:" + siblingFile.toUtf8() + '\n';
        const auto okStatus = "STATUS:OK:" + file.toUtf8() + '\n';
        const auto siblingStatus = "STATUS:OK:" + siblingFile.toUtf8() + '\n';
        const auto handshake = QByteArray("VERSION:\nGET_STRINGS:\n");
        const auto fileUrl = QUrl::fromLocalFile(file);
        const auto siblingUrl = QUrl::fromLocalFile(siblingFile);
        const auto badge = QStringList{QLatin1String("vcs-normal")};

        QLocalServer server;
        QVERIFY2(server.listen(QDir(socketDir).filePath(QLatin1String("socket"))), qPrintable(server.errorString()));
        QPluginLoader loader(QLatin1String(DOLPHIN_OVERLAY_PLUGIN_PATH));
        const auto plugin = qobject_cast<KOverlayIconPlugin *>(loader.instance());
        QVERIFY2(plugin, qPrintable(loader.errorString()));
        QSignalSpy overlays(plugin, &KOverlayIconPlugin::overlaysChanged);
        const auto helper = OwncloudDolphinPluginHelper::instance();

        QTRY_VERIFY(server.hasPendingConnections());
        auto peer = server.nextPendingConnection();
        QVERIFY(peer);
        QTRY_VERIFY(peer->bytesAvailable() >= handshake.size());
        QCOMPARE(peer->read(handshake.size()), handshake);
        const auto registration = registerRoot + registerSibling + "STRING:CONTEXT_MENU_TITLE:Test brand\n";
        QCOMPARE(peer->write(registration), registration.size());
        QTRY_COMPARE(helper->contextMenuTitle(), QLatin1String("Test brand"));

        QVERIFY(plugin->getOverlays(fileUrl).isEmpty());
        QVERIFY(plugin->getOverlays(siblingUrl).isEmpty());
        QTRY_VERIFY(peer->bytesAvailable() >= statusQuery.size() + siblingQuery.size());
        QCOMPARE(peer->readLine(), statusQuery);
        QCOMPARE(peer->readLine(), siblingQuery);
        const auto statuses = okStatus + siblingStatus;
        QCOMPARE(peer->write(statuses), statuses.size());
        QTRY_COMPARE(overlays.size(), 2);
        QCOMPARE(overlays.takeFirst(), (QVariantList{fileUrl, badge}));
        QCOMPARE(overlays.takeFirst(), (QVariantList{siblingUrl, badge}));

        const auto unregisterWithLateStatus = unregisterRoot + okStatus;
        QCOMPARE(peer->write(unregisterWithLateStatus), unregisterWithLateStatus.size());
        QTRY_COMPARE(overlays.size(), 1);
        QCOMPARE(overlays.takeFirst(), (QVariantList{fileUrl, QStringList{}}));
        QVERIFY(helper->isConnected());
        QVERIFY(plugin->getOverlays(fileUrl).isEmpty());
        QCOMPARE(peer->write(registerRoot), registerRoot.size());
        QTRY_VERIFY(peer->canReadLine());
        QCOMPARE(peer->readLine(), statusQuery);
        QCOMPARE(peer->write(okStatus), okStatus.size());
        QTRY_COMPARE(overlays.size(), 1);
        QCOMPARE(overlays.takeFirst(), (QVariantList{fileUrl, badge}));

        const auto partialMessage = QByteArray("STRING:CONTEXT_MENU_TITLE:Last connection\nREGISTER_PATH:");
        QCOMPARE(peer->write(partialMessage), partialMessage.size());
        QTRY_COMPARE(helper->contextMenuTitle(), QLatin1String("Last connection"));
        peer->disconnectFromServer();
        QTRY_VERIFY(!helper->isConnected());
        QTRY_COMPARE(overlays.size(), 2);
        QVERIFY(overlays.contains(QVariantList{fileUrl, QStringList{}}));
        QVERIFY(overlays.contains(QVariantList{siblingUrl, QStringList{}}));
        overlays.clear();

        QFile olderFile(root + QLatin1String("/older"));
        QVERIFY(olderFile.open(QIODevice::WriteOnly));
        olderFile.close();
        QVERIFY(plugin->getOverlays(QUrl::fromLocalFile(olderFile.fileName())).isEmpty());
        constexpr auto lookupsBeyondRecentPathCapacity = 5000;
        for (auto index = 0; index < lookupsBeyondRecentPathCapacity; ++index) {
            const auto path = root + QLatin1String("/other-") + QString::number(index);
            QVERIFY(plugin->getOverlays(QUrl::fromLocalFile(path)).isEmpty());
        }

        const auto symlinkRoot = sibling + QLatin1String("/alias");
        QVERIFY(QFile::link(root, symlinkRoot));
        const auto createdPath = root + QLatin1String("/created");
        const auto createdUrl = QUrl::fromLocalFile(createdPath);
        const auto displayUrl = QUrl::fromLocalFile(symlinkRoot + QLatin1String("/created"));
        QVERIFY(plugin->getOverlays(fileUrl).isEmpty());
        QVERIFY(plugin->getOverlays(displayUrl).isEmpty());
        QFile createdFile(createdPath);
        QVERIFY(createdFile.open(QIODevice::WriteOnly));
        createdFile.close();

        QVERIFY(QMetaObject::invokeMethod(helper, "tryConnect"));
        QTRY_VERIFY(server.hasPendingConnections());
        peer = server.nextPendingConnection();
        QVERIFY(peer);
        QTRY_VERIFY(peer->bytesAvailable() >= handshake.size());
        QCOMPARE(peer->read(handshake.size()), handshake);
        QCOMPARE(peer->write(registerRoot), registerRoot.size());
        const auto createdQuery = "RETRIEVE_FILE_STATUS:" + createdPath.toUtf8() + '\n';
        QTRY_VERIFY(peer->bytesAvailable() >= statusQuery.size() + createdQuery.size());
        const auto queries = QSet<QByteArray>{peer->readLine(), peer->readLine()};
        QCOMPARE(queries, (QSet<QByteArray>{statusQuery, createdQuery}));
        const auto restoredStatuses = okStatus + "STATUS:OK:" + createdPath.toUtf8() + '\n';
        QCOMPARE(peer->write(restoredStatuses), restoredStatuses.size());
        QTRY_COMPARE(overlays.size(), 2);
        QCOMPARE(overlays.takeFirst(), (QVariantList{fileUrl, badge}));
        QCOMPARE(overlays.takeFirst(), (QVariantList{createdUrl, badge}));
        QVERIFY(!peer->canReadLine());
    }
};

QTEST_GUILESS_MAIN(TestDolphinOverlayPlugin)
#include "testdolphinoverlayplugin.moc"
