/*
 * SPDX-FileCopyrightText: 2021 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2018 ownCloud GmbH
 * SPDX-License-Identifier: CC0-1.0
 *
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include "syncenginetestutils.h"
#include <QFile>
#include <QScopeGuard>
#include <QSignalSpy>
#include <QTemporaryDir>
#include <QTemporaryFile>
#include <QtTest>
#include <discoveryphase.h>
#include <localdiscoverytracker.h>
#include <syncengine.h>

#include <owncloudpropagator.h>
#include <vio/csync_vio_local.h>

#include <filesystem>
#include <functional>
#include <system_error>

#ifndef Q_OS_WIN
#include <sys/stat.h>
#include <unistd.h>
#else
#include <QProcess>
#endif

using namespace OCC;
using namespace Qt::StringLiterals;

namespace
{
using FolderChange = std::function<void(FakeFolder &)>;
}

class TestLocalDiscovery : public QObject
{
    Q_OBJECT

    static void replaceDirectoryDuringListing(FakeFolder &folder, SyncEngine &engine, const QString &localPath, const QString &remotePath)
    {
        folder.setServerOverride([&folder, &engine, localPath, remotePath](auto op, QNetworkRequest request, QIODevice *) -> QNetworkReply * {
            if (request.attribute(QNetworkRequest::CustomVerbAttribute).toString() != u"PROPFIND"_s || getFilePathFromUrl(request.url()) != remotePath) {
                return nullptr;
            }
            folder.localModifier().remove(localPath);
            folder.localModifier().insert(localPath);
            request.setTransferTimeout(0);
            auto *reply = new FakeHangingReply(op, request, &engine);
            if (remotePath.isEmpty()) {
                // A root error must not finish the sync twice if the pending reply fails.
                connect(&engine, &SyncEngine::syncError, reply, &QNetworkReply::abort);
            }
            return reply;
        });
    }

private Q_SLOTS:
    void initTestCase()
    {
        OCC::Logger::instance()->setLogFlush(true);
        OCC::Logger::instance()->setLogDebug(true);

        QStandardPaths::setTestModeEnabled(true);
    }

    void testChildExcludeListKeepsGlobalDirectoryRule()
    {
        auto folder = FakeFolder{FileInfo{}};
        folder.syncEngine().excludedFiles().addManualExclude(u"]cache/"_s);
        folder.localModifier().mkdir(u"project"_s);
        QFile rules(QDir(folder.localPath()).filePath(u"project/.sync-exclude.lst"_s));
        QVERIFY(rules.open(QIODevice::WriteOnly));
        const auto pattern = "*.local\n"_ba;
        QCOMPARE(rules.write(pattern), pattern.size());
        rules.close();

        folder.localModifier().mkdir(u"project/cache"_s);
        folder.localModifier().insert(u"project/cache/data"_s);
        folder.localModifier().insert(u"project/config.local"_s);
        folder.localModifier().insert(u"project/readme"_s);
        QVERIFY(folder.syncOnce());

        auto remote = folder.currentRemoteState();
        QVERIFY(remote.find(u"project/readme"_s));
        QVERIFY(!remote.find(u"project/config.local"_s));
        QVERIFY(!remote.find(u"project/cache"_s));
    }

    void testFileOpenedAsDirectoryCompletesDiscoveryJob()
    {
        QTemporaryFile file;
        QVERIFY(file.open());
        DiscoverySingleLocalDirectoryJob job({}, file.fileName(), nullptr, false);
        const QSignalSpy errorSpy(&job, &DiscoverySingleLocalDirectoryJob::finishedNonFatalError);
        const QSignalSpy listingSpy(&job, &DiscoverySingleLocalDirectoryJob::finished);
        job.run();
        QCOMPARE(errorSpy.size(), 1);
        QVERIFY(listingSpy.isEmpty());
    }

    void testDirectoryReplacedDuringDiscovery()
    {
        auto tree = FileInfo::A12_B12_C12_S12();
        tree.mkdir(u"A/sub"_s);
        tree.insert(u"A/sub/file.txt"_s);
        FakeFolder folder(tree);
        auto options = folder.syncEngine().syncOptions();
        options._parallelNetworkJobs = 1;
        folder.syncEngine().setSyncOptions(options);
        folder.remoteModifier().appendByte(u"A/sub/file.txt"_s);
        auto expected = folder.currentRemoteState();
        expected.insert(u"sibling.txt"_s);
        folder.localModifier().insert(u"sibling.txt"_s);
        replaceDirectoryDuringListing(folder, folder.syncEngine(), u"A/sub"_s, u"A/sub"_s);

        const ItemCompletedSpy completeSpy(folder);
        QSignalSpy finishedSpy(&folder.syncEngine(), &SyncEngine::finished);
        folder.scheduleSync();
        QVERIFY(finishedSpy.wait());
        QCOMPARE(completeSpy.findItem(u"A/sub"_s)->_instruction, CSYNC_INSTRUCTION_IGNORE);
        QCOMPARE(folder.currentRemoteState(), expected);

        // An empty replacement must get the newer server file on the next sync.
        folder.setServerOverride({});
        folder.localModifier().remove(u"A/sub"_s);
        folder.localModifier().mkdir(u"A/sub"_s);
        QVERIFY(folder.syncOnce());
        QCOMPARE(folder.currentRemoteState(), expected);
        QCOMPARE(folder.currentLocalState(), expected);
    }

    void testAbortedListingLeavesJournalClosed()
    {
        auto tree = FileInfo{};
        tree.mkdir(u"A"_s);
        FakeFolder folder(tree);
        folder.remoteModifier().insert(u"A/file"_s);
        replaceDirectoryDuringListing(folder, folder.syncEngine(), u"A"_s, u"A"_s);
        connect(folder.networkAccessManager(), &QNetworkAccessManager::finished, &folder.syncEngine(), [&folder](QNetworkReply *reply) {
            if (reply->error() == QNetworkReply::OperationCanceledError) {
                folder.syncEngine().abort();
                folder.syncJournal().close();
            }
        });

        QVERIFY(!folder.syncOnce());
        QVERIFY(!folder.syncJournal().isOpen());
    }

    void testRootReplacedDuringDiscoveryFinishesOnce()
    {
        FakeFolder folder(FileInfo{});
        folder.localModifier().mkdir(u"root"_s);
        SyncEngine engine(folder.account(), folder.localPath() + u"root/"_s, folder.syncEngine().syncOptions(), {}, &folder.syncJournal());
        replaceDirectoryDuringListing(folder, engine, u"root"_s, {});

        static thread_local auto warnings = QStringList{};
        warnings.clear();
        const auto previous = qInstallMessageHandler([](QtMsgType type, const QMessageLogContext &context, const QString &message) {
            const auto category = QLatin1StringView(context.category);
            if (type == QtWarningMsg && (category == "nextcloud.sync.networkjob"_L1 || category == "nextcloud.sync.discovery"_L1)) {
                warnings.append(message);
            }
        });
        const auto restoreHandler = qScopeGuard([previous] {
            qInstallMessageHandler(previous);
        });
        QSignalSpy finished(&engine, &SyncEngine::finished);
        engine.startSync();
        QVERIFY(finished.wait());
        QCOMPARE(finished.size(), 1);
        QVERIFY(!finished.first().first().toBool());
        QCOMPARE(warnings, QStringList{});
    }

    void testCaseOnlyRenameWithReplacement()
    {
        FakeFolder folder(FileInfo::A12_B12_C12_S12());
        auto &local = folder.localModifier();
        // Create the replacement while the original still occupies its inode.
        local.insert(u"A/tmp"_s);
        local.remove(u"A/a1"_s);
        local.rename(u"A/tmp"_s, u"A/A1"_s);
        const auto expected = folder.currentLocalState();

        // The upload succeeds, but the old spelling still needs to be removed on retry.
        folder.serverErrorPaths().append(u"A/a1"_s);
        const ItemCompletedSpy completed(folder);
        QVERIFY(!folder.syncOnce());
        QCOMPARE(completed.findItem(u"A/a1"_s)->_instruction, CSYNC_INSTRUCTION_REMOVE);
        QVERIFY(folder.dbState().find(u"A/A1"_s));
        QVERIFY(folder.currentRemoteState().find(u"A/a1"_s));

        folder.serverErrorPaths().clear();
        folder.syncJournal().wipeErrorBlacklistEntry(u"A/a1"_s);
        QVERIFY(folder.syncOnce());
        QCOMPARE(folder.currentRemoteState(), expected);
        QVERIFY(folder.syncOnce());
        QCOMPARE(folder.currentRemoteState(), expected);
    }

#ifndef Q_OS_WIN
    void testStatErrorDoesNotDeleteRemoteFiles()
    {
        if (geteuid() == 0) {
            QSKIP("Needs a non root user so stat() fails inside an unsearchable directory");
        }

        FakeFolder fakeFolder{FileInfo { }};
        fakeFolder.localModifier().mkdir("sub");
        fakeFolder.localModifier().insert("sub/a.txt", 100);
        fakeFolder.localModifier().insert("sub/b.txt", 100);
        fakeFolder.localModifier().mkdir("sub/inner");
        fakeFolder.localModifier().mkdir("sub/inner/deep");
        fakeFolder.localModifier().insert("sub/inner/deep/c.txt", 100);
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        fakeFolder.localModifier().remove(u"sub/b.txt"_s);
        const auto subPath = fakeFolder.localPath() + QStringLiteral("sub");
        QVERIFY(QFile::setPermissions(subPath, QFileDevice::ReadOwner));
        const ItemCompletedSpy completed(fakeFolder);
        fakeFolder.syncOnce();

        QFile::setPermissions(subPath, QFileDevice::ReadOwner | QFileDevice::WriteOwner | QFileDevice::ExeOwner);

        QCOMPARE(completed.findItem(u"sub/b.txt"_s)->_status, SyncFileItem::SoftError);
        QVERIFY(fakeFolder.currentRemoteState().find("sub/a.txt"));
        QVERIFY(fakeFolder.currentRemoteState().find("sub/b.txt"));
        QVERIFY(fakeFolder.currentRemoteState().find("sub/inner/deep/c.txt"));

        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        // A server side removal of the parent must not turn into a local removal either.
        QVERIFY(QFile::setPermissions(subPath, QFileDevice::ReadOwner));
        fakeFolder.remoteModifier().remove("sub");
        ItemCompletedSpy completeSpy(fakeFolder);

        fakeFolder.syncOnce();

        QFile::setPermissions(subPath, QFileDevice::ReadOwner | QFileDevice::WriteOwner | QFileDevice::ExeOwner);

        QVERIFY(completeSpy.findItem("sub")->_instruction != CSYNC_INSTRUCTION_REMOVE);
        QVERIFY(QFileInfo::exists(subPath + QStringLiteral("/a.txt")));
    }

    void testUnlistedItemSurvivesUntilRemoved_data()
    {
        QTest::addColumn<QString>("path");
        QTest::newRow("file") << u"A/a1"_s;
        QTest::newRow("folder") << u"A"_s;
    }

    void testUnlistedItemSurvivesUntilRemoved()
    {
        QFETCH(QString, path);
        FakeFolder folder(FileInfo::A12_B12_C12_S12());
        auto &local = folder.localModifier();
        const auto fifo = QString{folder.localPath() + path};
        if (path == u"A/a1"_s && !QFileInfo::exists(folder.localPath() + u"A/A1"_s)) {
            // Keep the journal inode under a different spelling, beside the unlisted FIFO.
            local.rename(path, u"A/A1"_s);
            local.appendByte(u"A/A1"_s);
        } else {
            local.remove(path);
        }
        local.remove(u"B/b1"_s);
        QVERIFY(mkfifo(QFile::encodeName(fifo).constData(), S_IRUSR | S_IWUSR) == 0);

        const ItemCompletedSpy completed(folder);
        folder.syncOnce();
        QCOMPARE(completed.findItem(path)->_status, SyncFileItem::SoftError);
        QVERIFY(folder.currentRemoteState().find(u"A/a1"_s));
        QVERIFY(!folder.currentRemoteState().find(u"B/b1"_s));

        QVERIFY(QFile::remove(fifo));
        const auto expected = folder.currentLocalState();
        QVERIFY(folder.syncOnce());
        QCOMPARE(folder.currentRemoteState(), expected);
    }

    void testUnlistedFolderWithIgnoredServerFiles()
    {
        FakeFolder folder(FileInfo::A12_B12_C12_S12());
        auto record = SyncJournalFileRecord{};
        QVERIFY(folder.syncJournal().getFileRecord(u"A"_s, &record));
        QVERIFY(record.isValid());
        record._serverHasIgnoredFiles = true;
        QVERIFY(folder.syncJournal().setFileRecord(record).isValid());

        folder.localModifier().remove(u"A"_s);
        const ItemCompletedSpy completed(folder);
        QVERIFY(mkfifo(QFile::encodeName(folder.localPath() + u"A"_s).constData(), S_IRUSR | S_IWUSR) == 0);
        folder.syncOnce();

        QCOMPARE(completed.findItem(u"A"_s)->_status, SyncFileItem::SoftError);
        QVERIFY(folder.currentRemoteState().find(u"A/a1"_s));
    }
#else
    void testStatErrorDoesNotDeleteRemoteFiles()
    {
        FakeFolder fakeFolder{FileInfo{}};
        fakeFolder.localModifier().insert("a.txt", 100);
        fakeFolder.localModifier().insert("b.txt", 100);
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        const auto filePath = fakeFolder.localPath() + u"a.txt"_s;
        const auto userName = qEnvironmentVariable("USERNAME");
        const auto restoreAccess = [&filePath, &userName] {
            return QProcess::execute(u"icacls"_s, {filePath, u"/remove:d"_s, userName});
        };

        // Denying SYNCHRONIZE makes the open in csync_vio_local_stat() fail. Denying read attributes does not.
        QCOMPARE(QProcess::execute(u"icacls"_s, {filePath, u"/deny"_s, u"%1:(S)"_s.arg(userName)}), 0);
        const auto restoreGuard = qScopeGuard([&restoreAccess] {
            restoreAccess();
        });

        auto entry = csync_file_stat_t{};
        QCOMPARE(csync_vio_local_stat(filePath, &entry, false), -1);
        QCOMPARE(entry.error_status, CSYNC_STATUS_INDIVIDUAL_STAT_FAILED);
        fakeFolder.syncOnce();

        QCOMPARE(restoreAccess(), 0);

        QVERIFY(fakeFolder.currentRemoteState().find("a.txt"));
        QVERIFY(fakeFolder.currentRemoteState().find("b.txt"));

        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
    }
#endif

    void testSelectiveSyncQuotaExceededDataLoss()
    {
        FakeFolder fakeFolder{FileInfo{}};

        // folders that fit the quota
        fakeFolder.localModifier().mkdir("big-files");
        fakeFolder.localModifier().insert("big-files/bigfile_A.data", 1000);
        fakeFolder.localModifier().insert("big-files/bigfile_B.data", 1000);
        fakeFolder.localModifier().insert("big-files/bigfile_C.data", 1000);
        fakeFolder.localModifier().mkdir("more-big-files");
        fakeFolder.localModifier().insert("more-big-files/bigfile_A.data", 1000);
        fakeFolder.localModifier().insert("more-big-files/bigfile_B.data", 1000);
        fakeFolder.localModifier().insert("more-big-files/bigfile_C.data", 1000);
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        // folders that won't fit
        fakeFolder.localModifier().mkdir("big-files-wont-fit");
        fakeFolder.localModifier().insert("big-files-wont-fit/bigfile_A.data", 800);
        fakeFolder.localModifier().insert("big-files-wont-fit/bigfile_B.data", 800);
        fakeFolder.localModifier().mkdir("more-big-files-wont-fit");
        fakeFolder.localModifier().insert("more-big-files-wont-fit/bigfile_A.data", 800);
        fakeFolder.localModifier().insert("more-big-files-wont-fit/bigfile_B.data", 800);

        const auto remoteQuota = 600;
        QObject parent;
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *outgoingData) -> QNetworkReply * {
            Q_UNUSED(outgoingData)
            if (op == QNetworkAccessManager::PutOperation) {
                if (request.rawHeader("OC-Total-Length").toInt() > remoteQuota) {
                    return new FakeErrorReply(op, request, &parent, 507);
                }
            }
            return nullptr;
        });

        QVERIFY(!fakeFolder.syncOnce());

        fakeFolder.syncEngine().journal()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, {"big-files-wont-fit/", "more-big-files-wont-fit/"});
        fakeFolder.syncEngine().setLocalDiscoveryOptions(LocalDiscoveryStyle::DatabaseAndFilesystem, {"big-files-wont-fit/", "more-big-files-wont-fit/"});

        QVERIFY(fakeFolder.syncEngine().journal()->wipeErrorBlacklist());
        QVERIFY(fakeFolder.syncOnce());
        QVERIFY(fakeFolder.currentLocalState().find("big-files-wont-fit/bigfile_A.data"));
        QVERIFY(fakeFolder.currentLocalState().find("big-files-wont-fit/bigfile_B.data"));
        QVERIFY(fakeFolder.currentLocalState().find("more-big-files-wont-fit/bigfile_A.data"));
        QVERIFY(fakeFolder.currentLocalState().find("more-big-files-wont-fit/bigfile_B.data"));
        QVERIFY(!fakeFolder.currentRemoteState().find("big-files-wont-fit/bigfile_A.data"));
        QVERIFY(!fakeFolder.currentRemoteState().find("big-files-wont-fit/bigfile_B.data"));
        QVERIFY(!fakeFolder.currentRemoteState().find("more-big-files-wont-fit/bigfile_A.data"));
        QVERIFY(!fakeFolder.currentRemoteState().find("more-big-files-wont-fit/bigfile_B.data"));

        fakeFolder.syncEngine().journal()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, {"big-files-wont-fit/", "more-big-files-wont-fit/", "big-files/"});
        fakeFolder.syncEngine().journal()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncWhiteList, {"more-big-files/"});
        fakeFolder.syncEngine().setLocalDiscoveryOptions(LocalDiscoveryStyle::DatabaseAndFilesystem, {"big-files/", "more-big-files/"});

        QVERIFY(fakeFolder.syncOnce());
        QVERIFY(fakeFolder.currentLocalState().find("big-files-wont-fit/bigfile_A.data"));
        QVERIFY(fakeFolder.currentLocalState().find("big-files-wont-fit/bigfile_B.data"));
        QVERIFY(fakeFolder.currentLocalState().find("more-big-files-wont-fit/bigfile_A.data"));
        QVERIFY(fakeFolder.currentLocalState().find("more-big-files-wont-fit/bigfile_B.data"));
        QVERIFY(!fakeFolder.currentRemoteState().find("big-files-wont-fit/bigfile_A.data"));
        QVERIFY(!fakeFolder.currentRemoteState().find("big-files-wont-fit/bigfile_B.data"));
        QVERIFY(!fakeFolder.currentRemoteState().find("more-big-files-wont-fit/bigfile_A.data"));
        QVERIFY(!fakeFolder.currentRemoteState().find("more-big-files-wont-fit/bigfile_B.data"));

        fakeFolder.syncEngine().journal()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncWhiteList, {"big-files/", "more-big-files/"});
        fakeFolder.syncEngine().journal()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, {"big-files-wont-fit/", "more-big-files-wont-fit/"});
        fakeFolder.syncEngine().setLocalDiscoveryOptions(LocalDiscoveryStyle::DatabaseAndFilesystem, {"big-files/", "more-big-files/"});

        QVERIFY(fakeFolder.syncOnce());
        QVERIFY(fakeFolder.currentLocalState().find("big-files-wont-fit/bigfile_A.data"));
        QVERIFY(fakeFolder.currentLocalState().find("big-files-wont-fit/bigfile_B.data"));
        QVERIFY(fakeFolder.currentLocalState().find("more-big-files-wont-fit/bigfile_A.data"));
        QVERIFY(fakeFolder.currentLocalState().find("more-big-files-wont-fit/bigfile_B.data"));
        QVERIFY(!fakeFolder.currentRemoteState().find("big-files-wont-fit/bigfile_A.data"));
        QVERIFY(!fakeFolder.currentRemoteState().find("big-files-wont-fit/bigfile_B.data"));
        QVERIFY(!fakeFolder.currentRemoteState().find("more-big-files-wont-fit/bigfile_A.data"));
        QVERIFY(!fakeFolder.currentRemoteState().find("more-big-files-wont-fit/bigfile_B.data"));
    }

    // Check correct behavior when local discovery is partially drawn from the db
    void testLocalDiscoveryStyle()
    {
        FakeFolder fakeFolder{ FileInfo::A12_B12_C12_S12() };

        LocalDiscoveryTracker tracker;
        connect(&fakeFolder.syncEngine(), &SyncEngine::itemCompleted, &tracker, &LocalDiscoveryTracker::slotItemCompleted);
        connect(&fakeFolder.syncEngine(), &SyncEngine::finished, &tracker, &LocalDiscoveryTracker::slotSyncFinished);

        // More subdirectories are useful for testing
        fakeFolder.localModifier().mkdir("A/X");
        fakeFolder.localModifier().mkdir("A/Y");
        fakeFolder.localModifier().insert("A/X/x1");
        fakeFolder.localModifier().insert("A/Y/y1");
        tracker.addTouchedPath("A/X");

        tracker.startSyncFullDiscovery();
        QVERIFY(fakeFolder.syncOnce());

        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
        QVERIFY(tracker.localDiscoveryPaths().empty());

        // Test begins
        fakeFolder.localModifier().insert("A/a3");
        fakeFolder.localModifier().insert("A/X/x2");
        fakeFolder.localModifier().insert("A/Y/y2");
        fakeFolder.localModifier().insert("B/b3");
        fakeFolder.remoteModifier().insert("C/c3");
        fakeFolder.remoteModifier().appendByte("C/c1");
        tracker.addTouchedPath("A/X");

        fakeFolder.syncEngine().setLocalDiscoveryOptions(LocalDiscoveryStyle::DatabaseAndFilesystem, tracker.localDiscoveryPaths());

        tracker.startSyncPartialDiscovery();
        QVERIFY(fakeFolder.syncOnce());

        QVERIFY(fakeFolder.currentRemoteState().find("A/a3"));
        QVERIFY(fakeFolder.currentRemoteState().find("A/X/x2"));
        QVERIFY(!fakeFolder.currentRemoteState().find("A/Y/y2"));
        QVERIFY(!fakeFolder.currentRemoteState().find("B/b3"));
        QVERIFY(fakeFolder.currentLocalState().find("C/c3"));
        QCOMPARE(fakeFolder.syncEngine().lastLocalDiscoveryStyle(), LocalDiscoveryStyle::DatabaseAndFilesystem);
        QVERIFY(tracker.localDiscoveryPaths().empty());

        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
        QCOMPARE(fakeFolder.syncEngine().lastLocalDiscoveryStyle(), LocalDiscoveryStyle::FilesystemOnly);
        QVERIFY(tracker.localDiscoveryPaths().empty());
    }

    void testLocalDiscoveryDecision()
    {
        FakeFolder fakeFolder{ FileInfo::A12_B12_C12_S12() };
        auto &engine = fakeFolder.syncEngine();

        QVERIFY(engine.shouldDiscoverLocally(""));
        QVERIFY(engine.shouldDiscoverLocally("A"));
        QVERIFY(engine.shouldDiscoverLocally("A/X"));

        fakeFolder.syncEngine().setLocalDiscoveryOptions(
            LocalDiscoveryStyle::DatabaseAndFilesystem,
            { "A/X", "A/X space", "A/X/beta", "foo bar space/touch", "foo/", "zzz", "zzzz" });

        QVERIFY(engine.shouldDiscoverLocally(""));
        QVERIFY(engine.shouldDiscoverLocally("A"));
        QVERIFY(engine.shouldDiscoverLocally("A/X"));
        QVERIFY(!engine.shouldDiscoverLocally("B"));
        QVERIFY(!engine.shouldDiscoverLocally("A B"));
        QVERIFY(!engine.shouldDiscoverLocally("B/X"));
        QVERIFY(engine.shouldDiscoverLocally("foo bar space"));
        QVERIFY(engine.shouldDiscoverLocally("foo"));
        QVERIFY(!engine.shouldDiscoverLocally("foo bar"));
        QVERIFY(!engine.shouldDiscoverLocally("foo bar/touch"));
        // These are within "A/X" so they should be discovered
        QVERIFY(engine.shouldDiscoverLocally("A/X/alpha"));
        QVERIFY(engine.shouldDiscoverLocally("A/X beta"));
        QVERIFY(engine.shouldDiscoverLocally("A/X/Y"));
        QVERIFY(engine.shouldDiscoverLocally("A/X space"));
        QVERIFY(engine.shouldDiscoverLocally("A/X space/alpha"));
        QVERIFY(!engine.shouldDiscoverLocally("A/Xylo/foo"));
        QVERIFY(engine.shouldDiscoverLocally("zzzz/hello"));
        QVERIFY(!engine.shouldDiscoverLocally("zzza/hello"));

        QEXPECT_FAIL("", "There is a possibility of false positives if the set contains a path "
            "which is a prefix, and that prefix is followed by a character less than '/'", Continue);
        QVERIFY(!engine.shouldDiscoverLocally("A/X o"));

        fakeFolder.syncEngine().setLocalDiscoveryOptions(
            LocalDiscoveryStyle::DatabaseAndFilesystem,
            {});

        QVERIFY(!engine.shouldDiscoverLocally(""));
    }

    // Check whether item success and item failure adjusts the
    // tracker correctly.
    void testTrackerItemCompletion()
    {
        FakeFolder fakeFolder{ FileInfo::A12_B12_C12_S12() };

        LocalDiscoveryTracker tracker;
        connect(&fakeFolder.syncEngine(), &SyncEngine::itemCompleted, &tracker, &LocalDiscoveryTracker::slotItemCompleted);
        connect(&fakeFolder.syncEngine(), &SyncEngine::finished, &tracker, &LocalDiscoveryTracker::slotSyncFinished);
        auto trackerContains = [&](const char *path) {
            return tracker.localDiscoveryPaths().find(path) != tracker.localDiscoveryPaths().end();
        };

        tracker.addTouchedPath("A/spurious");

        fakeFolder.localModifier().insert("A/a3");
        tracker.addTouchedPath("A/a3");

        fakeFolder.localModifier().insert("A/a4");
        fakeFolder.serverErrorPaths().append("A/a4");
        // We're not adding a4 as touched, it's in the same folder as a3 and will be seen.
        // And due to the error it should be added to the explicit list while a3 gets removed.

        fakeFolder.syncEngine().setLocalDiscoveryOptions(LocalDiscoveryStyle::DatabaseAndFilesystem, tracker.localDiscoveryPaths());
        tracker.startSyncPartialDiscovery();
        QVERIFY(!fakeFolder.syncOnce());

        QVERIFY(fakeFolder.currentRemoteState().find("A/a3"));
        QVERIFY(!fakeFolder.currentRemoteState().find("A/a4"));
        QVERIFY(!trackerContains("A/a3"));
        QVERIFY(trackerContains("A/a4"));
        QVERIFY(trackerContains("A/spurious")); // not removed since overall sync not successful

        fakeFolder.syncEngine().setLocalDiscoveryOptions(LocalDiscoveryStyle::FilesystemOnly);
        tracker.startSyncFullDiscovery();
        QVERIFY(!fakeFolder.syncOnce());

        QVERIFY(!fakeFolder.currentRemoteState().find("A/a4"));
        QVERIFY(trackerContains("A/a4")); // had an error, still here
        QVERIFY(!trackerContains("A/spurious")); // removed due to full discovery

        fakeFolder.serverErrorPaths().clear();
        QVERIFY(fakeFolder.syncJournal().wipeErrorBlacklist() != -1);
        tracker.addTouchedPath("A/newspurious"); // will be removed due to successful sync

        fakeFolder.syncEngine().setLocalDiscoveryOptions(LocalDiscoveryStyle::DatabaseAndFilesystem, tracker.localDiscoveryPaths());
        tracker.startSyncPartialDiscovery();
        QVERIFY(fakeFolder.syncOnce());

        QVERIFY(fakeFolder.currentRemoteState().find("A/a4"));
        QVERIFY(tracker.localDiscoveryPaths().empty());
    }

    void testDirectoryAndSubDirectory()
    {
        FakeFolder fakeFolder{ FileInfo::A12_B12_C12_S12() };

        fakeFolder.localModifier().mkdir("A/newDir");
        fakeFolder.localModifier().mkdir("A/newDir/subDir");
        fakeFolder.localModifier().insert("A/newDir/subDir/file", 10);

        auto expectedState = fakeFolder.currentLocalState();

        // Only "A" was modified according to the file system tracker
        fakeFolder.syncEngine().setLocalDiscoveryOptions(
            LocalDiscoveryStyle::DatabaseAndFilesystem,
            { "A" });

        QVERIFY(fakeFolder.syncOnce());

        QCOMPARE(fakeFolder.currentLocalState(), expectedState);
        QCOMPARE(fakeFolder.currentRemoteState(), expectedState);
    }

    // Tests the behavior of invalid filename detection
    void testServerBlacklist()
    {
        FakeFolder fakeFolder { FileInfo::A12_B12_C12_S12() };
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        fakeFolder.syncEngine().account()->setCapabilities({ { "files",
            QVariantMap { { "blacklisted_files", QVariantList { ".foo", "bar" } } } } });
        fakeFolder.localModifier().insert("C/.foo");
        fakeFolder.localModifier().insert("C/bar");
        fakeFolder.localModifier().insert("C/moo");
        fakeFolder.localModifier().insert("C/.moo");

        QVERIFY(fakeFolder.syncOnce());
        QVERIFY(fakeFolder.currentRemoteState().find("C/moo"));
        QVERIFY(fakeFolder.currentRemoteState().find("C/.moo"));
        QVERIFY(!fakeFolder.currentRemoteState().find("C/.foo"));
        QVERIFY(!fakeFolder.currentRemoteState().find("C/bar"));
    }

    // Tests the behavior of forbidden filename detection
    void testServerForbiddenFilenames()
    {
        FakeFolder fakeFolder { FileInfo::A12_B12_C12_S12() };
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        fakeFolder.syncEngine().account()->setCapabilities({
            { "files", QVariantMap {
                { "forbidden_filenames", QVariantList { ".foo", "bar" } },
                { "forbidden_filename_characters", QVariantList { "_" } },
                { "forbidden_filename_basenames", QVariantList { "base" } },
                { "forbidden_filename_extensions", QVariantList { "ext" } }
            } }
        });

        fakeFolder.localModifier().insert("C/.foo");
        fakeFolder.localModifier().insert("C/bar");
        fakeFolder.localModifier().insert("C/moo");
        fakeFolder.localModifier().insert("C/.moo");
        fakeFolder.localModifier().insert("C/potatopotato.txt");
        fakeFolder.localModifier().insert("C/potato_potato.txt");
        fakeFolder.localModifier().insert("C/basefilename.txt");
        fakeFolder.localModifier().insert("C/base.txt");
        fakeFolder.localModifier().insert("C/filename.txt");
        fakeFolder.localModifier().insert("C/filename.ext");

        QVERIFY(fakeFolder.syncOnce());
        QVERIFY(fakeFolder.currentRemoteState().find("C/moo"));
        QVERIFY(fakeFolder.currentRemoteState().find("C/.moo"));
        QVERIFY(!fakeFolder.currentRemoteState().find("C/.foo"));
        QVERIFY(!fakeFolder.currentRemoteState().find("C/bar"));
        QVERIFY(fakeFolder.currentRemoteState().find("C/potatopotato.txt"));
        QVERIFY(!fakeFolder.currentRemoteState().find("C/potato_potato.txt"));
        QVERIFY(fakeFolder.currentRemoteState().find("C/basefilename.txt"));
        QVERIFY(!fakeFolder.currentRemoteState().find("C/base.txt"));
        QVERIFY(fakeFolder.currentRemoteState().find("C/filename.txt"));
        QVERIFY(!fakeFolder.currentRemoteState().find("C/filename.ext"));
    }

    void testRedownloadDeletedLivePhotoMov()
    {
        FakeFolder fakeFolder{FileInfo{}};
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
        const auto livePhotoImg = QStringLiteral("IMG_0001.heic");
        const auto livePhotoMov = QStringLiteral("IMG_0001.mov");
        fakeFolder.localModifier().insert(livePhotoImg);
        fakeFolder.localModifier().insert(livePhotoMov);

        ItemCompletedSpy completeSpy(fakeFolder);
        QVERIFY(fakeFolder.syncOnce());

        QCOMPARE(completeSpy.findItem(livePhotoImg)->_status, SyncFileItem::Status::Success);
        QCOMPARE(completeSpy.findItem(livePhotoMov)->_status, SyncFileItem::Status::Success);

        fakeFolder.remoteModifier().setIsLivePhoto(livePhotoImg, true);
        fakeFolder.remoteModifier().setIsLivePhoto(livePhotoMov, true);
        QVERIFY(fakeFolder.syncOnce());

        SyncJournalFileRecord imgRecord;
        QVERIFY(fakeFolder.syncJournal().getFileRecord(livePhotoImg, &imgRecord));
        QVERIFY(imgRecord._isLivePhoto);

        SyncJournalFileRecord movRecord;
        QVERIFY(fakeFolder.syncJournal().getFileRecord(livePhotoMov, &movRecord));
        QVERIFY(movRecord._isLivePhoto);

        completeSpy.clear();
        fakeFolder.localModifier().remove(livePhotoMov);
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(completeSpy.findItem(livePhotoMov)->_status, SyncFileItem::Status::Success);
        QCOMPARE(completeSpy.findItem(livePhotoMov)->_instruction, CSYNC_INSTRUCTION_SYNC);
        QCOMPARE(completeSpy.findItem(livePhotoMov)->_direction, SyncFileItem::Direction::Down);
    }

    void testFileEmptiedWithUnchangedMtime_data()
    {
        QTest::addColumn<bool>("keepModTime");
        QTest::addColumn<bool>("remoteChanged");
        QTest::addColumn<bool>("expectUpload");

        QTest::newRow("emptied by a crash") << true << false << false;
        QTest::newRow("emptied by a crash, changed on the server") << true << true << false;
        QTest::newRow("emptied by an edit") << false << false << true;
    }

    void testFileEmptiedWithUnchangedMtime()
    {
        QFETCH(bool, keepModTime);
        QFETCH(bool, remoteChanged);
        QFETCH(bool, expectUpload);

        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        const auto fileName = u"A/a1"_s;
        const auto localFilePath = fakeFolder.localPath() + fileName;
        QCOMPARE_GT(fakeFolder.currentLocalState().find(fileName)->size, 0);

        SyncJournalFileRecord syncedRecord;
        QVERIFY(fakeFolder.syncJournal().getFileRecord(fileName, &syncedRecord));
        quint64 syncedInode = 0;
        QVERIFY(FileSystem::getInode(localFilePath, &syncedInode));
        QCOMPARE(syncedRecord._inode, syncedInode);

        const auto syncedModTime = FileSystem::getModTime(localFilePath);
        QVERIFY(QFile::resize(localFilePath, 0));
        QVERIFY(FileSystem::setModTime(localFilePath, keepModTime ? syncedModTime : syncedModTime + 1));
        quint64 emptiedInode = 0;
        QVERIFY(FileSystem::getInode(localFilePath, &emptiedInode));
        QCOMPARE(emptiedInode, syncedInode);

        if (remoteChanged) {
            fakeFolder.remoteModifier().appendByte(fileName);
        }
        const auto remoteSize = fakeFolder.currentRemoteState().find(fileName)->size;

        ItemCompletedSpy completeSpy(fakeFolder);
        QVERIFY(fakeFolder.syncOnce());

        if (expectUpload) {
            QCOMPARE(completeSpy.findItem(fileName)->_direction, SyncFileItem::Up);
            QCOMPARE(fakeFolder.currentRemoteState().find(fileName)->size, 0);
            return;
        }

        QCOMPARE(completeSpy.findItem(fileName)->_instruction, remoteChanged ? CSYNC_INSTRUCTION_CONFLICT : CSYNC_INSTRUCTION_SYNC);
        QCOMPARE(fakeFolder.currentRemoteState().find(fileName)->size, remoteSize);
        QCOMPARE(fakeFolder.currentLocalState().find(fileName)->size, remoteSize);
    }

    void testCreateFileWithTrailingSpaces_localAndRemoteTrimmedDoNotExist_renameAndUploadFile()
    {
        FakeFolder fakeFolder{FileInfo{}};
        fakeFolder.enableEnforceWindowsFileNameCompatibility();

        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        const QString fileWithSpaces1(" foo");
        const QString fileWithSpaces2(" bar ");
        const QString fileWithSpaces3("bla ");
        const QString fileWithSpaces4("A/ foo");
        const QString fileWithSpaces5("A/ bar ");
        const QString fileWithSpaces6("A/bla ");
        const auto extraFileNameWithSpaces = QStringLiteral(" with spaces ");

        fakeFolder.localModifier().insert(fileWithSpaces1);
        fakeFolder.localModifier().insert(fileWithSpaces2);
        fakeFolder.localModifier().insert(fileWithSpaces3);
        fakeFolder.localModifier().mkdir("A");
        fakeFolder.localModifier().insert(fileWithSpaces4);
        fakeFolder.localModifier().insert(fileWithSpaces5);
        fakeFolder.localModifier().insert(fileWithSpaces6);
        fakeFolder.localModifier().mkdir(extraFileNameWithSpaces);

        ItemCompletedSpy completeSpy(fakeFolder);
        completeSpy.clear();

        QVERIFY(fakeFolder.syncOnce());

        QCOMPARE(completeSpy.findItem(fileWithSpaces1)->_status, SyncFileItem::Status::Success);
        QCOMPARE(completeSpy.findItem(fileWithSpaces2)->_status, SyncFileItem::Status::FileNameInvalid);
        QCOMPARE(completeSpy.findItem(fileWithSpaces3)->_status, SyncFileItem::Status::FileNameInvalid);
        QCOMPARE(completeSpy.findItem(fileWithSpaces4)->_status, SyncFileItem::Status::Success);
        QCOMPARE(completeSpy.findItem(fileWithSpaces5)->_status, SyncFileItem::Status::FileNameInvalid);
        QCOMPARE(completeSpy.findItem(fileWithSpaces6)->_status, SyncFileItem::Status::FileNameInvalid);
        QCOMPARE(completeSpy.findItem(extraFileNameWithSpaces)->_status, SyncFileItem::Status::FileNameInvalid);

        fakeFolder.syncEngine().addAcceptedInvalidFileName(fakeFolder.localPath() + fileWithSpaces1);
        fakeFolder.syncEngine().addAcceptedInvalidFileName(fakeFolder.localPath() + fileWithSpaces2);
        fakeFolder.syncEngine().addAcceptedInvalidFileName(fakeFolder.localPath() + fileWithSpaces3);
        fakeFolder.syncEngine().addAcceptedInvalidFileName(fakeFolder.localPath() + fileWithSpaces4);
        fakeFolder.syncEngine().addAcceptedInvalidFileName(fakeFolder.localPath() + fileWithSpaces5);
        fakeFolder.syncEngine().addAcceptedInvalidFileName(fakeFolder.localPath() + fileWithSpaces6);
        fakeFolder.syncEngine().addAcceptedInvalidFileName(fakeFolder.localPath() + extraFileNameWithSpaces);

        completeSpy.clear();

        fakeFolder.syncEngine().setLocalDiscoveryOptions(LocalDiscoveryStyle::DatabaseAndFilesystem, {QStringLiteral("foo"), QStringLiteral("bar"), QStringLiteral("bla"), QStringLiteral("A/foo"), QStringLiteral("A/bar"), QStringLiteral("A/bla")});
        QVERIFY(fakeFolder.syncOnce());

#if !defined Q_OS_WINDOWS
        QCOMPARE(completeSpy.findItem(fileWithSpaces1)->_status, SyncFileItem::Status::NoStatus);
        QCOMPARE(completeSpy.findItem(QStringLiteral(" bar"))->_status, SyncFileItem::Status::Success);
        QCOMPARE(completeSpy.findItem(QStringLiteral("bla"))->_status, SyncFileItem::Status::Success);
        QCOMPARE(completeSpy.findItem(fileWithSpaces4)->_status, SyncFileItem::Status::NoStatus);
        QCOMPARE(completeSpy.findItem(QStringLiteral("A/ bar"))->_status, SyncFileItem::Status::Success);
        QCOMPARE(completeSpy.findItem(QStringLiteral("A/bla"))->_status, SyncFileItem::Status::Success);
        QCOMPARE(completeSpy.findItem(QStringLiteral(" with spaces"))->_status, SyncFileItem::Status::Success);
#endif
    }

    void testCreateFileWithTrailingSpaces_remoteDontGetRenamedAutomatically()
    {
        // On Windows we can't create files/folders with leading/trailing spaces locally. So, we have to fail those items. On other OSs - we just sync them down normally.
        FakeFolder fakeFolder{FileInfo()};
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
        const QString fileWithSpaces4("A/ foo");
        const QString fileWithSpaces5("A/ bar ");
        const QString fileWithSpaces6("A/bla ");

        fakeFolder.remoteModifier().mkdir("A");
        fakeFolder.remoteModifier().insert(fileWithSpaces4);
        fakeFolder.remoteModifier().insert(fileWithSpaces5);
        fakeFolder.remoteModifier().insert(fileWithSpaces6);

        ItemCompletedSpy completeSpy(fakeFolder);
        completeSpy.clear();

        QVERIFY(fakeFolder.syncOnce());

#if defined Q_OS_WINDOWS
            QCOMPARE(completeSpy.findItem(fileWithSpaces4)->_status, SyncFileItem::Status::Success);
            QCOMPARE(completeSpy.findItem(fileWithSpaces5)->_status, SyncFileItem::Status::FileNameInvalid);
            QCOMPARE(completeSpy.findItem(fileWithSpaces6)->_status, SyncFileItem::Status::FileNameInvalid);
#else
            QCOMPARE(completeSpy.findItem(fileWithSpaces4)->_status, SyncFileItem::Status::Success);
            QCOMPARE(completeSpy.findItem(fileWithSpaces5)->_status, SyncFileItem::Status::Success);
            QCOMPARE(completeSpy.findItem(fileWithSpaces6)->_status, SyncFileItem::Status::Success);
#endif
    }

    void testCreateLocalPathsWithLeadingAndTrailingSpaces_syncOnSupportingOs()
    {
        FakeFolder fakeFolder{FileInfo()};
        fakeFolder.enableEnforceWindowsFileNameCompatibility();
        fakeFolder.localModifier().mkdir("A");
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        const QString fileWithSpaces1("A/ space");
        const QString fileWithSpaces2("A/ space ");
        const QString fileWithSpaces3("A/space ");
        const QString folderWithSpaces1("A ");
        const QString folderWithSpaces2(" B ");

        fakeFolder.localModifier().insert(fileWithSpaces1);
        fakeFolder.localModifier().insert(fileWithSpaces2);
        fakeFolder.localModifier().insert(fileWithSpaces3);
        fakeFolder.localModifier().mkdir(folderWithSpaces1);
        fakeFolder.localModifier().mkdir(folderWithSpaces2);

        ItemCompletedSpy completeSpy(fakeFolder);
        completeSpy.clear();

        QVERIFY(fakeFolder.syncOnce());

        QCOMPARE(completeSpy.findItem(fileWithSpaces1)->_status, SyncFileItem::Status::Success);
        QCOMPARE(completeSpy.findItem(fileWithSpaces2)->_status, SyncFileItem::Status::FileNameInvalid);
        QCOMPARE(completeSpy.findItem(fileWithSpaces3)->_status, SyncFileItem::Status::FileNameInvalid);
        QCOMPARE(completeSpy.findItem(folderWithSpaces1)->_status, SyncFileItem::Status::FileNameInvalid);
        QCOMPARE(completeSpy.findItem(folderWithSpaces2)->_status, SyncFileItem::Status::FileNameInvalid);
        QVERIFY(fakeFolder.remoteModifier().find(fileWithSpaces1));
        QVERIFY(!fakeFolder.remoteModifier().find(fileWithSpaces2));
        QVERIFY(!fakeFolder.remoteModifier().find(fileWithSpaces3));
        QVERIFY(!fakeFolder.remoteModifier().find(folderWithSpaces1));
        QVERIFY(!fakeFolder.remoteModifier().find(folderWithSpaces2));
    }

    void testCreateFileWithTrailingSpaces_remoteGetRenamedManually()
    {
        // On Windows we can't create files/folders with leading/trailing spaces locally. So, we have to fail those items. On other OSs - we just sync them down normally.
        FakeFolder fakeFolder{FileInfo()};
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
        const QString fileWithSpaces4("A/ foo");
        const QString fileWithSpaces5("A/ bar ");
        const QString fileWithSpaces6("A/bla ");

        const QString fileWithoutSpaces4("A/foo");
        const QString fileWithoutSpaces5("A/bar");
        const QString fileWithoutSpaces6("A/bla");

        fakeFolder.remoteModifier().mkdir("A");
        fakeFolder.remoteModifier().insert(fileWithSpaces4);
        fakeFolder.remoteModifier().insert(fileWithSpaces5);
        fakeFolder.remoteModifier().insert(fileWithSpaces6);

        ItemCompletedSpy completeSpy(fakeFolder);
        completeSpy.clear();

        QVERIFY(fakeFolder.syncOnce());

#if defined Q_OS_WINDOWS
            QCOMPARE(completeSpy.findItem(fileWithSpaces4)->_status, SyncFileItem::Status::Success);
            QCOMPARE(completeSpy.findItem(fileWithSpaces5)->_status, SyncFileItem::Status::FileNameInvalid);
            QCOMPARE(completeSpy.findItem(fileWithSpaces6)->_status, SyncFileItem::Status::FileNameInvalid);
#else
            QCOMPARE(completeSpy.findItem(fileWithSpaces4)->_status, SyncFileItem::Status::Success);
            QCOMPARE(completeSpy.findItem(fileWithSpaces5)->_status, SyncFileItem::Status::Success);
            QCOMPARE(completeSpy.findItem(fileWithSpaces6)->_status, SyncFileItem::Status::Success);
#endif

        fakeFolder.remoteModifier().rename(fileWithSpaces4, fileWithoutSpaces4);
        fakeFolder.remoteModifier().rename(fileWithSpaces5, fileWithoutSpaces5);
        fakeFolder.remoteModifier().rename(fileWithSpaces6, fileWithoutSpaces6);

        completeSpy.clear();

        QVERIFY(fakeFolder.syncOnce());

        QCOMPARE(completeSpy.findItem(fileWithoutSpaces4)->_status, SyncFileItem::Status::Success);
        QCOMPARE(completeSpy.findItem(fileWithoutSpaces5)->_status, SyncFileItem::Status::Success);
        QCOMPARE(completeSpy.findItem(fileWithoutSpaces6)->_status, SyncFileItem::Status::Success);
    }

    void testCreateFileWithTrailingSpaces_localTrimmedAlsoCreated_dontRenameAutomaticallyAndDontUploadFile()
    {
        FakeFolder fakeFolder{FileInfo{}};
        fakeFolder.enableEnforceWindowsFileNameCompatibility();
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
        const QString fileWithSpaces("foo ");
        const QString fileTrimmed("foo");

        fakeFolder.localModifier().insert(fileTrimmed);
        fakeFolder.localModifier().insert(fileWithSpaces);

        QVERIFY(fakeFolder.syncOnce());

        QVERIFY(fakeFolder.currentRemoteState().find(fileTrimmed));

        // no file with spaces on Windows
        QVERIFY(!fakeFolder.currentRemoteState().find(fileWithSpaces));

        QVERIFY(fakeFolder.currentLocalState().find(fileWithSpaces));
        QVERIFY(fakeFolder.currentLocalState().find(fileTrimmed));
    }

    void testCreateFileWithTrailingSpaces_localTrimmedAlsoCreated_dontRenameAutomaticallyAndUploadBothFiles()
    {
        FakeFolder fakeFolder{FileInfo{}};
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
        const QString fileWithSpaces(" foo");
        const QString fileTrimmed("foo");

        fakeFolder.localModifier().insert(fileTrimmed);
        fakeFolder.localModifier().insert(fileWithSpaces);

        fakeFolder.syncEngine().addAcceptedInvalidFileName(fakeFolder.localPath() + fileWithSpaces);

        QVERIFY(fakeFolder.syncOnce());

        QVERIFY(fakeFolder.currentRemoteState().find(fileTrimmed));
        QVERIFY(fakeFolder.currentRemoteState().find(fileWithSpaces));
        QVERIFY(fakeFolder.currentLocalState().find(fileWithSpaces));
        QVERIFY(fakeFolder.currentLocalState().find(fileTrimmed));
    }

    void testCreateFileWithTrailingSpaces_localAndRemoteTrimmedExists_renameFile()
    {
        FakeFolder fakeFolder{FileInfo{}};
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
        const QString fileWithSpaces1(" foo");
        const QString fileWithSpaces2(" bar ");
        const QString fileWithSpaces3("bla ");

        fakeFolder.localModifier().insert(fileWithSpaces1);
        fakeFolder.localModifier().insert(fileWithSpaces2);
        fakeFolder.localModifier().insert(fileWithSpaces3);
        fakeFolder.remoteModifier().insert(fileWithSpaces1);
        fakeFolder.remoteModifier().insert(fileWithSpaces2);
        fakeFolder.remoteModifier().insert(fileWithSpaces3);

        QVERIFY(fakeFolder.syncOnce());

        QVERIFY(fakeFolder.syncOnce());

        QVERIFY(fakeFolder.syncOnce());

#if !defined Q_OS_WINDOWS
        auto expectedState = fakeFolder.currentLocalState();
        qDebug() << expectedState;
        QCOMPARE(fakeFolder.currentRemoteState(), expectedState);
#endif
    }

    void testBlockInvalidMtimeSyncRemote()
    {
        constexpr auto INVALID_MODTIME1 = 0;
        constexpr auto INVALID_MODTIME2 = -3600;

        FakeFolder fakeFolder{FileInfo{}};
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
        const QString fooFileRootFolder("foo");
        const QString barFileRootFolder("bar");
        const QString blaFileRootFolder("bla");
        const QString fooFileSubFolder("subfolder/foo");
        const QString barFileSubFolder("subfolder/bar");
        const QString blaFileSubFolder("subfolder/bla");

        fakeFolder.remoteModifier().insert(fooFileRootFolder);
        fakeFolder.remoteModifier().insert(barFileRootFolder);
        fakeFolder.remoteModifier().insert(blaFileRootFolder);
        fakeFolder.remoteModifier().mkdir(QStringLiteral("subfolder"));
        fakeFolder.remoteModifier().insert(fooFileSubFolder);
        fakeFolder.remoteModifier().insert(barFileSubFolder);
        fakeFolder.remoteModifier().insert(blaFileSubFolder);

        QVERIFY(fakeFolder.syncOnce());

        fakeFolder.remoteModifier().setModTime(fooFileRootFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME1));
        fakeFolder.remoteModifier().setModTime(barFileRootFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME1));
        fakeFolder.remoteModifier().setModTime(blaFileRootFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME1));
        fakeFolder.remoteModifier().setModTime(fooFileSubFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME1));
        fakeFolder.remoteModifier().setModTime(barFileSubFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME1));
        fakeFolder.remoteModifier().setModTime(blaFileSubFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME1));

        QVERIFY(!fakeFolder.syncOnce());

        QVERIFY(!fakeFolder.syncOnce());

        fakeFolder.remoteModifier().setModTime(fooFileRootFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME2));
        fakeFolder.remoteModifier().setModTime(barFileRootFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME2));
        fakeFolder.remoteModifier().setModTime(blaFileRootFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME2));
        fakeFolder.remoteModifier().setModTime(fooFileSubFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME2));
        fakeFolder.remoteModifier().setModTime(barFileSubFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME2));
        fakeFolder.remoteModifier().setModTime(blaFileSubFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME2));

        QVERIFY(!fakeFolder.syncOnce());

        QVERIFY(!fakeFolder.syncOnce());
    }

    void testBlockInvalidMtimeSyncLocal()
    {
        constexpr auto INVALID_MODTIME1 = 0;
        constexpr auto INVALID_MODTIME2 = -3600;

        FakeFolder fakeFolder{FileInfo{}};

        int nGET = 0;
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &, QIODevice *) {
            if (op == QNetworkAccessManager::GetOperation) {
                ++nGET;
            }
            return nullptr;
        });

        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
        const QString fooFileRootFolder("foo");
        const QString barFileRootFolder("bar");
        const QString blaFileRootFolder("bla");
        const QString fooFileSubFolder("subfolder/foo");
        const QString barFileSubFolder("subfolder/bar");
        const QString blaFileSubFolder("subfolder/bla");

        fakeFolder.remoteModifier().insert(fooFileRootFolder);
        fakeFolder.remoteModifier().insert(barFileRootFolder);
        fakeFolder.remoteModifier().insert(blaFileRootFolder);
        fakeFolder.remoteModifier().mkdir(QStringLiteral("subfolder"));
        fakeFolder.remoteModifier().insert(fooFileSubFolder);
        fakeFolder.remoteModifier().insert(barFileSubFolder);
        fakeFolder.remoteModifier().insert(blaFileSubFolder);

        QVERIFY(fakeFolder.syncOnce());
        nGET = 0;

        fakeFolder.localModifier().setModTime(fooFileRootFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME1));
        fakeFolder.localModifier().setModTime(barFileRootFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME1));
        fakeFolder.localModifier().setModTime(blaFileRootFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME1));
        fakeFolder.localModifier().setModTime(fooFileSubFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME1));
        fakeFolder.localModifier().setModTime(barFileSubFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME1));
        fakeFolder.localModifier().setModTime(blaFileSubFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME1));

        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(nGET, 0);

        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(nGET, 0);

        fakeFolder.localModifier().setModTime(fooFileRootFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME2));
        fakeFolder.localModifier().setModTime(barFileRootFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME2));
        fakeFolder.localModifier().setModTime(blaFileRootFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME2));
        fakeFolder.localModifier().setModTime(fooFileSubFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME2));
        fakeFolder.localModifier().setModTime(barFileSubFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME2));
        fakeFolder.localModifier().setModTime(blaFileSubFolder, QDateTime::fromSecsSinceEpoch(INVALID_MODTIME2));

        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(nGET, 0);

        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(nGET, 0);
    }

    void testDoNotSyncInvalidFutureMtime()
    {
        constexpr auto FUTURE_MTIME = 0xFFFFFFFF;
        constexpr auto CURRENT_MTIME = 1646057277;

        FakeFolder fakeFolder{FileInfo{}};
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        const QString fooFileRootFolder("foo");
        const QString barFileRootFolder("bar");
        const QString fooFileSubFolder("subfolder/foo");
        const QString barFileSubFolder("subfolder/bar");
        const QString fooFileAaaSubFolder("aaa/subfolder/foo");
        const QString barFileAaaSubFolder("aaa/subfolder/bar");

        fakeFolder.remoteModifier().insert(fooFileRootFolder);
        fakeFolder.remoteModifier().insert(barFileRootFolder);
        fakeFolder.remoteModifier().mkdir(QStringLiteral("subfolder"));
        fakeFolder.remoteModifier().insert(fooFileSubFolder);
        fakeFolder.remoteModifier().insert(barFileSubFolder);
        fakeFolder.remoteModifier().mkdir(QStringLiteral("aaa"));
        fakeFolder.remoteModifier().mkdir(QStringLiteral("aaa/subfolder"));
        fakeFolder.remoteModifier().insert(fooFileAaaSubFolder);
        fakeFolder.remoteModifier().insert(barFileAaaSubFolder);

        QVERIFY(fakeFolder.syncOnce());

        fakeFolder.remoteModifier().setModTime(fooFileRootFolder, QDateTime::fromSecsSinceEpoch(FUTURE_MTIME));
        fakeFolder.remoteModifier().setModTime(barFileRootFolder, QDateTime::fromSecsSinceEpoch(FUTURE_MTIME));
        fakeFolder.remoteModifier().setModTime(fooFileSubFolder, QDateTime::fromSecsSinceEpoch(FUTURE_MTIME));
        fakeFolder.remoteModifier().setModTime(barFileSubFolder, QDateTime::fromSecsSinceEpoch(FUTURE_MTIME));
        fakeFolder.remoteModifier().setModTime(fooFileAaaSubFolder, QDateTime::fromSecsSinceEpoch(FUTURE_MTIME));
        fakeFolder.remoteModifier().setModTime(barFileAaaSubFolder, QDateTime::fromSecsSinceEpoch(FUTURE_MTIME));
        fakeFolder.localModifier().setModTime(fooFileRootFolder, QDateTime::fromSecsSinceEpoch(CURRENT_MTIME));
        fakeFolder.localModifier().setModTime(barFileRootFolder, QDateTime::fromSecsSinceEpoch(CURRENT_MTIME));
        fakeFolder.localModifier().setModTime(fooFileSubFolder, QDateTime::fromSecsSinceEpoch(CURRENT_MTIME));
        fakeFolder.localModifier().setModTime(barFileSubFolder, QDateTime::fromSecsSinceEpoch(CURRENT_MTIME));
        fakeFolder.localModifier().setModTime(fooFileAaaSubFolder, QDateTime::fromSecsSinceEpoch(CURRENT_MTIME));
        fakeFolder.localModifier().setModTime(barFileAaaSubFolder, QDateTime::fromSecsSinceEpoch(CURRENT_MTIME));

        QVERIFY(!fakeFolder.syncOnce());
    }

    void testInvalidFutureMtimeRecovery()
    {
        constexpr auto FUTURE_MTIME = 0xFFFFFFFF;
        constexpr auto CURRENT_MTIME = 1646057277;

        FakeFolder fakeFolder{FileInfo{}};
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        const QString fooFileRootFolder("foo");
        const QString barFileRootFolder("bar");
        const QString fooFileSubFolder("subfolder/foo");
        const QString barFileSubFolder("subfolder/bar");
        const QString fooFileAaaSubFolder("aaa/subfolder/foo");
        const QString barFileAaaSubFolder("aaa/subfolder/bar");

        fakeFolder.remoteModifier().insert(fooFileRootFolder);
        fakeFolder.remoteModifier().insert(barFileRootFolder);
        fakeFolder.remoteModifier().mkdir(QStringLiteral("subfolder"));
        fakeFolder.remoteModifier().insert(fooFileSubFolder);
        fakeFolder.remoteModifier().insert(barFileSubFolder);
        fakeFolder.remoteModifier().mkdir(QStringLiteral("aaa"));
        fakeFolder.remoteModifier().mkdir(QStringLiteral("aaa/subfolder"));
        fakeFolder.remoteModifier().insert(fooFileAaaSubFolder);
        fakeFolder.remoteModifier().insert(barFileAaaSubFolder);

        QVERIFY(fakeFolder.syncOnce());

        fakeFolder.remoteModifier().setModTimeKeepEtag(fooFileRootFolder, QDateTime::fromSecsSinceEpoch(CURRENT_MTIME));
        fakeFolder.remoteModifier().setModTimeKeepEtag(barFileRootFolder, QDateTime::fromSecsSinceEpoch(CURRENT_MTIME));
        fakeFolder.remoteModifier().setModTimeKeepEtag(fooFileSubFolder, QDateTime::fromSecsSinceEpoch(CURRENT_MTIME));
        fakeFolder.remoteModifier().setModTimeKeepEtag(barFileSubFolder, QDateTime::fromSecsSinceEpoch(CURRENT_MTIME));
        fakeFolder.remoteModifier().setModTimeKeepEtag(fooFileAaaSubFolder, QDateTime::fromSecsSinceEpoch(CURRENT_MTIME));
        fakeFolder.remoteModifier().setModTimeKeepEtag(barFileAaaSubFolder, QDateTime::fromSecsSinceEpoch(CURRENT_MTIME));
        fakeFolder.localModifier().setModTime(fooFileRootFolder, QDateTime::fromSecsSinceEpoch(FUTURE_MTIME));
        fakeFolder.localModifier().setModTime(barFileRootFolder, QDateTime::fromSecsSinceEpoch(FUTURE_MTIME));
        fakeFolder.localModifier().setModTime(fooFileSubFolder, QDateTime::fromSecsSinceEpoch(FUTURE_MTIME));
        fakeFolder.localModifier().setModTime(barFileSubFolder, QDateTime::fromSecsSinceEpoch(FUTURE_MTIME));
        fakeFolder.localModifier().setModTime(fooFileAaaSubFolder, QDateTime::fromSecsSinceEpoch(FUTURE_MTIME));
        fakeFolder.localModifier().setModTime(barFileAaaSubFolder, QDateTime::fromSecsSinceEpoch(FUTURE_MTIME));

        QVERIFY(fakeFolder.syncOnce());

        QVERIFY(fakeFolder.syncOnce());

        auto expectedState = fakeFolder.currentLocalState();
        QCOMPARE(fakeFolder.currentRemoteState(), expectedState);
    }

    void testDiscoverLockChanges()
    {
        FakeFolder fakeFolder{FileInfo{}};
        fakeFolder.syncEngine().account()->setCapabilities({{"activity", QVariantMap{{"apiv2", QVariantList{"filters", "filters-api", "previews", "rich-strings"}}}},
                                                            {"bruteforce", QVariantMap{{"delay", 0}}},
                                                            {"core", QVariantMap{{"pollinterval", 60}, {"webdav-root", "remote.php/webdav"}}},
                                                            {"dav", QVariantMap{{"chunking", "1.0"}}},
                                                            {"files", QVariantMap{{"bigfilechunking", true}, {"blacklisted_files", QVariantList{".htaccess"}},
                                                                                  {"comments", true},
                                                                                  {"directEditing", QVariantMap{{"etag", "c748e8fc588b54fc5af38c4481a19d20"}, {"url", "https://nextcloud.local/ocs/v2.php/apps/files/api/v1/directEditing"}}},
                                                                                  {"locking", "1.0"}}}});

        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        const QString fooFileRootFolder("foo");
        const QString barFileRootFolder("bar");
        const QString fooFileSubFolder("subfolder/foo");
        const QString barFileSubFolder("subfolder/bar");
        const QString fooFileAaaSubFolder("aaa/subfolder/foo");
        const QString barFileAaaSubFolder("aaa/subfolder/bar");

        fakeFolder.remoteModifier().insert(fooFileRootFolder);
        fakeFolder.remoteModifier().insert(barFileRootFolder);
        fakeFolder.remoteModifier().modifyLockState(QStringLiteral("bar"), FileInfo::LockState::FileLocked, 0, QStringLiteral("user1"), {}, QStringLiteral("user1"), 1648046707, 0);

        fakeFolder.remoteModifier().mkdir(QStringLiteral("subfolder"));
        fakeFolder.remoteModifier().insert(fooFileSubFolder);
        fakeFolder.remoteModifier().insert(barFileSubFolder);
        fakeFolder.remoteModifier().mkdir(QStringLiteral("aaa"));
        fakeFolder.remoteModifier().mkdir(QStringLiteral("aaa/subfolder"));
        fakeFolder.remoteModifier().insert(fooFileAaaSubFolder);
        fakeFolder.remoteModifier().insert(barFileAaaSubFolder);

        ItemCompletedSpy completeSpy(fakeFolder);

        completeSpy.clear();
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(completeSpy.findItem("bar")->_locked, OCC::SyncFileItem::LockStatus::LockedItem);
        SyncJournalFileRecord fileRecordBefore;
        QVERIFY(fakeFolder.syncJournal().getFileRecord(QStringLiteral("bar"), &fileRecordBefore));
        QVERIFY(fileRecordBefore._lockstate._locked);

        fakeFolder.remoteModifier().modifyLockState(QStringLiteral("bar"), FileInfo::LockState::FileUnlocked, {}, {}, {}, {}, {}, {});

        fakeFolder.syncEngine().setLocalDiscoveryOptions(LocalDiscoveryStyle::DatabaseAndFilesystem);

        completeSpy.clear();
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(completeSpy.findItem("bar")->_locked, OCC::SyncFileItem::LockStatus::UnlockedItem);
        SyncJournalFileRecord fileRecordAfter;
        QVERIFY(fakeFolder.syncJournal().getFileRecord(QStringLiteral("bar"), &fileRecordAfter));
        QVERIFY(!fileRecordAfter._lockstate._locked);
    }

    void testDiscoveryUsesCorrectQuotaSource()
    {
        constexpr auto initialQuota = 500;
        constexpr auto increasedQuota = 600;
        auto remote = FileInfo::A12_B12_C12_S12();
        remote.setFolderQuota(u"A"_s, {0, initialQuota});
        auto folder = FakeFolder{remote};
        auto completed = ItemCompletedSpy{folder};
        auto record = SyncJournalFileRecord{};
        QVERIFY(folder.syncJournal().getFileRecord(u"A"_s, &record));
        QCOMPARE(record._folderQuota.bytesAvailable, initialQuota);

        // Case 1: The fresh PROPFIND quota overrides the cached value even when the child ETag is unchanged.
        const auto blocked = u"A/blocked"_s;
        folder.remoteModifier().setFolderQuota(u"A"_s, {0, 0});
        folder.localModifier().insert(blocked);
        QVERIFY(!folder.syncOnce());
        const auto item = completed.findItem(blocked);
        QVERIFY(item);
        QCOMPARE(item->_status, SyncFileItem::DetailError);

        // Case 2: Zero quota still allows downloads and empty uploads.
        const auto download = u"A/download"_s;
        const auto empty = u"A/empty"_s;
        folder.remoteModifier().insert(download);
        folder.localModifier().insert(empty, 0);
        QVERIFY(!folder.syncOnce());
        QVERIFY(folder.currentLocalState().find(download));
        QVERIFY(folder.currentRemoteState().find(empty));
        QVERIFY(!folder.currentRemoteState().find(blocked));

        // Case 3: Increasing the quota allows the blocked upload to finish.
        folder.remoteModifier().setFolderQuota(u"A"_s, {0, increasedQuota}, FileInfo::Invalidate);
        QVERIFY(folder.syncOnce());
        QVERIFY(folder.currentRemoteState().find(blocked));
        QVERIFY(QFileInfo::exists(folder.localPath() + empty));
        QVERIFY(folder.syncJournal().getFileRecord(u"A"_s, &record));
        QCOMPARE(record._folderQuota.bytesAvailable, increasedQuota);

        // Case 4: An oversized file does not block a smaller upload that fits.
        folder.localModifier().insert(u"A/large"_s, increasedQuota + 1);
        folder.localModifier().insert(u"A/small"_s);
        QVERIFY(!folder.syncOnce());
        QVERIFY(folder.currentRemoteState().find(u"A/small"_s));
        QVERIFY(!folder.currentRemoteState().find(u"A/large"_s));
    }

    void testMissingInodeAndFixThem()
    {
        FakeFolder fakeFolder{FileInfo{}};

        fakeFolder.remoteModifier().mkdir(u"A"_s);
        fakeFolder.remoteModifier().mkdir(u"A/B"_s);
        fakeFolder.remoteModifier().insert(u"textFile.txt"_s);
        fakeFolder.remoteModifier().insert(u"document.md"_s);
        fakeFolder.remoteModifier().insert(u"A/B/sub-folder.md"_s);

        QVERIFY(fakeFolder.syncOnce());

        auto documentFileRecord = SyncJournalFileRecord{};
        QVERIFY(fakeFolder.syncJournal().getFileRecord(u"document.md"_s, &documentFileRecord));
        QCOMPARE_GT(documentFileRecord._inode, 0);
        documentFileRecord._inode = 0;
        QVERIFY(fakeFolder.syncJournal().setFileRecord(documentFileRecord).isValid());

        auto textFileFileRecord = SyncJournalFileRecord{};
        QVERIFY(fakeFolder.syncJournal().getFileRecord(u"textFile.txt"_s, &textFileFileRecord));
        QCOMPARE_GT(textFileFileRecord._inode, 0);
        textFileFileRecord._inode = 0;
        QVERIFY(fakeFolder.syncJournal().setFileRecord(textFileFileRecord).isValid());

        auto aFolderFileRecord = SyncJournalFileRecord{};
        QVERIFY(fakeFolder.syncJournal().getFileRecord(u"A"_s, &aFolderFileRecord));
        QCOMPARE_GT(aFolderFileRecord._inode, 0);
        aFolderFileRecord._inode = 0;
        QVERIFY(fakeFolder.syncJournal().setFileRecord(aFolderFileRecord).isValid());

        auto bFolderFileRecord = SyncJournalFileRecord{};
        QVERIFY(fakeFolder.syncJournal().getFileRecord(u"A/B"_s, &bFolderFileRecord));
        QCOMPARE_GT(bFolderFileRecord._inode, 0);
        bFolderFileRecord._inode = 0;
        QVERIFY(fakeFolder.syncJournal().setFileRecord(bFolderFileRecord).isValid());

        auto subFolderFileRecord = SyncJournalFileRecord{};
        QVERIFY(fakeFolder.syncJournal().getFileRecord(u"A/B/sub-folder.md"_s, &subFolderFileRecord));
        QCOMPARE_GT(subFolderFileRecord._inode, 0);
        subFolderFileRecord._inode = 0;
        QVERIFY(fakeFolder.syncJournal().setFileRecord(subFolderFileRecord).isValid());

        fakeFolder.syncEngine().setLocalDiscoveryOptions(LocalDiscoveryStyle::FilesystemOnly);
        QVERIFY(fakeFolder.syncOnce());

        documentFileRecord = SyncJournalFileRecord{};
        QVERIFY(fakeFolder.syncJournal().getFileRecord(u"document.md"_s, &documentFileRecord));
        QCOMPARE_GT(documentFileRecord._inode, 0);

        textFileFileRecord = SyncJournalFileRecord{};
        QVERIFY(fakeFolder.syncJournal().getFileRecord(u"textFile.txt"_s, &textFileFileRecord));
        QCOMPARE_GT(textFileFileRecord._inode, 0);

        aFolderFileRecord = SyncJournalFileRecord{};
        QVERIFY(fakeFolder.syncJournal().getFileRecord(u"A"_s, &aFolderFileRecord));
        QCOMPARE_GT(aFolderFileRecord._inode, 0);

        bFolderFileRecord = SyncJournalFileRecord{};
        QVERIFY(fakeFolder.syncJournal().getFileRecord(u"A/B"_s, &bFolderFileRecord));
        QCOMPARE_GT(bFolderFileRecord._inode, 0);

        subFolderFileRecord = SyncJournalFileRecord{};
        QVERIFY(fakeFolder.syncJournal().getFileRecord(u"A/B/sub-folder.md"_s, &subFolderFileRecord));
        QCOMPARE_GT(subFolderFileRecord._inode, 0);
    }

    void testSymlinksDoNotSync_data()
    {
        QTest::addColumn<bool>("fullLocalDiscovery");

        QTest::newRow("partial local discovery") << false;
        QTest::newRow("full local discovery") << true;
    }

    void testSymlinksDoNotSync()
    {
        QFETCH(bool, fullLocalDiscovery);

        FakeFolder fakeFolder{FileInfo{}};
        QTemporaryDir outside;
        if (!createDirectorySymlink(outside.path(), fakeFolder.localPath() + u"target"_s)) {
            QSKIP("Cannot create symlinks on this system");
        }

        fakeFolder.remoteModifier().mkdir(u"target"_s);
        fakeFolder.remoteModifier().insert(u"target/file.txt"_s);
        fakeFolder.syncEngine().setLocalDiscoveryOptions(fullLocalDiscovery ? LocalDiscoveryStyle::FilesystemOnly : LocalDiscoveryStyle::DatabaseAndFilesystem);
        ItemCompletedSpy completeSpy(fakeFolder);
        QVERIFY(fakeFolder.syncOnce());

        QVERIFY(QDir(outside.path()).isEmpty(QDir::AllEntries | QDir::NoDotAndDotDot | QDir::Hidden | QDir::System));
        QVERIFY(!fakeFolder.dbState().find(u"target"_s));
        QCOMPARE(completeSpy.findItem(u"target"_s)->_errorString, OwncloudPropagator::symlinkNotSupportedMessage());
    }

    void testJunctionsDoNotSync()
    {
#ifndef Q_OS_WIN
        QSKIP("Junctions only exist on Windows");
#else
        FakeFolder fakeFolder{FileInfo{}};
        QTemporaryDir outside;
        QVERIFY(createDirectoryJunction(outside.path(), fakeFolder.localPath() + u"target"_s));

        fakeFolder.remoteModifier().mkdir(u"target"_s);
        fakeFolder.remoteModifier().insert(u"target/file.txt"_s);
        fakeFolder.syncEngine().setLocalDiscoveryOptions(LocalDiscoveryStyle::DatabaseAndFilesystem);
        ItemCompletedSpy completeSpy(fakeFolder);
        QVERIFY(fakeFolder.syncOnce());

        QVERIFY(QDir(outside.path()).isEmpty(QDir::AllEntries | QDir::NoDotAndDotDot | QDir::Hidden | QDir::System));
        QVERIFY(!fakeFolder.dbState().find(u"target"_s));
        QCOMPARE(completeSpy.findItem(u"target"_s)->_errorString, OwncloudPropagator::symlinkNotSupportedMessage());
#endif
    }

    void testRemoteMoveOfSymlinkedFolder_data()
    {
        testSymlinksDoNotSync_data();
    }

    void testRemoteMoveOfSymlinkedFolder()
    {
        QFETCH(bool, fullLocalDiscovery);

        FakeFolder fakeFolder{FileInfo{}};
        fakeFolder.remoteModifier().mkdir(u"old"_s);
        fakeFolder.remoteModifier().insert(u"old/file.txt"_s);
        QVERIFY(fakeFolder.syncOnce());

        QTemporaryDir outside;
        QVERIFY(QFile(outside.filePath(u"secret.txt"_s)).open(QIODevice::WriteOnly));
        QVERIFY(QDir(fakeFolder.localPath() + u"old"_s).removeRecursively());
        if (!createDirectorySymlink(outside.path(), fakeFolder.localPath() + u"old"_s)) {
            QSKIP("Cannot create symlinks on this system");
        }

        fakeFolder.remoteModifier().rename(u"old"_s, u"new"_s);
        const auto remoteBefore = fakeFolder.currentRemoteState();
        fakeFolder.syncEngine().setLocalDiscoveryOptions(fullLocalDiscovery ? LocalDiscoveryStyle::FilesystemOnly : LocalDiscoveryStyle::DatabaseAndFilesystem);
        QVERIFY(fakeFolder.syncOnce());

        QCOMPARE(fakeFolder.currentRemoteState(), remoteBefore);
        QCOMPARE(QDir(outside.path()).entryList(QDir::AllEntries | QDir::NoDotAndDotDot | QDir::Hidden | QDir::System), QStringList{u"secret.txt"_s});
        QVERIFY(fakeFolder.currentLocalState().find(u"new/file.txt"_s));
    }

    void testStaleRecordForSymlinkIsDropped_data()
    {
        testSymlinksDoNotSync_data();
    }

    void testStaleRecordForSymlinkIsDropped()
    {
        QFETCH(bool, fullLocalDiscovery);

        FakeFolder fakeFolder{FileInfo{}};
        QTemporaryDir outside;
        if (!createDirectorySymlink(outside.path(), fakeFolder.localPath() + u"target"_s)) {
            QSKIP("Cannot create symlinks on this system");
        }

        SyncJournalFileRecord staleRecord;
        staleRecord._path = "target"_ba;
        staleRecord._type = ItemTypeDirectory;
        staleRecord._etag = "stale"_ba;
        staleRecord._modtime = QDateTime::currentSecsSinceEpoch();
        QVERIFY(fakeFolder.syncJournal().setFileRecord(staleRecord).isValid());

        fakeFolder.remoteModifier().mkdir(u"target"_s);
        fakeFolder.remoteModifier().insert(u"target/file.txt"_s);
        fakeFolder.syncEngine().setLocalDiscoveryOptions(fullLocalDiscovery ? LocalDiscoveryStyle::FilesystemOnly : LocalDiscoveryStyle::DatabaseAndFilesystem);
        QVERIFY(fakeFolder.syncOnce());

        QVERIFY(QDir(outside.path()).isEmpty(QDir::AllEntries | QDir::NoDotAndDotDot | QDir::Hidden | QDir::System));
        QVERIFY(!fakeFolder.dbState().find(u"target"_s));
    }

    void testStaleFolderPutBackKeepsNewerServerFile_data()
    {
        testSymlinksDoNotSync_data();
    }

    void testStaleFolderPutBackKeepsNewerServerFile()
    {
        QFETCH(bool, fullLocalDiscovery);

        FakeFolder fakeFolder{FileInfo{}};
        fakeFolder.remoteModifier().mkdir(u"Docs"_s);
        fakeFolder.remoteModifier().mkdir(u"Docs/Photos"_s);
        fakeFolder.remoteModifier().insert(u"Docs/Photos/a.jpg"_s);
        QVERIFY(fakeFolder.syncOnce());

        QTemporaryDir outside;
        const auto localFolder = fakeFolder.localPath() + u"Docs/Photos"_s;
        const auto movedFolder = outside.filePath(u"Photos"_s);
        QVERIFY(QDir().rename(localFolder, movedFolder));
        if (!createDirectorySymlink(movedFolder, localFolder)) {
            QSKIP("Cannot create symlinks on this system");
        }
        const auto syncLocalChange = [&] {
            fakeFolder.syncEngine().setLocalDiscoveryOptions(fullLocalDiscovery ? LocalDiscoveryStyle::FilesystemOnly
                                                                                : LocalDiscoveryStyle::DatabaseAndFilesystem,
                                                             {u"Docs/Photos"_s});
            return fakeFolder.syncOnce();
        };

        fakeFolder.remoteModifier().appendByte(u"Docs/Photos/a.jpg"_s);
        const auto newerSize = fakeFolder.currentRemoteState().find(u"Docs/Photos/a.jpg"_s)->size;
        QVERIFY(syncLocalChange());

        QVERIFY(FileSystem::remove(localFolder));
        QVERIFY(QDir().rename(movedFolder, localFolder));
        QVERIFY(syncLocalChange());

        QCOMPARE(fakeFolder.currentRemoteState().find(u"Docs/Photos/a.jpg"_s)->size, newerSize);
    }

    void testRemovedSymlinkBringsBackServerFolder_data()
    {
        testSymlinksDoNotSync_data();
    }

    void testRemovedSymlinkBringsBackServerFolder()
    {
        QFETCH(bool, fullLocalDiscovery);

        FakeFolder fakeFolder{FileInfo{}};
        fakeFolder.remoteModifier().mkdir(u"Docs"_s);
        fakeFolder.remoteModifier().mkdir(u"Docs/Photos"_s);
        fakeFolder.remoteModifier().insert(u"Docs/Photos/a.jpg"_s);
        QVERIFY(fakeFolder.syncOnce());

        QTemporaryDir outside;
        const auto localFolder = fakeFolder.localPath() + u"Docs/Photos"_s;
        QVERIFY(QDir(localFolder).removeRecursively());
        if (!createDirectorySymlink(outside.path(), localFolder)) {
            QSKIP("Cannot create symlinks on this system");
        }
        const auto syncLocalChange = [&] {
            fakeFolder.syncEngine().setLocalDiscoveryOptions(fullLocalDiscovery ? LocalDiscoveryStyle::FilesystemOnly
                                                                                : LocalDiscoveryStyle::DatabaseAndFilesystem,
                                                             {u"Docs/Photos"_s});
            return fakeFolder.syncOnce();
        };
        QVERIFY(syncLocalChange());

        QVERIFY(FileSystem::remove(localFolder));
        QVERIFY(syncLocalChange());

        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
    }

    void testFolderReplacedBySymlinkBeforePropagation_data()
    {
        QTest::addColumn<FolderChange>("change");
        QTest::addColumn<QString>("changedPath");

        QTest::newRow("remote mkdir") << FolderChange{[](FakeFolder &folder) {
            folder.remoteModifier().mkdir(u"A/sub"_s);
        }} << u"A/sub"_s;
        QTest::newRow("download") << FolderChange{[](FakeFolder &folder) {
            folder.remoteModifier().insert(u"A/new"_s);
        }} << u"A/new"_s;
        QTest::newRow("remote delete") << FolderChange{[](FakeFolder &folder) {
            folder.remoteModifier().remove(u"A/a1"_s);
        }} << u"A/a1"_s;
        QTest::newRow("remote move into folder") << FolderChange{[](FakeFolder &folder) {
            folder.remoteModifier().rename(u"B/b1"_s, u"A/b1"_s);
        }} << u"A/b1"_s;
        QTest::newRow("upload") << FolderChange{[](FakeFolder &folder) {
            folder.localModifier().appendByte(u"A/a1"_s);
        }} << u"A/a1"_s;
    }

    void testFolderReplacedBySymlinkBeforePropagation()
    {
        QFETCH(FolderChange, change);
        QFETCH(QString, changedPath);

        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        QTemporaryDir outside;
        DiskFileModifier{outside.path()}.insert(u"a1"_s);
        QTemporaryDir probe;
        if (!createDirectorySymlink(outside.path(), probe.filePath(u"link"_s))) {
            QSKIP("Cannot create symlinks on this system");
        }

        const auto localFolder = fakeFolder.localPath() + u"A"_s;
        connect(&fakeFolder.syncEngine(), &SyncEngine::aboutToPropagate, this, [&] {
            QVERIFY(QDir(localFolder).removeRecursively());
            QVERIFY(createDirectorySymlink(outside.path(), localFolder));
        });

        change(fakeFolder);
        const auto remoteBefore = fakeFolder.currentRemoteState();
        ItemCompletedSpy completeSpy(fakeFolder);
        QVERIFY(fakeFolder.syncOnce());

        QCOMPARE(QDir(outside.path()).entryList(QDir::AllEntries | QDir::NoDotAndDotDot | QDir::Hidden | QDir::System), QStringList{u"a1"_s});
        QCOMPARE(fakeFolder.currentRemoteState(), remoteBefore);
        QCOMPARE(completeSpy.findItem(changedPath)->_status, SyncFileItem::FileIgnored);
    }

    void testFolderReplacedBySymlinkDuringDownload()
    {
#ifdef Q_OS_WIN
        QSKIP("Windows does not allow moving a folder while the download keeps a file in it open");
#else
        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        fakeFolder.remoteModifier().mkdir(u"A/sub"_s);
        QVERIFY(fakeFolder.syncOnce());

        QTemporaryDir outside;
        QTemporaryDir probe;
        if (!createDirectorySymlink(outside.path(), probe.filePath(u"link"_s))) {
            QSKIP("Cannot create symlinks on this system");
        }

        const auto localFolder = fakeFolder.localPath() + u"A"_s;
        const auto movedFolder = outside.filePath(u"A"_s);
        const auto movedSubFolder = FileSystem::toFilesystemPath(outside.filePath(u"A/sub"_s));
        constexpr auto readOnlyForOwner = std::filesystem::perms::owner_read | std::filesystem::perms::owner_exec | std::filesystem::perms::group_all
            | std::filesystem::perms::others_read | std::filesystem::perms::others_exec;
        auto folderReplaced = false;
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (operation == QNetworkAccessManager::GetOperation && request.url().path().endsWith(u"A/sub/new"_s)) {
                auto error = std::error_code{};
                std::filesystem::permissions(FileSystem::toFilesystemPath(localFolder + u"/sub"_s), readOnlyForOwner, error);
                folderReplaced = !error && QDir().rename(localFolder, movedFolder) && createDirectorySymlink(movedFolder, localFolder);
            }
            return nullptr;
        });

        fakeFolder.remoteModifier().insert(u"A/sub/new"_s);
        ItemCompletedSpy completeSpy(fakeFolder);
        QVERIFY(fakeFolder.syncOnce());

        auto error = std::error_code{};
        const auto movedSubFolderPermissions = std::filesystem::status(movedSubFolder, error).permissions();
        std::filesystem::permissions(movedSubFolder, std::filesystem::perms::owner_write, std::filesystem::perm_options::add, error);
        QVERIFY(folderReplaced);
        QCOMPARE(movedSubFolderPermissions, readOnlyForOwner);
        QCOMPARE(completeSpy.findItem(u"A/sub/new"_s)->_status, SyncFileItem::FileIgnored);
#endif
    }
};

QTEST_GUILESS_MAIN(TestLocalDiscovery)
#include "testlocaldiscovery.moc"
