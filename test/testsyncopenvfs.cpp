/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "common/vfs.h"
#include "syncenginetestutils.h"
#include "vfs_openvfs.h"

#include <openvfs/openvfs.h>

#include <QtTest>

#include <sys/xattr.h>

using namespace OCC;
using namespace Qt::StringLiterals;

namespace
{

enum class ServerRenameCase {
    FolderRenamed,
    FileRenamedAsWell,
    FileEditedLocally,
    SyncAbortedAfterFolder,
};

// Runs the plugin on the plain local folder, the tests do not mount the FUSE file system.
class OpenVfsWithoutFuse : public OCC::OpenVFS
{
protected:
    void startImpl(const VfsSetupParams &) override
    {
    }
};

std::optional<::OpenVFS::PlaceHolderAttributes> placeholderAttributes(const FakeFolder &folder, const QString &path)
{
    return ::OpenVFS::PlaceHolderAttributes::fromAttributes(FileSystem::toFilesystemPath(folder.localPath() + path));
}

// The FUSE file system reports these attributes for items that have none.
bool writeDefaultAttributes(const QString &absolutePath)
{
    if (::OpenVFS::PlaceHolderAttributes::fromAttributes(FileSystem::toFilesystemPath(absolutePath))) {
        return true;
    }
    auto attributes = ::OpenVFS::PlaceHolderAttributes::create(FileSystem::toFilesystemPath(absolutePath), {}, {}, 0);
    attributes.state = ::OpenVFS::Constants::States::Hydrated;
    const auto data = attributes.toData();
    return ::setxattr(absolutePath.toLocal8Bit().constData(), ::OpenVFS::Constants::XAttributeNames::Data.data(), data.data(), data.size(), 0) == 0;
}

SyncJournalFileRecord dbRecord(FakeFolder &folder, const QString &path)
{
    SyncJournalFileRecord record;
    [[maybe_unused]] const auto result = folder.syncJournal().getFileRecord(path, &record);
    return record;
}

QSharedPointer<Vfs> setupVfs(FakeFolder &folder)
{
    auto vfs = QSharedPointer<Vfs>(new OpenVfsWithoutFuse);
    folder.switchToVfs(vfs);
    return vfs;
}

}

class TestSyncOpenVfs : public QObject
{
    Q_OBJECT

private:
    // Two hydrated files in folder A. A/a1 got the pin state the client gives a file that is hydrated inside a dehydrated folder.
    static void prepareHydratedFolder(FakeFolder &fakeFolder, Vfs &vfs)
    {
        QVERIFY(writeDefaultAttributes(fakeFolder.localPath()));
        QVERIFY(vfs.setPinState({}, PinState::AlwaysLocal));
        fakeFolder.remoteModifier().mkdir(u"A"_s);
        fakeFolder.remoteModifier().insert(u"A/a1"_s, 64);
        fakeFolder.remoteModifier().insert(u"A/a2"_s, 64);
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(dbRecord(fakeFolder, u"A/a1"_s)._type, ItemTypeFile);
        QCOMPARE(dbRecord(fakeFolder, u"A/a2"_s)._type, ItemTypeFile);
        for (const auto &path : {u"A"_s, u"A/a1"_s, u"A/a2"_s}) {
            QVERIFY(writeDefaultAttributes(fakeFolder.localPath() + path));
        }

        QVERIFY(vfs.setPinState({}, PinState::Unspecified));
        QVERIFY(vfs.setPinState(u"A/a1"_s, PinState::Unspecified));
    }

private Q_SLOTS:
    void testDehydratedFolderDehydratesItsFiles()
    {
        FakeFolder fakeFolder{FileInfo{}};
        auto vfs = setupVfs(fakeFolder);
        prepareHydratedFolder(fakeFolder, *vfs);

        QVERIFY(vfs->setPinState(u"A"_s, PinState::OnlineOnly));
        QCOMPARE(*vfs->pinState(u"A/a1"_s), PinState::OnlineOnly);
        QCOMPARE(*vfs->pinState(u"A/a2"_s), PinState::OnlineOnly);
        QVERIFY(fakeFolder.syncOnce());

        for (const auto &path : {u"A/a1"_s, u"A/a2"_s}) {
            QCOMPARE(dbRecord(fakeFolder, path)._type, ItemTypeVirtualFile);
            const auto attributes = placeholderAttributes(fakeFolder, path);
            QVERIFY(attributes);
            QCOMPARE(attributes->state, ::OpenVFS::Constants::States::DeHydrated);
            QCOMPARE(QFileInfo(fakeFolder.localPath() + path).size(), 0);
        }
    }

