/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "cloudclientapiinterface.h"

#include "config.h"
#include "configfile.h"
#include "folderman.h"
#include "socketapi/socketapi.h"
#include "syncenginetestutils.h"
#include "testhelper.h"
#include "theme.h"
#include "version.h"

#include <QDBusConnection>
#include <QDBusMetaType>
#include <QProcess>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QtTest>

using namespace Qt::StringLiterals;

namespace OCC
{

/** Calls the API over a private session bus, with the class that other projects can generate from the interface description. */
class TestCloudClientApi : public QObject
{
    Q_OBJECT

    QTemporaryDir _configDir;
    QProcess _bus;
    std::unique_ptr<CloudClientApiInterface> _api;

    /** Handles the call, because the client runs in this thread. */
    static bool waitForReply(const QDBusPendingCall &call)
    {
        return QTest::qWaitFor([&call] {
            return call.isFinished();
        });
    }

    static Folder *addFolder(FakeFolder &fakeFolder)
    {
        auto definition = folderDefinition(fakeFolder.localPath());
        definition.targetPath = u"/"_s;
        return FolderMan::instance()->addFolder(&fakeFolder.accountState(), definition);
    }

private Q_SLOTS:
    void initTestCase()
    {
        QVERIFY(_configDir.isValid());
        QStandardPaths::setTestModeEnabled(true);
        ConfigFile::setConfDir(_configDir.path());
        // The runtime directory and the session bus of the user may belong to a running client.
        QVERIFY(qputenv("XDG_RUNTIME_DIR", _configDir.path().toLocal8Bit()));
        _bus.start(u"dbus-daemon"_s, {u"--session"_s, u"--nofork"_s, u"--print-address"_s});
        QVERIFY2(_bus.waitForReadyRead(), qPrintable(_bus.errorString()));
        const auto address = _bus.readLine().trimmed();
        QVERIFY(qputenv("DBUS_SESSION_BUS_ADDRESS", address));

        qDBusRegisterMetaType<QMap<QString, QString>>();
        qDBusRegisterMetaType<QList<QMap<QString, QString>>>();
        QVERIFY(FolderMan::instance());
        FolderMan::instance()->setSyncEnabled(true);
        const auto connection = QDBusConnection::connectToBus(QString::fromLocal8Bit(address), u"file manager"_s);
        _api = std::make_unique<CloudClientApiInterface>(QStringLiteral(CLOUD_CLIENT_API_DBUS_SERVICE), QStringLiteral(CLOUD_CLIENT_API_DBUS_PATH), connection);
        QVERIFY(_api->isValid());
    }

    void returnsVersions()
    {
        const auto reply = _api->Version();
        QVERIFY(waitForReply(reply));
        QVERIFY2(reply.isValid(), qPrintable(reply.error().message()));
        QCOMPARE(reply.argumentAt<0>(), QStringLiteral(MIRALL_VERSION_STRING));
        QCOMPARE(reply.argumentAt<1>(), u"1.1"_s);
    }

    void returnsStrings()
    {
        const auto title = Theme::instance()->appNameGUI();

        const auto all = _api->GetStrings({});
        QVERIFY(waitForReply(all));
        QCOMPARE(all.value().value(u"CONTEXT_MENU_TITLE"_s), title);
        QCOMPARE_GT(all.value().size(), 1);

        const auto single = _api->GetStrings(u"CONTEXT_MENU_TITLE"_s);
        QVERIFY(waitForReply(single));
        QCOMPARE(single.value(), (QMap<QString, QString>{{u"CONTEXT_MENU_TITLE"_s, title}}));

        const auto shareMenuTitle = _api->ShareMenuTitle();
        QVERIFY(waitForReply(shareMenuTitle));
        QCOMPARE(shareMenuTitle.value(), title);
    }

    void announcesFoldersThatCanSync()
    {
        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        const auto path = QDir::cleanPath(fakeFolder.localPath());
        const QSignalSpy registered{_api.get(), &CloudClientApiInterface::PathRegistered};
        const QSignalSpy unregistered{_api.get(), &CloudClientApiInterface::PathUnregistered};

        const auto folder = addFolder(fakeFolder);
        QVERIFY(folder);
        QTRY_COMPARE(registered, (QList<QVariantList>{{path}}));
        const auto online = _api->RegisteredPaths();
        QVERIFY(waitForReply(online));
        QCOMPARE(online.value(), QStringList{path});

        folder->setSyncPaused(true);
        QTRY_COMPARE(unregistered, (QList<QVariantList>{{path}}));
        const auto paused = _api->RegisteredPaths();
        QVERIFY(waitForReply(paused));
        QCOMPARE(paused.value(), QStringList{});
    }

