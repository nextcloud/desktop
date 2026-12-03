/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2018 ownCloud GmbH
 * SPDX-License-Identifier: CC0-1.0
 *
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include "syncenginetestutils.h"
#include <QScopeGuard>
#include <QtTest>
#include <syncengine.h>

using namespace OCC;
using namespace Qt::StringLiterals;

SyncJournalFileRecord journalRecord(FakeFolder &folder, const QByteArray &path)
{
    SyncJournalFileRecord rec;
    [[maybe_unused]] const auto result = folder.syncJournal().getFileRecord(path, &rec);
    return rec;
}

class TestBlacklist : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void initTestCase()
    {
        OCC::Logger::instance()->setLogFlush(true);
        OCC::Logger::instance()->setLogDebug(true);

        QStandardPaths::setTestModeEnabled(true);
    }

    void testBlacklistBasic_data()
    {
        QTest::addColumn<bool>("remote");
        QTest::newRow("remote") << true;
        QTest::newRow("local") << false;
    }

    void testBlacklistBasic()
    {
        QFETCH(bool, remote);

        FakeFolder fakeFolder{ FileInfo::A12_B12_C12_S12() };
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
        ItemCompletedSpy completeSpy(fakeFolder);

        auto &modifier = remote ? fakeFolder.remoteModifier() : static_cast<FileModifier&>(fakeFolder.localModifier());

        int counter = 0;
        const QByteArray testFileName = QByteArrayLiteral("A/new");
        QByteArray reqId;
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &req, QIODevice *) -> QNetworkReply * {
            if (req.url().path().endsWith(testFileName)) {
                reqId = req.rawHeader("X-Request-ID");
            }
            if (!remote && op == QNetworkAccessManager::PutOperation) {
                ++counter;
            }
            if (remote && op == QNetworkAccessManager::GetOperation) {
                ++counter;
            }
            return nullptr;
        });

        auto cleanup = [&]() {
            completeSpy.clear();
        };

        auto initialEtag = journalRecord(fakeFolder, "A")._etag;
        QVERIFY(!initialEtag.isEmpty());

        // The first sync and the download will fail - the item will be blacklisted
        modifier.insert(testFileName);
        fakeFolder.serverErrorPaths().append(testFileName, 500); // will be blacklisted
        QVERIFY(!fakeFolder.syncOnce());
        {
            auto it = completeSpy.findItem(testFileName);
            QVERIFY(it);
            QCOMPARE(it->_status, SyncFileItem::NormalError); // initial error visible
            QCOMPARE(it->_instruction, CSYNC_INSTRUCTION_NEW);

            auto entry = fakeFolder.syncJournal().errorBlacklistEntry(testFileName);
            QVERIFY(entry.isValid());
            QCOMPARE(entry._errorCategory, SyncJournalErrorBlacklistRecord::Normal);
            QCOMPARE(entry._retryCount, 1);
            QCOMPARE(counter, 1);
            QVERIFY(entry._ignoreDuration > 0);
            QCOMPARE(entry._requestId, reqId);

            if (remote) {
                QCOMPARE(journalRecord(fakeFolder, "A")._etag, initialEtag);
            }
        }
        cleanup();

        // Ignored during the second run - but soft errors are also errors
        QVERIFY(!fakeFolder.syncOnce());
        {
            auto it = completeSpy.findItem(testFileName);
            QVERIFY(it);
            QCOMPARE(it->_status, SyncFileItem::BlacklistedError);
            QCOMPARE(it->_instruction, CSYNC_INSTRUCTION_IGNORE); // no retry happened!

            auto entry = fakeFolder.syncJournal().errorBlacklistEntry(testFileName);
            QVERIFY(entry.isValid());
            QCOMPARE(entry._errorCategory, SyncJournalErrorBlacklistRecord::Normal);
            QCOMPARE(entry._retryCount, 1);
            QCOMPARE(counter, 1);
            QVERIFY(entry._ignoreDuration > 0);
            QCOMPARE(entry._requestId, reqId);

            if (remote) {
                QCOMPARE(journalRecord(fakeFolder, "A")._etag, initialEtag);
            }
        }
        cleanup();

        // Let's expire the blacklist entry to verify it gets retried
        {
            auto entry = fakeFolder.syncJournal().errorBlacklistEntry(testFileName);
            entry._ignoreDuration = 1;
            entry._lastTryTime -= 1;
            fakeFolder.syncJournal().setErrorBlacklistEntry(entry);
        }
        QVERIFY(!fakeFolder.syncOnce());
        {
            auto it = completeSpy.findItem(testFileName);
            QVERIFY(it);
            QCOMPARE(it->_status, SyncFileItem::BlacklistedError); // blacklisted as it's just a retry
            QCOMPARE(it->_instruction, CSYNC_INSTRUCTION_NEW); // retry!

            auto entry = fakeFolder.syncJournal().errorBlacklistEntry(testFileName);
            QVERIFY(entry.isValid());
            QCOMPARE(entry._errorCategory, SyncJournalErrorBlacklistRecord::Normal);
            QCOMPARE(entry._retryCount, 2);
            QCOMPARE(counter, 2);
            QVERIFY(entry._ignoreDuration > 0);
            QCOMPARE(entry._requestId, reqId);

            if (remote) {
                QCOMPARE(journalRecord(fakeFolder, "A")._etag, initialEtag);
            }
        }
        cleanup();

        // When the file changes a retry happens immediately
        modifier.appendByte(testFileName);
        QVERIFY(!fakeFolder.syncOnce());
        {
            auto it = completeSpy.findItem(testFileName);
            QVERIFY(it);
            QCOMPARE(it->_status, SyncFileItem::BlacklistedError);
            QCOMPARE(it->_instruction, CSYNC_INSTRUCTION_NEW); // retry!

            auto entry = fakeFolder.syncJournal().errorBlacklistEntry(testFileName);
            QVERIFY(entry.isValid());
            QCOMPARE(entry._errorCategory, SyncJournalErrorBlacklistRecord::Normal);
            QCOMPARE(entry._retryCount, 3);
            QCOMPARE(counter, 3);
            QVERIFY(entry._ignoreDuration > 0);
            QCOMPARE(entry._requestId, reqId);

            if (remote) {
                QCOMPARE(journalRecord(fakeFolder, "A")._etag, initialEtag);
            }
        }
        cleanup();

        // When the error goes away and the item is retried, the sync succeeds
        fakeFolder.serverErrorPaths().clear();
        {
            auto entry = fakeFolder.syncJournal().errorBlacklistEntry(testFileName);
            entry._ignoreDuration = 1;
            entry._lastTryTime -= 1;
            fakeFolder.syncJournal().setErrorBlacklistEntry(entry);
        }
        QVERIFY(fakeFolder.syncOnce());
        {
            auto it = completeSpy.findItem(testFileName);
            QVERIFY(it);
            QCOMPARE(it->_status, SyncFileItem::Success);
            QCOMPARE(it->_instruction, CSYNC_INSTRUCTION_NEW);

            auto entry = fakeFolder.syncJournal().errorBlacklistEntry(testFileName);
            QVERIFY(!entry.isValid());
            QCOMPARE(counter, 4);

            if (remote) {
                QCOMPARE(journalRecord(fakeFolder, "A")._etag, fakeFolder.currentRemoteState().find("A")->etag);
            }
        }
        cleanup();

        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
    }

    void testLocalFileChangingDuringUploadIsBackedOff()
    {
        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        ItemCompletedSpy completeSpy(fakeFolder);

        auto putCounter = 0;
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &, QIODevice *) -> QNetworkReply * {
            if (op == QNetworkAccessManager::PutOperation) {
                ++putCounter;
            }
            return nullptr;
        });

        // Every file modified within the last hour counts as still being written to
        const auto previousMinimumFileAge = SyncEngine::minimumFileAgeForUpload;
        const auto restoreMinimumFileAge = qScopeGuard([previousMinimumFileAge] {
            SyncEngine::minimumFileAgeForUpload = previousMinimumFileAge;
        });
        SyncEngine::minimumFileAgeForUpload = std::chrono::hours(1);

        // Waits for the sync the engine schedules for the end of a backoff and returns its result
        const auto waitForScheduledSync = [&] {
            constexpr auto scheduledSyncTimeout = std::chrono::seconds(10);
            QSignalSpy finishedSpy(&fakeFolder.syncEngine(), &SyncEngine::finished);
            if (!finishedSpy.wait(scheduledSyncTimeout)) {
                return std::optional<bool>{};
            }
            return std::optional<bool>{finishedSpy.first().first().toBool()};
        };

        const auto testFileName = u"A/changing"_s;
        const auto blacklistEntry = [&] {
            return fakeFolder.syncJournal().errorBlacklistEntry(testFileName);
        };

        // A file changing once is retried by the next sync without delay
        fakeFolder.localModifier().insert(testFileName);
        QVERIFY(!fakeFolder.syncOnce());
        {
            const auto item = completeSpy.findItem(testFileName);
            QVERIFY(item);
            QCOMPARE(item->_status, SyncFileItem::SoftError);
            QCOMPARE(item->_errorString, u"Local file changed during sync."_s);
            QCOMPARE(fakeFolder.syncEngine().isAnotherSyncNeeded(), ImmediateFollowUp);

            const auto entry = blacklistEntry();
            QVERIFY(entry.isValid());
            QCOMPARE(entry._errorCategory, SyncJournalErrorBlacklistRecord::LocalFileChanged);
            QCOMPARE(entry._retryCount, 1);
            QCOMPARE(entry._ignoreDuration, 0);
        }
        completeSpy.clear();

        // Changing again during the retry starts the backoff
        fakeFolder.localModifier().appendByte(testFileName);
        QVERIFY(!fakeFolder.syncOnce());
        qint64 firstBackoff = 0;
        {
            const auto item = completeSpy.findItem(testFileName);
            QVERIFY(item);
            QCOMPARE(item->_instruction, CSYNC_INSTRUCTION_NEW);
            QCOMPARE(item->_status, SyncFileItem::BlacklistedError);

            const auto entry = blacklistEntry();
            QCOMPARE(entry._errorCategory, SyncJournalErrorBlacklistRecord::LocalFileChanged);
            QCOMPARE(entry._retryCount, 2);
            QVERIFY(entry._ignoreDuration > 0);
            firstBackoff = entry._ignoreDuration;
        }
        completeSpy.clear();

        // Further local changes do not lift the backoff, and no immediate follow-up sync is requested
        const auto remainingBackoff = 2;
        const auto shortenBackoff = [&] {
            auto entry = blacklistEntry();
            entry._lastTryTime = QDateTime::currentSecsSinceEpoch() - entry._ignoreDuration + remainingBackoff;
            fakeFolder.syncJournal().setErrorBlacklistEntry(entry);
        };
        shortenBackoff();
        fakeFolder.localModifier().appendByte(testFileName);
        QVERIFY(!fakeFolder.syncOnce());
        {
            const auto item = completeSpy.findItem(testFileName);
            QVERIFY(item);
            QCOMPARE(item->_instruction, CSYNC_INSTRUCTION_IGNORE);
            QCOMPARE(item->_status, SyncFileItem::BlacklistedError);
            QCOMPARE(fakeFolder.syncEngine().isAnotherSyncNeeded(), NoFollowUpSync);
            QCOMPARE(blacklistEntry()._retryCount, 2);
        }
        completeSpy.clear();

        // A sync is scheduled for the end of the backoff; the file is still changing, so the backoff grows
        QCOMPARE(waitForScheduledSync(), std::optional<bool>{false});
        {
            const auto item = completeSpy.findItem(testFileName);
            QVERIFY(item);
            QCOMPARE(item->_instruction, CSYNC_INSTRUCTION_NEW);
            QCOMPARE(item->_status, SyncFileItem::BlacklistedError);

            const auto entry = blacklistEntry();
            QCOMPARE(entry._retryCount, 3);
            QCOMPARE(entry._ignoreDuration, firstBackoff * 5);
        }
        completeSpy.clear();

        // The backoff is bounded
        const auto maxLocalFileChangedBackoff = std::chrono::seconds(std::chrono::hours(1)).count();
        {
            auto entry = blacklistEntry();
            entry._ignoreDuration = maxLocalFileChangedBackoff - 1;
            entry._lastTryTime = QDateTime::currentSecsSinceEpoch() - entry._ignoreDuration;
            fakeFolder.syncJournal().setErrorBlacklistEntry(entry);
        }
        fakeFolder.localModifier().appendByte(testFileName);
        QVERIFY(!fakeFolder.syncOnce());
        QCOMPARE(blacklistEntry()._retryCount, 4);
        QCOMPARE(blacklistEntry()._ignoreDuration, maxLocalFileChangedBackoff);
        QCOMPARE(putCounter, 0);
        completeSpy.clear();

        // Once the file stopped changing, the sync scheduled for the end of the backoff uploads it
        SyncEngine::minimumFileAgeForUpload = std::chrono::milliseconds(0);
        shortenBackoff();
        QVERIFY(!fakeFolder.syncOnce());
        QCOMPARE(completeSpy.findItem(testFileName)->_instruction, CSYNC_INSTRUCTION_IGNORE);
        completeSpy.clear();

        QCOMPARE(waitForScheduledSync(), std::optional<bool>{true});
        {
            const auto item = completeSpy.findItem(testFileName);
            QVERIFY(item);
            QCOMPARE(item->_status, SyncFileItem::Success);
            QVERIFY(!blacklistEntry().isValid());
            QCOMPARE(putCounter, 1);
        }
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
    }
};

QTEST_GUILESS_MAIN(TestBlacklist)
#include "testblacklist.moc"