    void testAlwaysLocalFolderHydratesItsFiles()
    {
        FakeFolder fakeFolder{FileInfo{}};
        auto vfs = setupVfs(fakeFolder);
        prepareHydratedFolder(fakeFolder, *vfs);
        QVERIFY(vfs->setPinState(u"A"_s, PinState::OnlineOnly));
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(dbRecord(fakeFolder, u"A/a2"_s)._type, ItemTypeVirtualFile);

        QVERIFY(vfs->setPinState(u"A"_s, PinState::AlwaysLocal));
        QVERIFY(fakeFolder.syncOnce());

        // the download replaces the file and its attributes, the FUSE file system reports the defaults for it
        for (const auto &path : {u"A/a1"_s, u"A/a2"_s}) {
            QCOMPARE(dbRecord(fakeFolder, path)._type, ItemTypeFile);
            QCOMPARE(QFileInfo(fakeFolder.localPath() + path).size(), 64);
        }
    }

    void testFolderWithNewLocalFileCanBeDehydratedAgain()
    {
        FakeFolder fakeFolder{FileInfo{}};
        auto vfs = setupVfs(fakeFolder);
        prepareHydratedFolder(fakeFolder, *vfs);
        QVERIFY(vfs->setPinState(u"A"_s, PinState::OnlineOnly));
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(*vfs->availability(u"A"_s, Vfs::AvailabilityRecursivity::RecursiveAvailability), VfsItemAvailability::OnlineOnly);

        fakeFolder.localModifier().insert(u"A/new"_s, 32);
        QVERIFY(writeDefaultAttributes(fakeFolder.localPath() + u"A/new"_s));
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(dbRecord(fakeFolder, u"A/new"_s)._type, ItemTypeFile);
        QCOMPARE(*vfs->availability(u"A"_s, Vfs::AvailabilityRecursivity::RecursiveAvailability), VfsItemAvailability::Mixed);

        QVERIFY(vfs->setPinState(u"A"_s, PinState::OnlineOnly));
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(dbRecord(fakeFolder, u"A/new"_s)._type, ItemTypeVirtualFile);
        QCOMPARE(*vfs->availability(u"A"_s, Vfs::AvailabilityRecursivity::RecursiveAvailability), VfsItemAvailability::OnlineOnly);
    }

    void testAvailabilityOfMissingItem()
    {
        FakeFolder fakeFolder{FileInfo{}};
        auto vfs = setupVfs(fakeFolder);
        prepareHydratedFolder(fakeFolder, *vfs);

        const auto availability = vfs->availability(u"missing"_s, Vfs::AvailabilityRecursivity::RecursiveAvailability);
        QVERIFY(!availability);
        QCOMPARE(availability.error(), Vfs::AvailabilityError::NoSuchItem);
    }

    void testAvailabilityOfEmptyFolder_data()
    {
        QTest::addColumn<PinState>("pinState");
        QTest::addColumn<VfsItemAvailability>("expected");
        QTest::newRow("always local") << PinState::AlwaysLocal << VfsItemAvailability::AlwaysLocal;
        QTest::newRow("online only") << PinState::OnlineOnly << VfsItemAvailability::OnlineOnly;
        QTest::newRow("unspecified") << PinState::Unspecified << VfsItemAvailability::AllHydrated;
    }