    void returnsStatus()
    {
        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        const auto folder = addFolder(fakeFolder);
        QVERIFY(folder);
        const QSignalSpy updated{_api.get(), &CloudClientApiInterface::ViewUpdated};
        FolderMan::instance()->scheduleFolderForImmediateSync(folder);
        QTRY_COMPARE(folder->syncResult().status(), SyncResult::Success);
        QTRY_VERIFY(updated.contains(QVariantList{folder->cleanPath()}));

        const auto file = _api->RetrieveFileStatus(folder->path() + u"A/a1"_s);
        QVERIFY(waitForReply(file));
        QCOMPARE(file.value(), u"OK"_s);

        const auto directory = _api->RetrieveFolderStatus(folder->path() + u"A"_s);
        QVERIFY(waitForReply(directory));
        QCOMPARE(directory.value(), u"OK"_s);

        const auto outside = _api->RetrieveFileStatus(u"/unknown/a1"_s);
        QVERIFY(waitForReply(outside));
        QCOMPARE(outside.value(), u"NOP"_s);
    }

    void sendsStatusChangesOfVisitedFolders()
    {
        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        const auto folder = addFolder(fakeFolder);
        QVERIFY(folder);
        const auto visited = QString{folder->path() + u"visited/"_s};
        QVERIFY(waitForReply(_api->RetrieveFileStatus(visited + u"file"_s)));

        const QSignalSpy changed{_api.get(), &CloudClientApiInterface::StatusChanged};
        const auto socketApi = FolderMan::instance()->socketApi();
        socketApi->broadcastStatusPushMessage(folder->path() + u"other/file"_s, SyncFileStatus::StatusSync);
        socketApi->broadcastStatusPushMessage(visited + u"with:colon"_s, SyncFileStatus::StatusError);

        QTRY_VERIFY(changed.contains(QVariantList{QString{visited + u"with:colon"_s}, u"ERROR"_s}));
        QVERIFY(!changed.contains(QVariantList{QString{folder->path() + u"other/file"_s}, u"SYNC"_s}));
    }

    void returnsMenuItems()
    {
        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        const auto folder = addFolder(fakeFolder);
        QVERIFY(folder);

        const auto inside = _api->GetMenuItems({folder->path() + u"A/a1"_s});
        QVERIFY(waitForReply(inside));
        const auto items = inside.value();
        const auto activity = std::find_if(items.cbegin(), items.cend(), [](const auto &item) {
            return item[u"command"_s] == u"ACTIVITY"_s;
        });
        QVERIFY(activity != items.cend());
        QCOMPARE(activity->value(u"flags"_s), u"d"_s);
        QVERIFY(!activity->value(u"text"_s).isEmpty());

        const auto outside = _api->GetMenuItems({u"/unknown/a1"_s});
        QVERIFY(waitForReply(outside));
        QVERIFY(outside.isValid());
        QVERIFY(outside.value().isEmpty());
    }

    void runsCommands()
    {
        const QSignalSpy activity{FolderMan::instance()->socketApi(), &SocketApi::fileActivityCommandReceived};
        const auto withoutResult = _api->ExecuteCommand(u"ACTIVITY"_s, {u"/folder/a:1"_s});
        QVERIFY(waitForReply(withoutResult));
        QVERIFY(withoutResult.isValid());
        QCOMPARE(withoutResult.value(), QString{});
        QCOMPARE(activity, (QList<QVariantList>{{u"/folder/a:1"_s}}));

        const auto withResult = _api->ExecuteCommand(u"SHARE"_s, {u"/unknown/a1"_s});
        QVERIFY(waitForReply(withResult));
        QCOMPARE(withResult.value(), u"NOP"_s);
    }

    void rejectsUnknownCommands()
    {
        const auto reply = _api->ExecuteCommand(u"UNKNOWN"_s, {});
        QVERIFY(waitForReply(reply));
        QCOMPARE(reply.error().type(), QDBusError::Failed);
    }

    void reportsFilesThatCannotBeHydrated()
    {
        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        const auto folder = addFolder(fakeFolder);
        QVERIFY(folder);

        const auto unknown = _api->HydrateFile(u"/unknown/a1"_s, u"1"_s);
        QVERIFY(waitForReply(unknown));
        QCOMPARE(unknown.error().type(), QDBusError::Failed);
        QCOMPARE(unknown.error().message(), u"cannot hydrate unknown file"_s);

        const auto withoutVirtualFiles = _api->HydrateFile(folder->path() + u"A/a1"_s, u"1"_s);
        QVERIFY(waitForReply(withoutVirtualFiles));
        QCOMPARE(withoutVirtualFiles.error().type(), QDBusError::Failed);
    }

    void cleanup()
    {
        FolderMan::instance()->unloadAndDeleteAllFolders();
    }

    void cleanupTestCase()
    {
        FolderMan::resetInstance();
        _bus.terminate();
        QVERIFY(_bus.waitForFinished());
    }
};

} // namespace OCC

QTEST_GUILESS_MAIN(OCC::TestCloudClientApi)
#include "testcloudclientapi.moc"
