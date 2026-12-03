/*
 * SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2018 ownCloud, Inc.
 * SPDX-License-Identifier: CC0-1.0
 * 
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include "syncenginetestutils.h"

#ifdef Q_OS_LINUX
#include "common/vfs.h"
#include <QScopeGuard>
#endif

#include <QtTest>

using namespace OCC;

#ifdef Q_OS_LINUX
using namespace Qt::StringLiterals;
namespace
{

class MockCfApiVfs : public VfsOff
{
public:
    using VfsOff::VfsOff;
    [[nodiscard]] Mode mode() const override
    {
        return Vfs::WindowsCfApi;
    }
};

} // namespace
#endif

class TestSyncDelete : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void initTestCase()
    {
        OCC::Logger::instance()->setLogFlush(true);
        OCC::Logger::instance()->setLogDebug(true);

        QStandardPaths::setTestModeEnabled(true);
    }

    void testRemoteRemovalKeepsExcludedDirectoryDuringIncrementalDiscovery()
    {
        using namespace Qt::StringLiterals;

        auto folder = FakeFolder{FileInfo::A12_B12_C12_S12()};
        folder.syncEngine().excludedFiles().addManualExclude(u".git"_s);
        folder.localModifier().mkdir(u"A/.git"_s);
        folder.localModifier().insert(u"A/.git/config"_s);
        folder.localModifier().insert(u"A/.git/HEAD"_s);
        QVERIFY(folder.syncOnce());

        const auto local = QDir(folder.localPath());
        QVERIFY(local.exists(u"A/.git/config"_s));
        QVERIFY(local.exists(u"A/.git/HEAD"_s));
        QVERIFY(!folder.currentRemoteState().find(u"A/.git"_s));

        folder.syncEngine().setLocalDiscoveryOptions(LocalDiscoveryStyle::DatabaseAndFilesystem, {});
        folder.remoteModifier().remove(u"A"_s);
        QVERIFY(folder.syncOnce());

        QVERIFY(!local.exists(u"A/a1"_s));
        QVERIFY(local.exists(u"A/.git/config"_s));
        QVERIFY(local.exists(u"A/.git/HEAD"_s));
        QVERIFY(!folder.currentRemoteState().find(u"A"_s));
    }

    void testDeleteDirectoryWithNewFile()
    {
        FakeFolder fakeFolder{ FileInfo::A12_B12_C12_S12() };

        // Remove a directory on the server with new files on the client
        fakeFolder.remoteModifier().remove("A");
        fakeFolder.localModifier().insert("A/hello.txt");

        // Symmetry
        fakeFolder.localModifier().remove("B");
        fakeFolder.remoteModifier().insert("B/hello.txt");

        QVERIFY(fakeFolder.syncOnce());

        // A/a1 must be gone because the directory was removed on the server, but hello.txt must be there
        QVERIFY(!fakeFolder.currentRemoteState().find("A/a1"));
        QVERIFY(!fakeFolder.currentRemoteState().find("A/hello.txt"));

        // Symmetry
        QVERIFY(!fakeFolder.currentRemoteState().find("B/b1"));
        QVERIFY(!fakeFolder.currentRemoteState().find("B/hello.txt"));

        // hello.txt is kept locally without being uploaded
        auto localState = fakeFolder.currentLocalState();
        QVERIFY(!localState.find("A/a1"));
        QVERIFY(localState.find("A/hello.txt"));
        localState.remove("A");
        QCOMPARE(localState, fakeFolder.currentRemoteState());
    }

    void testRemoteDirectoryRemovalKeepsUnsyncedLocalFiles_data()
    {
        QTest::addColumn<bool>("discoverLocalDirectories");

        QTest::newRow("full local discovery") << true;
        QTest::newRow("database-only local discovery") << false;
    }

    // A directory that disappears on the server, for example a team folder whose app got
    // disabled, must only lose the local files the client knows to be synced and unchanged.
    void testRemoteDirectoryRemovalKeepsUnsyncedLocalFiles()
    {
        QFETCH(bool, discoverLocalDirectories);

        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        fakeFolder.syncEngine().excludedFiles().addManualExclude(QStringLiteral("*.ignored"));
        fakeFolder.remoteModifier().mkdir(QStringLiteral("A/sub"));
        fakeFolder.remoteModifier().insert(QStringLiteral("A/sub/s1"));
        fakeFolder.remoteModifier().mkdir(QStringLiteral("A/nested"));
        fakeFolder.remoteModifier().mkdir(QStringLiteral("A/nested/deeper"));
        fakeFolder.remoteModifier().insert(QStringLiteral("A/nested/deeper/d1"));
        QVERIFY(fakeFolder.syncOnce());

        const QStringList unsyncedFiles{
            QStringLiteral("A/excluded.ignored"),
            QStringLiteral("A/new.txt"),
            QStringLiteral("A/sub/excluded.ignored"),
            QStringLiteral("A/sub/new.txt"),
            // only the innermost folder holds an unsynced file
            QStringLiteral("A/nested/deeper/excluded.ignored"),
        };
        for (const auto &file : unsyncedFiles) {
            fakeFolder.localModifier().insert(file);
        }
        fakeFolder.localModifier().appendByte(QStringLiteral("A/a2"));
        const QStringList keptFiles = unsyncedFiles + QStringList{QStringLiteral("A/a2")};

        const auto existsLocally = [&fakeFolder](const QString &relativePath) {
            return QFileInfo::exists(fakeFolder.localPath() + relativePath);
        };
        const auto missingKeptFiles = [&] {
            QStringList missing;
            for (const auto &file : keptFiles) {
                if (!existsLocally(file)) {
                    missing.append(file);
                }
            }
            return missing;
        };

        // New and modified files are reported as kept, so the client lists them as not synchronized.
        // Excluded files keep their own ignore reason and stay unlisted like every excluded file.
        auto completeSpy = ItemCompletedSpy{fakeFolder};
        const auto checkReportedKeptItems = [&completeSpy] {
            for (const auto &file : {QStringLiteral("A/new.txt"), QStringLiteral("A/sub/new.txt"), QStringLiteral("A/a2")}) {
                const auto item = completeSpy.findItem(file);
                QVERIFY2(item, qPrintable(file));
                QCOMPARE(item->_instruction, CSYNC_INSTRUCTION_IGNORE);
                QCOMPARE(item->_status, SyncFileItem::FileIgnored);
                QVERIFY2(item->_isKeptInsideRemotelyDeletedFolder, qPrintable(file));
                QVERIFY(!item->_errorString.isEmpty());
            }
            const auto excludedItem = completeSpy.findItem(QStringLiteral("A/excluded.ignored"));
            QVERIFY(excludedItem);
            QVERIFY(!excludedItem->_isKeptInsideRemotelyDeletedFolder);
        };

        fakeFolder.remoteModifier().remove(QStringLiteral("A"));
        if (!discoverLocalDirectories) {
            fakeFolder.syncEngine().setLocalDiscoveryOptions(LocalDiscoveryStyle::DatabaseAndFilesystem, {});
        }
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(missingKeptFiles(), QStringList{});
        QVERIFY(!existsLocally(QStringLiteral("A/a1")));
        QVERIFY(!existsLocally(QStringLiteral("A/sub/s1")));
        QVERIFY(!existsLocally(QStringLiteral("A/nested/deeper/d1")));
        QVERIFY(!fakeFolder.currentRemoteState().find(QStringLiteral("A")));
        checkReportedKeptItems();
        if (QTest::currentTestFailed()) {
            return;
        }

        // The kept files stay local only: a follow-up sync neither deletes nor uploads them,
        // and still reports them.
        completeSpy.clear();
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(missingKeptFiles(), QStringList{});
        QVERIFY(!fakeFolder.currentRemoteState().find(QStringLiteral("A")));
        checkReportedKeptItems();
    }

    void issue1329()
    {
        FakeFolder fakeFolder{ FileInfo::A12_B12_C12_S12() };

        fakeFolder.localModifier().remove("B");
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        // Add a directory that was just removed in the previous sync:
        fakeFolder.localModifier().mkdir("B");
        fakeFolder.localModifier().insert("B/b1");
        QVERIFY(fakeFolder.syncOnce());
        QVERIFY(fakeFolder.currentRemoteState().find("B/b1"));
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
    }

#ifdef Q_OS_LINUX
    void testRemoteDeleteWithTrash_data()
    {
        QTest::addColumn<QStringList>("journalPaths");
        QTest::addColumn<bool>("trashAvailable");

        QTest::newRow("file-to-trash") << QStringList{u"B/b1"_s} << true;
        QTest::newRow("file-fallback") << QStringList{u"B/b1"_s} << false;
        QTest::newRow("directory-fallback") << QStringList{u"A"_s, u"A/a1"_s, u"A/a2"_s} << false;
    }

    void testRemoteDeleteWithTrash()
    {
        QFETCH(QStringList, journalPaths);
        QFETCH(bool, trashAvailable);

        auto fakeFolder = FakeFolder{FileInfo::A12_B12_C12_S12()};
        fakeFolder.switchToVfs(QSharedPointer<MockCfApiVfs>::create());
        const auto &relativePath = journalPaths.constFirst();
        const auto localPath = fakeFolder.localPath() + relativePath;
        QVERIFY(QFileInfo::exists(localPath));

        auto &journal = fakeFolder.syncJournal();
        auto record = SyncJournalFileRecord{};
        for (const auto &path : journalPaths) {
            QVERIFY(journal.getFileRecord(path, &record));
            QVERIFY(record.isValid());
        }

        auto syncOptions = fakeFolder.syncEngine().syncOptions();
        syncOptions._moveFilesToTrash = true;
        fakeFolder.syncEngine().setSyncOptions(syncOptions);

        auto dataHome = QTemporaryDir{};
        QVERIFY(dataHome.isValid());
        const auto previousDataHome = qgetenv("XDG_DATA_HOME");
        const auto previousTestMode = QStandardPaths::isTestModeEnabled();
        const auto restoreDataHome = qScopeGuard([previousDataHome, previousTestMode] {
            if (previousDataHome.isNull()) {
                qunsetenv("XDG_DATA_HOME");
            } else {
                qputenv("XDG_DATA_HOME", previousDataHome);
            }
            QStandardPaths::setTestModeEnabled(previousTestMode);
        });
        // Test mode makes QStandardPaths ignore XDG_DATA_HOME.
        QStandardPaths::setTestModeEnabled(false);
        QVERIFY(qputenv("XDG_DATA_HOME", QFile::encodeName(dataHome.path())));
        if (!trashAvailable) {
            // A regular file at Trash stops Qt from opening the trash directory.
            auto blocker = QFile{dataHome.filePath(u"Trash"_s)};
            QVERIFY(blocker.open(QIODevice::WriteOnly));
            QVERIFY(!QFile::moveToTrash(localPath));
            QVERIFY(QFileInfo::exists(localPath));
        }

        auto completed = ItemCompletedSpy{fakeFolder};
        fakeFolder.remoteModifier().remove(relativePath);
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(completed.findItem(relativePath)->_status, SyncFileItem::Success);
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        for (const auto &path : journalPaths) {
            QVERIFY(journal.getFileRecord(path, &record));
            QVERIFY(!record.isValid());
        }

        const auto trashedPath = dataHome.filePath(u"Trash/files/"_s + QFileInfo{relativePath}.fileName());
        QCOMPARE(QFileInfo::exists(trashedPath), trashAvailable);
    }
#endif
};

QTEST_GUILESS_MAIN(TestSyncDelete)
#include "testsyncdelete.moc"