    void testAvailabilityOfEmptyFolder()
    {
        QFETCH(PinState, pinState);
        QFETCH(VfsItemAvailability, expected);

        FakeFolder fakeFolder{FileInfo{}};
        auto vfs = setupVfs(fakeFolder);
        prepareHydratedFolder(fakeFolder, *vfs);
        fakeFolder.remoteModifier().mkdir(u"Empty"_s);
        QVERIFY(fakeFolder.syncOnce());
        QVERIFY(writeDefaultAttributes(fakeFolder.localPath() + u"Empty"_s));
        QVERIFY(vfs->setPinState(u"Empty"_s, pinState));

        const auto availability = vfs->availability(u"Empty"_s, Vfs::AvailabilityRecursivity::RecursiveAvailability);
        QVERIFY(availability);
        QCOMPARE(*availability, expected);
    }

    void testExcludingAFolderLeavesItsContent()
    {
        FakeFolder fakeFolder{FileInfo{}};
        auto vfs = setupVfs(fakeFolder);
        prepareHydratedFolder(fakeFolder, *vfs);
        QVERIFY(vfs->setPinState(u"A/a2"_s, PinState::OnlineOnly));

        // the status tracker excludes ignored folders on every sync, this must not walk their content
        QVERIFY(vfs->setPinState(u"A"_s, PinState::Excluded));

        QCOMPARE(*vfs->pinState(u"A"_s), PinState::Excluded);
        QCOMPARE(*vfs->pinState(u"A/a1"_s), PinState::Unspecified);
        QCOMPARE(*vfs->pinState(u"A/a2"_s), PinState::OnlineOnly);
    }

    void testPinningAFolderKeepsExcludedItems()
    {
        FakeFolder fakeFolder{FileInfo{}};
        auto vfs = setupVfs(fakeFolder);
        prepareHydratedFolder(fakeFolder, *vfs);
        QVERIFY(vfs->setPinState(u"A/a1"_s, PinState::Excluded));

        QVERIFY(vfs->setPinState(u"A"_s, PinState::OnlineOnly));

        QCOMPARE(*vfs->pinState(u"A/a1"_s), PinState::Excluded);
        QCOMPARE(*vfs->pinState(u"A/a2"_s), PinState::OnlineOnly);
    }

    void testPinningAFileLeavesItsSiblings()
    {
        FakeFolder fakeFolder{FileInfo{}};
        auto vfs = setupVfs(fakeFolder);
        prepareHydratedFolder(fakeFolder, *vfs);

        QVERIFY(vfs->setPinState(u"A/a2"_s, PinState::OnlineOnly));

        QCOMPARE(*vfs->pinState(u"A/a1"_s), PinState::Unspecified);
        QCOMPARE(*vfs->pinState(u"A/a2"_s), PinState::OnlineOnly);
    }

    void testServerRenameKeepsPinnedFilesDownloaded_data()
    {
        QTest::addColumn<ServerRenameCase>("renameCase");
        QTest::addColumn<QString>("pinnedFile");

        QTest::newRow("folder renamed") << ServerRenameCase::FolderRenamed << u"B/a1"_s;
        QTest::newRow("file renamed as well") << ServerRenameCase::FileRenamedAsWell << u"B/x1"_s;
        QTest::newRow("file edited locally") << ServerRenameCase::FileEditedLocally << u"B/a1"_s;
        QTest::newRow("sync aborted after the folder") << ServerRenameCase::SyncAbortedAfterFolder << u"B/a1"_s;
    }

