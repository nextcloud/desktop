/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "common/vfs.h"
#include "configfile.h"
#include "folderman.h"
#include "socketapi/socketapi.h"
#include "syncenginetestutils.h"
#include "testhelper.h"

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

    /** Adds a folder to the client, with a journal in which its files A/a1 and B/b1 are fully synced. */
    static Folder *addSyncedFolder(FakeFolder &fakeFolder, Vfs::Mode mode = Vfs::Off)
    {
        auto definition = folderDefinition(fakeFolder.localPath());
        definition.targetPath = u"/"_s;
        definition.virtualFilesMode = mode;
        // Only the tests decide when the folder is synced.
        definition.paused = true;
        const auto folder = FolderMan::instance()->addFolder(&fakeFolder.accountState(), definition);
        if (!folder) {
            return nullptr;
        }

        for (const auto &name : {"A/a1"_ba, "B/b1"_ba}) {
            const auto path = fakeFolder.localPath() + QString::fromUtf8(name);
            auto record = SyncJournalFileRecord{};
            record._path = name;
            record._fileId = name;
            record._etag = "etag"_ba;
            record._type = ItemTypeFile;
            record._fileSize = FileSystem::getSize(path);
            record._modtime = FileSystem::getModTime(path);
            if (!folder->journalDb()->setFileRecord(record)) {
                return nullptr;
            }
        }
        return folder;
    }

    static SyncJournalFileRecord journalRecord(Folder *folder, const QString &name)
    {
        auto record = SyncJournalFileRecord{};
        return folder->journalDb()->getFileRecord(name, &record) ? record : SyncJournalFileRecord{};
    }

    static void sendFileCommand(QLocalSocket &client, const QByteArray &command, const QString &root, const QString &name)
    {
        const auto message = QJsonObject{{u"id"_s, u"1"_s}, {u"arguments"_s, QJsonObject{{u"file"_s, QString{root + name}}, {u"fileId"_s, name}}}};
        client.write(command + ':' + QJsonDocument{message}.toJson(QJsonDocument::Compact) + '\n');
    }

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

    void recordsOnlyDehydratedFiles()
    {
        if (!isVfsPluginAvailable(Vfs::XAttr)) {
            QSKIP("needs placeholders that keep the name of the file");
        }
        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        const auto folder = addSyncedFolder(fakeFolder, Vfs::XAttr);
        QVERIFY(folder);
        QVERIFY(folder->vfs().dehydratePlaceholder(*SyncFileItem::fromSyncJournalFileRecord(journalRecord(folder, u"B/b1"_s))));

        QLocalSocket client;
        client.connectToServer(FolderMan::instance()->socketApi()->socketPath());
        QVERIFY2(client.waitForConnected(), qPrintable(client.errorString()));
        sendFileCommand(client, "V2/DEHYDRATE_FILE_COMPLETION"_ba, fakeFolder.localPath(), u"A/a1"_s);
        sendFileCommand(client, "V2/DEHYDRATE_FILE_COMPLETION"_ba, fakeFolder.localPath(), u"B/b1"_s);

        QTRY_COMPARE(journalRecord(folder, u"B/b1"_s)._type, ItemTypeVirtualFile);
        QCOMPARE(journalRecord(folder, u"B/b1"_s)._fileId, "B/b1"_ba);
        QCOMPARE(journalRecord(folder, u"A/a1"_s)._type, ItemTypeFile);
    }

    void cleanup()
    {
        FolderMan::instance()->unloadAndDeleteAllFolders();
    }

    void cleanupTestCase()
    {
        FolderMan::resetInstance();
    }
};

} // namespace OCC

QTEST_GUILESS_MAIN(OCC::TestSocketApi)
#include "testsocketapi.moc"
