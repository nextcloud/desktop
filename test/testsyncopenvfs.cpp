/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "common/vfs.h"
#include "hydrationjob.h"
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

bool setPlaceholderState(const QString &absolutePath, ::OpenVFS::Constants::States state)
{
    auto attributes = ::OpenVFS::PlaceHolderAttributes::fromAttributes(FileSystem::toFilesystemPath(absolutePath));
    if (!attributes) {
        return false;
    }
    attributes->state = state;
    const auto data = attributes->toData();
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

    // A/a1 and A/a2 as dehydrated placeholders.
    static void prepareDehydratedFolder(FakeFolder &fakeFolder, Vfs &vfs)
    {
        prepareHydratedFolder(fakeFolder, vfs);
        QVERIFY(vfs.setPinState(u"A"_s, PinState::OnlineOnly));
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(dbRecord(fakeFolder, u"A/a2"_s)._type, ItemTypeVirtualFile);
        QCOMPARE(placeholderAttributes(fakeFolder, u"A/a2"_s)->state, ::OpenVFS::Constants::States::DeHydrated);
    }

    static void verifyDehydrated(FakeFolder &fakeFolder, const QString &path)
    {
        const auto record = dbRecord(fakeFolder, path);
        QCOMPARE(record._type, ItemTypeVirtualFile);
        const auto attributes = placeholderAttributes(fakeFolder, path);
        QVERIFY(attributes);
        QCOMPARE(attributes->state, ::OpenVFS::Constants::States::DeHydrated);
        QCOMPARE(attributes->size, static_cast<std::size_t>(record._fileSize));
        QCOMPARE(QFileInfo(fakeFolder.localPath() + path).size(), 0);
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

    void testFailedHydrationRestoresThePlaceholder()
    {
        FakeFolder fakeFolder{FileInfo{}};
        auto vfs = setupVfs(fakeFolder);
        prepareDehydratedFolder(fakeFolder, *vfs);
        const auto record = dbRecord(fakeFolder, u"A/a2"_s);
        fakeFolder.setServerOverride([](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (op == QNetworkAccessManager::GetOperation && request.url().path().endsWith(u"A/a2"_s)) {
                return new FakeErrorReply(op, request, nullptr, 500);
            }
            return nullptr;
        });

        auto *hydration = vfs->hydrateFile(record._fileId, fakeFolder.localPath() + u"A/a2"_s);
        QVERIFY(hydration);
        QSignalSpy errorSpy(hydration, &HydrationJob::error);
        hydration->start();
        QVERIFY(errorSpy.wait());

        verifyDehydrated(fakeFolder, u"A/a2"_s);
        QCOMPARE(QFileInfo(fakeFolder.localPath() + u"A/a2"_s).lastModified().toSecsSinceEpoch(), record._modtime);

        // the next access can download the file again
        fakeFolder.setServerOverride({});
        auto *retry = vfs->hydrateFile(record._fileId, fakeFolder.localPath() + u"A/a2"_s);
        QVERIFY(retry);
        QSignalSpy finishedSpy(retry, &HydrationJob::finished);
        retry->start();
        QVERIFY(finishedSpy.wait());
        QCOMPARE(placeholderAttributes(fakeFolder, u"A/a2"_s)->state, ::OpenVFS::Constants::States::Hydrated);
        QCOMPARE(QFileInfo(fakeFolder.localPath() + u"A/a2"_s).size(), 64);
    }

    void testHydrationWithoutContentLength_data()
    {
        QTest::addColumn<qint64>("missingBytes");
        QTest::addColumn<bool>("succeeds");
        QTest::newRow("complete") << qint64{0} << true;
        QTest::newRow("truncated") << qint64{1} << false;
    }

    void testHydrationWithoutContentLength()
    {
        QFETCH(qint64, missingBytes);
        QFETCH(bool, succeeds);
        FakeFolder fakeFolder{FileInfo{}};
        auto vfs = setupVfs(fakeFolder);
        prepareDehydratedFolder(fakeFolder, *vfs);
        const auto record = dbRecord(fakeFolder, u"A/a2"_s);
        const auto body = QByteArray(record._fileSize - missingBytes, 'x');
        fakeFolder.setServerOverride([&body](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (op == QNetworkAccessManager::GetOperation && request.url().path().endsWith(u"A/a2"_s)) {
                auto *reply = new FakePayloadReply(op, request, body, nullptr);
                reply->_sendContentLength = false;
                reply->_additionalHeaders.insert(QNetworkRequest::ETagHeader, "\"etag\""_ba);
                return reply;
            }
            return nullptr;
        });

        auto *hydration = vfs->hydrateFile(record._fileId, fakeFolder.localPath() + u"A/a2"_s);
        QVERIFY(hydration);
        QSignalSpy finishedSpy(hydration, &HydrationJob::finished);
        QSignalSpy errorSpy(hydration, &HydrationJob::error);
        hydration->start();
        QTRY_COMPARE(finishedSpy.count() + errorSpy.count(), 1);

        QCOMPARE(finishedSpy.count(), succeeds ? 1 : 0);
        if (succeeds) {
            QCOMPARE(placeholderAttributes(fakeFolder, u"A/a2"_s)->state, ::OpenVFS::Constants::States::Hydrated);
            QCOMPARE(QFileInfo(fakeFolder.localPath() + u"A/a2"_s).size(), record._fileSize);
        } else {
            verifyDehydrated(fakeFolder, u"A/a2"_s);
        }
    }

    void testFailedHydrationLeavesAReplacedFileAlone_data()
    {
        QTest::addColumn<::OpenVFS::Constants::States>("state");

        QTest::newRow("new file") << ::OpenVFS::Constants::States::Hydrated;
        QTest::newRow("other hydrating placeholder") << ::OpenVFS::Constants::States::Hydrating;
    }

    void testFailedHydrationLeavesAReplacedFileAlone()
    {
        QFETCH(::OpenVFS::Constants::States, state);
        FakeFolder fakeFolder{FileInfo{}};
        auto vfs = setupVfs(fakeFolder);
        prepareDehydratedFolder(fakeFolder, *vfs);
        const auto record = dbRecord(fakeFolder, u"A/a2"_s);
        fakeFolder.setServerOverride([](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (op == QNetworkAccessManager::GetOperation && request.url().path().endsWith(u"A/a2"_s)) {
                return new FakeErrorReply(op, request, nullptr, 500);
            }
            return nullptr;
        });
        const auto localPath = fakeFolder.localPath() + u"A/a2"_s;
        auto *hydration = vfs->hydrateFile(record._fileId, localPath);
        QVERIFY(hydration);
        QSignalSpy errorSpy(hydration, &HydrationJob::error);
        hydration->start();

        // another file takes the place of the placeholder before the download fails
        const auto contents = QByteArray(32, 'r');
        QVERIFY(QFile::remove(localPath));
        QFile replacement(localPath);
        QVERIFY(replacement.open(QFile::WriteOnly));
        QCOMPARE(replacement.write(contents), contents.size());
        replacement.close();
        QVERIFY(writeDefaultAttributes(localPath));
        QVERIFY(setPlaceholderState(localPath, state));
        QVERIFY(errorSpy.wait());

        QVERIFY(replacement.open(QFile::ReadOnly));
        QCOMPARE(replacement.readAll(), contents);
    }

    void testInterruptedHydrationIsRestoredAndNotUploaded()
    {
        FakeFolder fakeFolder{FileInfo{}};
        auto vfs = setupVfs(fakeFolder);
        prepareDehydratedFolder(fakeFolder, *vfs);
        const auto remoteBefore = fakeFolder.currentRemoteState();

        // the client quit while it downloaded A/a2: partial data, still hydrating, new modification time
        const auto localPath = fakeFolder.localPath() + u"A/a2"_s;
        QFile file(localPath);
        QVERIFY(file.open(QFile::WriteOnly | QFile::Truncate));
        QCOMPARE(file.write(QByteArray(16, 'x')), 16);
        file.close();
        QVERIFY(setPlaceholderState(localPath, ::OpenVFS::Constants::States::Hydrating));

        QVERIFY(fakeFolder.syncOnce());

        QCOMPARE(fakeFolder.currentRemoteState(), remoteBefore);
        verifyDehydrated(fakeFolder, u"A/a2"_s);
    }

    void testRunningHydrationIsLeftAlone()
    {
        FakeFolder fakeFolder{FileInfo{}};
        auto vfs = setupVfs(fakeFolder);
        prepareDehydratedFolder(fakeFolder, *vfs);
        const auto remoteBefore = fakeFolder.currentRemoteState();
        const auto record = dbRecord(fakeFolder, u"A/a2"_s);

        auto *hydration = vfs->hydrateFile(record._fileId, fakeFolder.localPath() + u"A/a2"_s);
        QVERIFY(hydration);
        QVERIFY(fakeFolder.syncOnce());

        QCOMPARE(fakeFolder.currentRemoteState(), remoteBefore);
        QCOMPARE(placeholderAttributes(fakeFolder, u"A/a2"_s)->state, ::OpenVFS::Constants::States::Hydrating);

        QSignalSpy finishedSpy(hydration, &HydrationJob::finished);
        hydration->start();
        QVERIFY(finishedSpy.wait());
        QCOMPARE(placeholderAttributes(fakeFolder, u"A/a2"_s)->state, ::OpenVFS::Constants::States::Hydrated);
        QCOMPARE(QFileInfo(fakeFolder.localPath() + u"A/a2"_s).size(), 64);
    }
};

QTEST_GUILESS_MAIN(TestSyncOpenVfs)
#include "testsyncopenvfs.moc"