    void testServerRenameKeepsPinnedFilesDownloaded()
    {
        QFETCH(ServerRenameCase, renameCase);
        QFETCH(QString, pinnedFile);
        FakeFolder fakeFolder{FileInfo{}};
        auto vfs = setupVfs(fakeFolder);
        prepareHydratedFolder(fakeFolder, *vfs);
        QVERIFY(vfs->setPinState(u"A"_s, PinState::OnlineOnly));
        QVERIFY(vfs->setPinState(u"A/a1"_s, PinState::AlwaysLocal));
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(dbRecord(fakeFolder, u"A/a1"_s)._type, ItemTypeFile);

        fakeFolder.remoteModifier().rename(u"A"_s, u"B"_s);
        switch (renameCase) {
        case ServerRenameCase::FolderRenamed:
            break;
        case ServerRenameCase::FileRenamedAsWell:
            fakeFolder.remoteModifier().rename(u"B/a1"_s, u"B/x1"_s);
            break;
        case ServerRenameCase::FileEditedLocally:
            fakeFolder.localModifier().appendByte(u"A/a1"_s);
            break;
        case ServerRenameCase::SyncAbortedAfterFolder:
            connect(
                &fakeFolder.syncEngine(),
                &SyncEngine::itemCompleted,
                this,
                [&fakeFolder](const SyncFileItemPtr &item) {
                    if (item->_renameTarget == u"B"_s) {
                        fakeFolder.syncEngine().abort();
                    }
                },
                Qt::SingleShotConnection);
            break;
        }
        fakeFolder.syncOnce();
        QVERIFY(fakeFolder.syncOnce());
        QVERIFY(fakeFolder.syncOnce());

        QCOMPARE(*vfs->pinState(u"B"_s), PinState::OnlineOnly);
        QCOMPARE_NE(*vfs->pinState(pinnedFile), PinState::OnlineOnly);
        QCOMPARE(dbRecord(fakeFolder, pinnedFile)._type, ItemTypeFile);
        QCOMPARE_GT(QFileInfo(fakeFolder.localPath() + pinnedFile).size(), 0);
    }

    void testServerMoveKeepsPinsBelowAFolderWithInheritedPin()
    {
        FakeFolder fakeFolder{FileInfo{}};
        auto vfs = setupVfs(fakeFolder);
        prepareHydratedFolder(fakeFolder, *vfs);
        fakeFolder.remoteModifier().mkdir(u"C"_s);
        QVERIFY(fakeFolder.syncOnce());
        QVERIFY(writeDefaultAttributes(fakeFolder.localPath() + u"C"_s));
        QVERIFY(vfs->setPinState({}, PinState::OnlineOnly));
        QVERIFY(vfs->setPinState(u"C"_s, PinState::AlwaysLocal));
        QVERIFY(vfs->setPinState(u"A/a1"_s, PinState::AlwaysLocal));
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(dbRecord(fakeFolder, u"A/a1"_s)._type, ItemTypeFile);

        // the files below are processed in a later sync
        connect(
            &fakeFolder.syncEngine(),
            &SyncEngine::itemCompleted,
            this,
            [&fakeFolder](const SyncFileItemPtr &item) {
                if (item->_renameTarget == u"C/A"_s) {
                    fakeFolder.syncEngine().abort();
                }
            },
            Qt::SingleShotConnection);
        fakeFolder.remoteModifier().rename(u"A"_s, u"C/A"_s);
        fakeFolder.syncOnce();
        QVERIFY(fakeFolder.syncOnce());
        QVERIFY(fakeFolder.syncOnce());

        QCOMPARE(*vfs->pinState(u"C/A"_s), PinState::OnlineOnly);
        QCOMPARE(*vfs->pinState(u"C/A/a1"_s), PinState::AlwaysLocal);
        QCOMPARE(dbRecord(fakeFolder, u"C/A/a1"_s)._type, ItemTypeFile);
        QCOMPARE(QFileInfo(fakeFolder.localPath() + u"C/A/a1"_s).size(), 64);
    }

