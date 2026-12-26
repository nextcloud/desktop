/*
 * SPDX-FileCopyrightText: 2021 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2018 ownCloud GmbH
 * SPDX-License-Identifier: CC0-1.0
 *
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include <QtTest>
#include "syncenginetestutils.h"
#include <syncengine.h>
#include <discoveryphase.h>
#include <localdiscoverytracker.h>
#include <QFile>
#include <QSignalSpy>
#include <QThreadPool>
#include <QTemporaryDir>

#include <owncloudpropagator.h>
#include <transientfiletracker.h>

#include <filesystem>
#include <functional>
#include <system_error>

#ifndef Q_OS_WIN
#include <unistd.h>
#else
#include <QProcess>
#include <QScopeGuard>
#include <qt_windows.h>
#endif

using namespace OCC;
using namespace Qt::StringLiterals;
using namespace std::chrono_literals;

namespace
{
using FolderChange = std::function<void(FakeFolder &)>;
}

class TestLocalDiscovery : public QObject
{
    Q_OBJECT

    static QSharedPointer<TransientFileTracker>
    enableTracking(FakeFolder &folder, std::chrono::milliseconds quietPeriod, std::chrono::milliseconds editingPeriod)
    {
        auto &engine = folder.syncEngine();
        auto options = engine.syncOptions();
        options._transientFileTracker = QSharedPointer<TransientFileTracker>::create(quietPeriod, editingPeriod);
        engine.setSyncOptions(options);
        return options._transientFileTracker;
    }

private Q_SLOTS:
    void initTestCase()
    {
        OCC::Logger::instance()->setLogFlush(true);
        OCC::Logger::instance()->setLogDebug(true);

        QStandardPaths::setTestModeEnabled(true);
    }

    void testDocumentSave_data()
    {
        QTest::addColumn<QString>("document");
        QTest::addColumn<QString>("lock");
        QTest::addColumn<QString>("staging");
        QTest::newRow("Excel binary") << u"Report.xlsb"_s << u"~$Report.xlsb"_s << u"134BB500"_s;
        QTest::newRow("Excel standard") << u"Report.XLSX"_s << u"~$Report.XLSX"_s << u"134bb500"_s;
        QTest::newRow("Excel macros") << u"Report.xlsm"_s << u"~$Report.xlsm"_s << u"save-in-progress"_s;
        QTest::newRow("Excel legacy") << u"Report.xls"_s << u"~$Report.xls"_s << u"staging"_s;
        QTest::newRow("LibreOffice") << u"Report.odt"_s << u".~lock.Report.odt#"_s << u"replacement"_s;
    }

    void testDocumentSave()
    {
        QFETCH(QString, document);
        QFETCH(QString, lock);
        QFETCH(QString, staging);
        FakeFolder folder{FileInfo{}};
        enableTracking(folder, 0ms, 30s);
        folder.syncEngine().excludedFiles().addManualExclude(u"~$*"_s);
        auto &local = folder.localModifier();
        local.insert(document, 10);
        QVERIFY(folder.syncOnce());

        local.insert(lock);
        local.insert(staging, 100);
        QVERIFY(folder.syncOnce());
        QVERIFY(!folder.currentRemoteState().find(staging));

        local.remove(document);
        local.rename(staging, document);
        QVERIFY(folder.syncOnce());
        auto remote = folder.currentRemoteState();
        QVERIFY(!remote.find(staging));
        QVERIFY(remote.find(document));
        QCOMPARE(remote.find(document)->size, 100);
    }

    void testCommandLineSyncDoesNotDeferUploads()
    {
        FakeFolder folder{FileInfo{}};
        enableTracking(folder, 15s, 30s);
        auto &engine = folder.syncEngine();
        auto options = engine.syncOptions();
        options.setIsCmd(true);
        engine.setSyncOptions(options);
        engine.excludedFiles().addManualExclude(u"~$*"_s);
        folder.localModifier().insert(u"~$Report.xlsb"_s);
        folder.localModifier().insert(u"134BB500"_s);

        QVERIFY(folder.syncOnce());
        QVERIFY(folder.currentRemoteState().find(u"134BB500"_s));
    }

    void testTransientFileScope()
    {
        FakeFolder folder{FileInfo{}};
        enableTracking(folder, 0ms, 30s);
        folder.syncEngine().excludedFiles().addManualExclude(u"~$*"_s);
        auto &local = folder.localModifier();
        local.mkdir(u"sub"_s);
        local.insert(u"12345678"_s, 12);
        local.insert(u"original.txt"_s);
        QVERIFY(folder.syncOnce());

        folder.remoteModifier().insert(u"00000000"_s);
        local.insert(u"~$Report.xlsb"_s);
        local.insert(u"sub/134BB500"_s);
        local.insert(u"134bb500"_s);
        local.insert(u"134BB500.txt"_s);
        local.insert(u"134BB50G"_s);
        local.mkdir(u"ABCD1234"_s);
        local.appendByte(u"12345678"_s);
        local.rename(u"original.txt"_s, u"ABCDEF01"_s);
        QVERIFY(folder.syncOnce());
        auto remote = folder.currentRemoteState();
        QVERIFY(!remote.find(u"134bb500"_s));
        QVERIFY(!remote.find(u"134BB50G"_s));
        QVERIFY(folder.currentLocalState().find(u"00000000"_s));
        QVERIFY(remote.find(u"sub/134BB500"_s));
        QVERIFY(remote.find(u"134BB500.txt"_s));
        QVERIFY(remote.find(u"ABCD1234"_s));
        QVERIFY(remote.find(u"12345678"_s));
        QCOMPARE(remote.find(u"12345678"_s)->size, 13);
        QVERIFY(remote.find(u"ABCDEF01"_s));
        QVERIFY(!remote.find(u"original.txt"_s));
    }

    void testTransientFileRetry_data()
    {
        QTest::addColumn<bool>("changeSize");
        QTest::newRow("growth with preserved timestamp") << true;
        QTest::newRow("timestamp only") << false;
    }

    void testTransientFileRetry()
    {
        QFETCH(bool, changeSize);
        FakeFolder folder{FileInfo::A12_B12_C12_S12()};
        auto &engine = folder.syncEngine();
        const auto tracker = enableTracking(folder, 100ms, 30s);
        QSignalSpy retry(tracker.data(), &TransientFileTracker::retryRequested);
        auto &local = folder.localModifier();
        const auto file = u"A/staging"_s;
        local.insert(file, 1);
        const auto mtime = QFileInfo(local.find(file)).lastModified();
        QVERIFY(folder.syncOnce());
        QVERIFY(!folder.currentRemoteState().find(file));

        QTRY_COMPARE(retry.size(), 1);
        local.insert(file, changeSize ? 2 : 1);
        local.setModTime(file, changeSize ? mtime : mtime.addDays(-1));
        engine.setLocalDiscoveryOptions(LocalDiscoveryStyle::DatabaseAndFilesystem, {});
        QVERIFY(folder.syncOnce());
        QVERIFY(!folder.currentRemoteState().find(file));

        QTRY_COMPARE(retry.size(), 2);
        engine.setLocalDiscoveryOptions(LocalDiscoveryStyle::DatabaseAndFilesystem, {});
        QVERIFY(folder.syncOnce());
        QCOMPARE(folder.currentLocalState(), folder.currentRemoteState());
    }

    void testTransientFileMetadata()
    {
        TransientFileTracker tracker;
        LocalInfo file;
        file.name = u"README"_s;
        file.creationTime = QDateTime::currentDateTimeUtc().addDays(-1).toSecsSinceEpoch();
        QVERIFY(!tracker.shouldDefer(file.name, file, false));

        file.name = u"working.data"_s;
        file.isTemporary = true;
        QVERIFY(tracker.shouldDefer(file.name, file, false));
        file.isTemporary = false;
        QVERIFY(!tracker.shouldDefer(file.name, file, false));
    }

    void testDeferredFileSurvivesInterruptedSync()
    {
        constexpr auto quietPeriod = 50ms;
        TransientFileTracker tracker(quietPeriod, quietPeriod);
        QSignalSpy retry(&tracker, &TransientFileTracker::retryRequested);
        LocalInfo file;
        file.name = u"staging"_s;
        QVERIFY(tracker.shouldDefer(file.name, file, false));
        tracker.finishSync(true, false);

        QCOMPARE(tracker.beginSync(), QStringList{file.name});
        QVERIFY(!retry.wait(quietPeriod * 2));
        tracker.finishSync(false, false);
        QTRY_COMPARE(retry.size(), 1);
        QCOMPARE(tracker.beginSync(), QStringList{file.name});
        QVERIFY(!tracker.shouldDefer(file.name, file, false));
        tracker.finishSync(true, false);
        QVERIFY(tracker.beginSync().isEmpty());
    }

    void testStaleLockDoesNotPreventUpload()
    {
        FakeFolder folder{FileInfo{}};
        const auto tracker = enableTracking(folder, 0ms, 100ms);
        QSignalSpy retry(tracker.data(), &TransientFileTracker::retryRequested);
        folder.syncEngine().excludedFiles().addManualExclude(u"~$*"_s);
        const auto file = u"README"_s;
        folder.localModifier().insert(u"~$stale.docx"_s);
        folder.localModifier().insert(file);
        QVERIFY(folder.syncOnce());
        QVERIFY(!folder.currentRemoteState().find(file));
        QTRY_COMPARE(retry.size(), 1);
        QVERIFY(folder.syncOnce());
        QVERIFY(folder.currentRemoteState().find(file));
    }

#ifdef Q_OS_WIN
    void testTemporaryAttribute()
    {
        FakeFolder folder{FileInfo { }};
        enableTracking(folder, 0ms, 30s);
        const auto file = u"working.data"_s;
        folder.localModifier().insert(file);
        const auto path = QDir::toNativeSeparators(folder.localPath() + file).toStdWString();
        const auto attributes = GetFileAttributesW(path.c_str());
        QVERIFY(attributes != INVALID_FILE_ATTRIBUTES);
        QVERIFY(SetFileAttributesW(path.c_str(), attributes | FILE_ATTRIBUTE_TEMPORARY));
        QVERIFY(folder.syncOnce());
        QVERIFY(!folder.currentRemoteState().find(file));

        QVERIFY(SetFileAttributesW(path.c_str(), attributes));
        QVERIFY(folder.syncOnce());
        QVERIFY(folder.currentRemoteState().find(file));
    }
#endif

    void testFileOpenedAsDirectoryCompletesDiscoveryJob()
    {
        QTemporaryDir temporaryDirectory;
        QVERIFY(temporaryDirectory.isValid());

        QFile file(temporaryDirectory.filePath(QStringLiteral("file")));
        QVERIFY(file.open(QIODevice::WriteOnly));

        const auto job = new DiscoverySingleLocalDirectoryJob({}, file.fileName(), nullptr, false);
        QSignalSpy finishedSpy(job, &DiscoverySingleLocalDirectoryJob::finished);
        QThreadPool::globalInstance()->start(job);

        QTRY_COMPARE_WITH_TIMEOUT(finishedSpy.count(), 1, 5000);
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

        const auto subPath = fakeFolder.localPath() + QStringLiteral("sub");
        QVERIFY(QFile::setPermissions(subPath, QFileDevice::ReadOwner));

        fakeFolder.syncOnce();

        QFile::setPermissions(subPath, QFileDevice::ReadOwner | QFileDevice::WriteOwner | QFileDevice::ExeOwner);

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
        //setup sync folder
        FakeFolder fakeFolder{FileInfo{}};

        // create folder
        const QString folderA("A");
        fakeFolder.localModifier().mkdir(folderA);
        fakeFolder.remoteModifier().mkdir(folderA);
        fakeFolder.remoteModifier().setFolderQuota(folderA, {0, 500});

        // sync folderA
        ItemCompletedSpy syncSpy(fakeFolder);
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(syncSpy.findItem(folderA)->_status, SyncFileItem::Status::NoStatus);

        // check db quota for folderA - bytesAvailable is 500
        SyncJournalFileRecord recordFolderA;
        QVERIFY(fakeFolder.syncJournal().getFileRecord(folderA, &recordFolderA));
        QCOMPARE(recordFolderA._folderQuota.bytesAvailable, 500);

        // add fileNameA to folderA - size < quota in db
        const QString fileNameA("A/A.data");
        fakeFolder.localModifier().insert(fileNameA, 200);

        // set different quota for folderA - remote change does not change etag yet
        fakeFolder.remoteModifier().setFolderQuota(folderA, {0, 0});

        // sync filenameA - size == quota => success
        syncSpy.clear();
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(syncSpy.findItem(fileNameA)->_status, SyncFileItem::Status::Success);

        // add smallFile to folderA - size < quota in db
        const QString smallFile("A/smallFile.data");
        fakeFolder.localModifier().insert(smallFile, 100);

        // sync smallFile - size < quota in db => success => update quota in db
        syncSpy.clear();
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(syncSpy.findItem(smallFile)->_status, SyncFileItem::Status::Success);

        // create remoteFileA - size > bytes available
        const QString remoteFileA("A/remoteA.data");
        fakeFolder.remoteModifier().insert(remoteFileA, 200);

        // sync remoteFile - it is a download
        syncSpy.clear();
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(syncSpy.findItem(remoteFileA)->_status, SyncFileItem::Status::Success);

        // check db quota for folderA - bytesAvailable have changed to 0 due to new PROPFIND
        QVERIFY(fakeFolder.syncJournal().getFileRecord(folderA, &recordFolderA));
        QCOMPARE(recordFolderA._folderQuota.bytesAvailable, 0);

        // create local fileNameB - size < quota in db
        const QString fileNameB("A/B.data");
        fakeFolder.localModifier().insert(fileNameB, 0);

        // set different quota for folderA - remote change does not change etag yet
        fakeFolder.remoteModifier().setFolderQuota(folderA, {500, 600});

        // sync fileNameB - size < quota in db => success
        syncSpy.clear();
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(syncSpy.findItem(fileNameB)->_status, SyncFileItem::Status::Success);

        // create remoteFileB - it is a download
        const QString remoteFileB("A/remoteB.data");
        fakeFolder.remoteModifier().insert(remoteFileA, 100);

        // create local fileNameC - size < quota in db
        const QString fileNameC("A/C.data");
        fakeFolder.localModifier().insert(fileNameC, 0);

        // sync filenameC - size < quota in db => success
        syncSpy.clear();
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(syncSpy.findItem(fileNameC)->_status, SyncFileItem::Status::Success);

        // check db quota for folderA - bytesAvailable have changed to 600 due to new PROPFIND
        QVERIFY(fakeFolder.syncJournal().getFileRecord(folderA, &recordFolderA));
        QCOMPARE(recordFolderA._folderQuota.bytesAvailable, 600);

        QCOMPARE(syncSpy.findItem(remoteFileB)->_status, SyncFileItem::Status::NoStatus);

        // create local fileNameD - size > quota in db
        const QString fileNameD("A/D.data");
        fakeFolder.localModifier().insert(fileNameD, 700);

        // sync fileNameD - size > quota in db => error
        syncSpy.clear();
        QVERIFY(!fakeFolder.syncOnce());
        QCOMPARE(syncSpy.findItem(fileNameD)->_status, SyncFileItem::Status::NormalError);

        // create local fileNameE - size < quota in db
        const QString fileNameE("A/E.data");
        fakeFolder.localModifier().insert(fileNameE, 400);

        // sync fileNameE - size < quota in db => success
        syncSpy.clear();
        QVERIFY(!fakeFolder.syncOnce());
        QCOMPARE(syncSpy.findItem(fileNameE)->_status, SyncFileItem::Status::Success);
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