    void testServerRenameKeepsPinsInsideASubfolder()
    {
        FakeFolder fakeFolder{FileInfo{}};
        auto vfs = setupVfs(fakeFolder);
        QVERIFY(writeDefaultAttributes(fakeFolder.localPath()));
        QVERIFY(vfs->setPinState({}, PinState::AlwaysLocal));
        fakeFolder.remoteModifier().mkdir(u"A"_s);
        fakeFolder.remoteModifier().mkdir(u"A/sub"_s);
        fakeFolder.remoteModifier().insert(u"A/sub/s1"_s, 64);
        QVERIFY(fakeFolder.syncOnce());
        for (const auto &path : {u"A"_s, u"A/sub"_s, u"A/sub/s1"_s}) {
            QVERIFY(writeDefaultAttributes(fakeFolder.localPath() + path));
        }
        QVERIFY(vfs->setPinState({}, PinState::Unspecified));
        QVERIFY(vfs->setPinState(u"A"_s, PinState::OnlineOnly));
        QVERIFY(vfs->setPinState(u"A/sub/s1"_s, PinState::AlwaysLocal));
        QVERIFY(fakeFolder.syncOnce());

        fakeFolder.remoteModifier().rename(u"A"_s, u"B"_s);
        fakeFolder.localModifier().appendByte(u"A/sub/s1"_s);
        QVERIFY(fakeFolder.syncOnce());
        QVERIFY(fakeFolder.syncOnce());

        QCOMPARE(*vfs->pinState(u"B/sub/s1"_s), PinState::AlwaysLocal);
        QCOMPARE(dbRecord(fakeFolder, u"B/sub/s1"_s)._type, ItemTypeFile);
    }

    void testServerRenameDownloadsPinnedFileAfterFailure()
    {
        FakeFolder fakeFolder{FileInfo{}};
        auto vfs = setupVfs(fakeFolder);
        prepareHydratedFolder(fakeFolder, *vfs);
        QVERIFY(vfs->setPinState(u"A"_s, PinState::OnlineOnly));
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(dbRecord(fakeFolder, u"A/a1"_s)._type, ItemTypeVirtualFile);
        QVERIFY(vfs->setPinState(u"A/a1"_s, PinState::AlwaysLocal));

        auto failDownload = true;
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (failDownload && op == QNetworkAccessManager::GetOperation && request.url().path().endsWith(u"/a1"_s)) {
                return new FakeErrorReply(op, request, &fakeFolder.syncEngine(), 503);
            }
            return nullptr;
        });
        fakeFolder.remoteModifier().rename(u"A"_s, u"B"_s);
        QVERIFY(!fakeFolder.syncOnce());

        failDownload = false;
        fakeFolder.syncJournal().wipeErrorBlacklist();
        QVERIFY(fakeFolder.syncOnce());

        QCOMPARE(dbRecord(fakeFolder, u"B/a1"_s)._type, ItemTypeFile);
        QCOMPARE(QFileInfo(fakeFolder.localPath() + u"B/a1"_s).size(), 64);
    }

    void testUnchangedItemsAreNotSyncedAgain()
    {
        FakeFolder fakeFolder{FileInfo{}};
        auto vfs = setupVfs(fakeFolder);
        prepareHydratedFolder(fakeFolder, *vfs);
        QVERIFY(fakeFolder.syncOnce());

        ItemCompletedSpy completeSpy(fakeFolder);
        QVERIFY(fakeFolder.syncOnce());

        for (const auto &arguments : std::as_const(completeSpy)) {
            const auto item = arguments.first().value<SyncFileItemPtr>();
            QVERIFY2(item->_instruction == CSYNC_INSTRUCTION_NONE, qPrintable(u"%1 was synced again"_s.arg(item->_file)));
        }
    }

    void testPlaceholdersAreInSync()
    {
        FakeFolder fakeFolder{FileInfo{}};
        auto vfs = setupVfs(fakeFolder);
        prepareHydratedFolder(fakeFolder, *vfs);

        for (const auto &path : {u"A"_s, u"A/a1"_s}) {
            const auto absolutePath = fakeFolder.localPath() + path;
            QVERIFY(vfs->isPlaceHolderInSync(absolutePath));
            const auto item = SyncFileItem::fromSyncJournalFileRecord(dbRecord(fakeFolder, path));
            QVERIFY(vfs->updatePlaceholderMarkInSync(absolutePath, *item));
        }
    }
};

QTEST_GUILESS_MAIN(TestSyncOpenVfs)
#include "testsyncopenvfs.moc"
