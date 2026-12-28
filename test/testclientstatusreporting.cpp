/*
 * SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "account.h"
#include "accountstate.h"
#include "clientstatusreportingcommon.h"
#include "clientstatusreportingdatabase.h"
#include "clientstatusreportingnetwork.h"
#include "configfile.h"
#include "folderman.h"
#include "syncenginetestutils.h"
#include "testhelper.h"
#include "tray/usermodel.h"

#include <QScopeGuard>
#include <QScopedValueRollback>
#include <QSignalSpy>
#include <QTemporaryDir>
#include <QTest>

#include <utility>

using namespace Qt::StringLiterals;

namespace {
const QByteArray successfulResponse = R"({"ocs":{"meta":{"status":"success","statuscode":200},"data":[]}})";
}

class TestClientStatusReporting : public QObject
{
    Q_OBJECT

public:
    using ReportStatus = OCC::ClientStatusReportingStatus;
    static constexpr quint64 firstOccurrence = 10;
    static constexpr quint64 recovery = firstOccurrence + 1;

    static OCC::ClientStatusReportingRecord eventRecord(ReportStatus status, quint64 timestamp = firstOccurrence)
    {
        return {OCC::clientStatusstatusStringFromNumber(status), static_cast<int>(status), 1, timestamp};
    }

    OCC::AccountPtr account;
    OCC::AccountStatePtr accountState;
    QTemporaryDir configDir;
    QString dbFilePath;
    QVariantMap bodyReceivedAndParsed;
    QByteArray response = successfulResponse;
    QList<OCC::ClientStatusReportingStatus> eventsDuringRequest;

private Q_SLOTS:
    void initTestCase()
    {
        OCC::Logger::instance()->setLogFlush(true);
        OCC::Logger::instance()->setLogDebug(true);

        QStandardPaths::setTestModeEnabled(true);
        QVERIFY(configDir.isValid());
        OCC::ConfigFile::setConfDir(configDir.path());

        OCC::ClientStatusReportingNetwork::clientStatusReportingTrySendTimerInterval = 1000;
        OCC::ClientStatusReportingNetwork::repordSendIntervalMs = 2000;

        auto *fakeQnam = new FakeQNAM({});
        account = OCC::Account::create();
        account->setCredentials(new FakeCredentials{fakeQnam});
        account->setUrl(QUrl(("http://example.de")));

        accountState.reset(new OCC::AccountState(account));

        dbFilePath = configDir.filePath(u"diagnostics.db"_s);
        OCC::ClientStatusReportingDatabase::dbPathForTesting = dbFilePath;

        QVariantMap capabilities;
        capabilities[QStringLiteral("security_guard")] = QVariantMap{
            { QStringLiteral("diagnostics"), true }
        };
        account->setCapabilities(capabilities);

        fakeQnam->setOverride([this, fakeQnam](QNetworkAccessManager::Operation op, const QNetworkRequest &req, QIODevice *device) -> QNetworkReply * {
            if (req.url().path() != u"/ocs/v2.php/apps/security_guard/diagnostics"_s) {
                return new FakeErrorReply{op, req, fakeQnam, 404};
            }
            QNetworkReply *reply = nullptr;
            const auto reqBody = device->peek(device->bytesAvailable());
            bodyReceivedAndParsed = QJsonDocument::fromJson(reqBody).toVariant().toMap();
            for (const auto status : std::exchange(eventsDuringRequest, {})) {
                account->reportClientStatus(status);
            }
            reply = new FakePayloadReply(op, req, response, fakeQnam);
            return reply;
        });
    }

    void testReportAndSendStatuses()
    {
        for (int i = 0; i < 2; ++i) {
            // 2 conflicts
            account->reportClientStatus(OCC::ClientStatusReportingStatus::DownloadError_ConflictInvalidCharacters);
            account->reportClientStatus(OCC::ClientStatusReportingStatus::DownloadError_ConflictCaseClash);

            // 3 problems
            account->reportClientStatus(OCC::ClientStatusReportingStatus::UploadError_ServerError);
            account->reportClientStatus(OCC::ClientStatusReportingStatus::DownloadError_ServerError);
            account->reportClientStatus(OCC::ClientStatusReportingStatus::DownloadError_Virtual_File_Hydration_Failure);
            // 3 occurances of case ClientStatusReportingStatus::UploadError_No_Write_Permissions
            account->reportClientStatus(OCC::ClientStatusReportingStatus::DownloadError_Virtual_File_Hydration_Failure);
            account->reportClientStatus(OCC::ClientStatusReportingStatus::DownloadError_Virtual_File_Hydration_Failure);

            // 2 occurances of E2EeError_GeneralError
            account->reportClientStatus(OCC::ClientStatusReportingStatus::E2EeError_GeneralError);
            account->reportClientStatus(OCC::ClientStatusReportingStatus::E2EeError_GeneralError);

            // 3 occurances of case ClientStatusReportingStatus::UploadError_Virus_Detected
            account->reportClientStatus(OCC::ClientStatusReportingStatus::UploadError_Virus_Detected);
            account->reportClientStatus(OCC::ClientStatusReportingStatus::UploadError_Virus_Detected);
            account->reportClientStatus(OCC::ClientStatusReportingStatus::UploadError_Virus_Detected);

            QTRY_VERIFY(!bodyReceivedAndParsed.isEmpty());

            // we must have 3 virus_detected category statuses
            const auto virusDetectedErrorsReceived = bodyReceivedAndParsed.value("virus_detected").toMap();
            QVERIFY(!virusDetectedErrorsReceived.isEmpty());
            QCOMPARE(virusDetectedErrorsReceived.value("count"), 3);

            // we must have 2 e2ee errors
            const auto e2eeErrorsReceived = bodyReceivedAndParsed.value("e2ee_errors").toMap();
            QVERIFY(!e2eeErrorsReceived.isEmpty());
            QCOMPARE(e2eeErrorsReceived.value("count"), 2);

            // we must have 2 conflicts
            const auto conflictsReceived = bodyReceivedAndParsed.value("sync_conflicts").toMap();
            QVERIFY(!conflictsReceived.isEmpty());
            QCOMPARE(conflictsReceived.value("count"), 2);

            // we must have 3 problems
            const auto problemsReceived = bodyReceivedAndParsed.value("problems").toMap();
            QVERIFY(!problemsReceived.isEmpty());
            QCOMPARE(problemsReceived.size(), 3);
            const auto specificProblemMultipleOccurances = problemsReceived.value(OCC::clientStatusstatusStringFromNumber(OCC::ClientStatusReportingStatus::DownloadError_Virtual_File_Hydration_Failure)).toMap();
            // among those, 3 occurances of specific problem
            QCOMPARE(specificProblemMultipleOccurances.value("count"), 3);

            bodyReceivedAndParsed.clear();
        }
    }

    void testNothingReportedAndNothingSent()
    {
        QTest::qWait(OCC::ClientStatusReportingNetwork::clientStatusReportingTrySendTimerInterval + OCC::ClientStatusReportingNetwork::repordSendIntervalMs);
        QVERIFY(bodyReceivedAndParsed.isEmpty());
    }

    void testConflictRefresh()
    {
        const auto client = OCC::Account::create();
        client->setSyncConflictReport(QVariantMap{});
        QVERIFY(OCC::ClientStatusReport::build(*client, {}, {}).isEmpty());

        const auto conflicts = QVariantMap{{u"count"_s, 5}, {u"oldest"_s, firstOccurrence}};
        client->setSyncConflictReport(conflicts);
        const auto report = OCC::ClientStatusReport::build(*client, {}, {});
        QCOMPARE(report.value(u"sync_conflicts"_s).toMap(), conflicts);
        const auto clash = eventRecord(ReportStatus::DownloadError_ConflictCaseClash);
        QCOMPARE(OCC::ClientStatusReport::build(*client, report, {clash}), report);
        QCOMPARE(OCC::ClientStatusReport::build(*client, report, {}), report);

        client->setSyncConflictReport(QVariantMap{});
        const auto cleared = OCC::ClientStatusReport::build(*client, report, {clash});
        QCOMPARE(cleared.value(u"sync_conflicts"_s), QVariantMap{});
        QVERIFY(OCC::ClientStatusReport::build(*client, cleared, {}).isEmpty());
    }

    void testCurrentConflictsAndCleanup()
    {
        const auto database = OCC::ClientStatusReportingDatabase(account.data());
        const auto oldest = QDateTime::currentMSecsSinceEpoch();
        const auto snapshot = QVariantMap{{u"count"_s, 5}, {u"oldest"_s, oldest}};
        account->setSyncConflictReport(snapshot);
        for (auto i = 0; i < 10; ++i) {
            account->reportClientStatus(OCC::ClientStatusReportingStatus::DownloadError_ConflictCaseClash);
        }
        account->reportClientStatus(OCC::ClientStatusReportingStatus::DownloadError_ServerError);
        QTRY_COMPARE(bodyReceivedAndParsed.value(u"sync_conflicts"_s).toMap(), snapshot);
        const auto problems = bodyReceivedAndParsed.value(u"problems"_s).toMap();
        QVERIFY(!problems.isEmpty());
        QTRY_COMPARE(database.lastSentReport(), bodyReceivedAndParsed);
        bodyReceivedAndParsed.clear();

        // A restart or reconciliation has no inventory yet, rather than zero conflicts.
        account->setSyncConflictReport(std::nullopt);
        account->setCapabilities({});
        account->setCapabilities({{u"security_guard"_s, QVariantMap{{u"diagnostics"_s, true}}}});
        QTest::qWait(OCC::ClientStatusReportingNetwork::clientStatusReportingTrySendTimerInterval + OCC::ClientStatusReportingNetwork::repordSendIntervalMs);
        QVERIFY(bodyReceivedAndParsed.isEmpty());

        // Refresh outstanding conflicts when the reporting interval elapses, even without new events.
        account->setSyncConflictReport(snapshot);
        QTRY_COMPARE(bodyReceivedAndParsed.value(u"sync_conflicts"_s).toMap(), snapshot);
        QCOMPARE(bodyReceivedAndParsed.value(u"problems"_s).toMap(), problems);
        bodyReceivedAndParsed.clear();

        // A malformed acknowledgement must not discard the report or suppress retries.
        const auto restoreResponse = QScopedValueRollback(response, QByteArray("{}"));
        account->setSyncConflictReport(QVariantMap{});
        account->reportClientStatus(OCC::ClientStatusReportingStatus::DownloadError_ConflictCaseClash);
        QTRY_VERIFY(!bodyReceivedAndParsed.isEmpty());
        QVERIFY(bodyReceivedAndParsed.value(u"sync_conflicts"_s).toMap().isEmpty());
        QCOMPARE(bodyReceivedAndParsed.value(u"problems"_s).toMap(), problems);
        bodyReceivedAndParsed.clear();

        response = R"({"ocs":{"meta":{"status":"failure","statuscode":500}}})";
        QTRY_VERIFY(!bodyReceivedAndParsed.isEmpty());
        QCOMPARE(bodyReceivedAndParsed.value(u"problems"_s).toMap(), problems);
        bodyReceivedAndParsed.clear();

        response = successfulResponse;
        QTRY_VERIFY(!bodyReceivedAndParsed.isEmpty());
        QVERIFY(bodyReceivedAndParsed.value(u"sync_conflicts"_s).toMap().isEmpty());
        QCOMPARE(bodyReceivedAndParsed.value(u"problems"_s).toMap(), problems);
        bodyReceivedAndParsed.clear();
        QTest::qWait(OCC::ClientStatusReportingNetwork::clientStatusReportingTrySendTimerInterval + OCC::ClientStatusReportingNetwork::repordSendIntervalMs);
        QVERIFY(bodyReceivedAndParsed.isEmpty());
        account->setSyncConflictReport(std::nullopt);
    }

    void testServerErrorCleanupPreservesOtherCategories_data()
    {
        QTest::addColumn<bool>("keepOtherProblems");
        QTest::newRow("preserve other problems") << true;
        QTest::newRow("empty problems category") << false;
    }

    void testServerErrorCleanupPreservesOtherCategories()
    {
        QFETCH(bool, keepOtherProblems);
        const auto client = OCC::Account::create();
        client->setSyncConflictReport(QVariantMap{});
        const auto issue = QVariantMap{{u"count"_s, 3}, {u"oldest"_s, firstOccurrence}};
        const auto upload = eventRecord(ReportStatus::UploadError_ServerError);
        const auto download = eventRecord(ReportStatus::DownloadError_ServerError);
        const auto hydration = eventRecord(ReportStatus::DownloadError_Virtual_File_Hydration_Failure);
        auto problems = keepOtherProblems ? QVariantMap{{hydration._name, issue}, {u"Unknown.Error"_s, issue}} : QVariantMap{};
        const auto expected = QVariantMap{
            {u"sync_conflicts"_s, QVariantMap{}},
            {u"problems"_s, problems},
            {u"virus_detected"_s, issue},
            {u"e2ee_errors"_s, issue},
        };
        auto previous = expected;
        problems.insert(upload._name, issue);
        problems.insert(download._name, issue);
        previous[u"problems"_s] = problems;
        QVERIFY(OCC::ClientStatusReport::build(*client, previous, {}).isEmpty());

        client->setServerErrorsResolvedAt(recovery);
        QCOMPARE(OCC::ClientStatusReport::build(*client, previous, {download}), expected);
        const auto newFailure = eventRecord(ReportStatus::DownloadError_ServerError, recovery);
        const auto report = OCC::ClientStatusReport::build(*client, expected, {newFailure});
        QCOMPARE(report.value(u"problems"_s).toMap().value(download._name).toMap().value(u"count"_s).toInt(), 1);
    }

    void testReportCacheIsAccountLocalAndPersistent()
    {
        const auto otherPath = dbFilePath + u".other"_s;
        QFile::remove(otherPath);
        OCC::ClientStatusReportingDatabase::dbPathForTesting = otherPath;
        const auto report = QVariantMap{{u"sync_conflicts"_s, QVariantMap{{u"count"_s, 2}}}};
        {
            const auto otherDatabase = OCC::ClientStatusReportingDatabase(account.data());
            QVERIFY(otherDatabase.isInitialized());
            QVERIFY(otherDatabase.lastSentReport().isEmpty());
            otherDatabase.setLastSentReport(report);
            OCC::ClientStatusReportingDatabase::dbPathForTesting = dbFilePath;
            const auto originalDatabase = OCC::ClientStatusReportingDatabase(account.data());
            QVERIFY(originalDatabase.lastSentReport() != report);
            QCOMPARE(otherDatabase.lastSentReport(), report);
        }
        OCC::ClientStatusReportingDatabase::dbPathForTesting = otherPath;
        {
            const auto reopenedDatabase = OCC::ClientStatusReportingDatabase(account.data());
            QCOMPARE(reopenedDatabase.lastSentReport(), report);
        }
        OCC::ClientStatusReportingDatabase::dbPathForTesting = dbFilePath;
        QFile::remove(otherPath);
    }

    void testUnknownInventory_data()
    {
        QTest::addColumn<bool>("cachedReport");
        QTest::addColumn<bool>("queuedConflicts");
        QTest::newRow("startup") << false << false;
        QTest::newRow("startup with conflict events") << false << true;
        QTest::newRow("cached conflicts") << true << false;
        QTest::newRow("cached conflicts and new events") << true << true;
    }

    void testUnknownInventory()
    {
        QFETCH(bool, cachedReport);
        QFETCH(bool, queuedConflicts);
        const auto client = OCC::Account::create();
        client->setSyncConflictReport(std::nullopt);
        const auto conflicts = QVariantMap{{u"count"_s, 5}, {u"oldest"_s, firstOccurrence}};
        const auto previous = cachedReport ? QVariantMap{{u"sync_conflicts"_s, conflicts}} : QVariantMap{};
        auto records = QVector<OCC::ClientStatusReportingRecord>{};
        if (queuedConflicts) {
            records.append(eventRecord(ReportStatus::DownloadError_ConflictCaseClash));
        }
        QVERIFY(OCC::ClientStatusReport::build(*client, previous, records).isEmpty());

        const auto upload = eventRecord(ReportStatus::UploadError_ServerError);
        records.append(upload);
        records.append(eventRecord(ReportStatus::E2EeError_GeneralError));
        records.append(eventRecord(ReportStatus::UploadError_Virus_Detected));
        const auto report = OCC::ClientStatusReport::build(*client, previous, records);
        const auto event = QVariantMap{{u"count"_s, 1}, {u"oldest"_s, firstOccurrence}};
        const auto queued = queuedConflicts ? event : QVariantMap{};
        auto expected = QVariantMap{
            {u"problems"_s, QVariantMap{{upload._name, event}}},
            {u"e2ee_errors"_s, event},
            {u"virus_detected"_s, event},
            {u"sync_conflicts"_s, cachedReport ? conflicts : queued},
        };
        QCOMPARE(report, expected);

        client->setSyncConflictReport(QVariantMap{});
        client->setServerErrorsResolvedAt(recovery);
        expected[u"problems"_s] = QVariantMap{};
        expected[u"sync_conflicts"_s] = QVariantMap{};
        QCOMPARE(OCC::ClientStatusReport::build(*client, report, {}), expected);
    }

    void testConflictInventoryFromActivities_data()
    {
        using Status = OCC::SyncFileItem::Status;
        QTest::addColumn<QList<Status>>("statuses");
        QTest::addColumn<bool>("success");
        QTest::addColumn<int>("expectedCount");
        QTest::newRow("ordinary conflict") << QList<Status>{Status::Conflict} << false << 1;
        QTest::newRow("case clash") << QList<Status>{Status::FileNameClash} << false << 1;
        QTest::newRow("invalid filename") << QList<Status>{Status::FileNameInvalid} << false << 1;
        QTest::newRow("successful run with case clash") << QList<Status>{Status::FileNameClash} << true << 1;
        QTest::newRow("successful run with invalid filename") << QList<Status>{Status::FileNameInvalid} << true << 1;
        QTest::newRow("mixed errors") << QList<Status>{Status::NormalError, Status::FileNameClash, Status::FileNameInvalid, Status::Conflict} << false << 3;
        QTest::newRow("resolved") << QList<Status>{} << true << 0;
    }

    void testConflictInventoryFromActivities()
    {
        QFETCH(QList<OCC::SyncFileItem::Status>, statuses);
        QFETCH(bool, success);
        QFETCH(int, expectedCount);
        auto folderDir = QTemporaryDir{};
        QVERIFY(folderDir.isValid());
        const auto folderMan = OCC::FolderMan::instance();
        folderMan->setSyncEnabled(false);
        const auto folder = folderMan->addFolder(accountState.data(), folderDefinition(folderDir.path()));
        QVERIFY(folder);
        const auto removeFolder = qScopeGuard([folderMan, folder] {
            folderMan->removeFolder(folder);
        });
        auto user = OCC::User{accountState};
        auto &engine = folder->syncEngine();
        QObject::disconnect(&engine, &OCC::SyncEngine::finished, folder, nullptr);
        engine.progressInfo()->_status = OCC::ProgressInfo::Reconcile;
        user.slotProgressInfo(folder->alias(), *engine.progressInfo());
        QVERIFY(!account->syncConflictReport());

        auto timestamp = qint64{1};
        for (const auto status : statuses) {
            auto activity = OCC::Activity{};
            activity._type = OCC::Activity::SyncFileItemType;
            activity._folder = folder->alias();
            activity._file = QString::number(timestamp);
            activity._id = timestamp;
            activity._dateTime = QDateTime::fromMSecsSinceEpoch(timestamp++);
            activity._syncFileItemStatus = status;
            user.getActivityModel()->addErrorToActivityList(activity, OCC::ActivityListModel::ErrorType::SyncError);
        }

        engine.progressInfo()->_status = OCC::ProgressInfo::Done;
        Q_EMIT engine.finished(success);
        QVERIFY(account->syncConflictReport());
        if (expectedCount == 0) {
            QVERIFY(account->syncConflictReport()->isEmpty());
        } else {
            QCOMPARE(account->syncConflictReport()->value(u"count"_s).toInt(), expectedCount);
            QCOMPARE(account->syncConflictReport()->value(u"oldest"_s).toLongLong(), statuses.first() == OCC::SyncFileItem::NormalError ? 2 : 1);
        }
    }

    void testEventsDuringRequest()
    {
        const auto database = OCC::ClientStatusReportingDatabase(account.data());
        database.setLastSentReport({});
        database.setLastSentReportTimestamp(0);
        account->reportClientStatus(ReportStatus::UploadError_ServerError);
        eventsDuringRequest = {ReportStatus::UploadError_ServerError, ReportStatus::UploadError_Virus_Detected};
        QTRY_VERIFY(database.getLastSentReportTimestamp() > 0);
        const auto pending = database.getClientStatusReportingRecords();
        QCOMPARE(pending.size(), 2);
        for (const auto &record : pending) {
            QCOMPARE(record._numOccurences, 1);
        }
        database.setLastSentReportTimestamp(0);
        QTRY_VERIFY(database.getClientStatusReportingRecords().isEmpty());
        QCOMPARE(bodyReceivedAndParsed.value(u"virus_detected"_s).toMap().value(u"count"_s).toInt(), 1);
    }

    void testCleanupWithNewProblem() const
    {
        const auto database = OCC::ClientStatusReportingDatabase(account.data());
        const auto issue = QVariantMap{{u"count"_s, 1}, {u"oldest"_s, firstOccurrence}};
        const auto upload = QString::fromUtf8(OCC::clientStatusstatusStringFromNumber(ReportStatus::UploadError_ServerError));
        const auto hydration = QString::fromUtf8(OCC::clientStatusstatusStringFromNumber(ReportStatus::DownloadError_Virtual_File_Hydration_Failure));
        database.setLastSentReport({{u"sync_conflicts"_s, issue},
                                    {u"virus_detected"_s, issue},
                                    {u"e2ee_errors"_s, issue},
                                    {u"problems"_s, QVariantMap{{upload, issue}, {u"Unknown.Error"_s, issue}}}});
        database.setLastSentReportTimestamp(0);
        account->setSyncConflictReport(QVariantMap{});
        account->setServerErrorsResolvedAt(recovery);
        account->reportClientStatus(ReportStatus::DownloadError_Virtual_File_Hydration_Failure);
        QTRY_VERIFY(database.getLastSentReportTimestamp() > 0);
        const auto problems = bodyReceivedAndParsed.value(u"problems"_s).toMap();
        QVERIFY(problems.contains(hydration));
        QVERIFY(!problems.contains(upload));
        QVERIFY(bodyReceivedAndParsed.value(u"sync_conflicts"_s).toMap().isEmpty());
        QCOMPARE(problems.value(u"Unknown.Error"_s).toMap(), issue);
        QCOMPARE(bodyReceivedAndParsed.value(u"virus_detected"_s).toMap(), issue);
        QCOMPARE(bodyReceivedAndParsed.value(u"e2ee_errors"_s).toMap(), issue);
    }

    void testFolderMembershipChanges() const
    {
        const auto manager = OCC::FolderMan::instance();
        manager->setSyncEnabled(false);
        auto primary = OCC::Account::create();
        primary->setUrl(QUrl(u"http://localhost/owncloud"_s));
        auto *network = new FakeQNAM({});
        primary->setCredentials(new FakeCredentials{network});
        auto state = OCC::AccountStatePtr(new OCC::AccountState(primary));
        auto user = OCC::User{state};
        auto first = QTemporaryDir{};
        auto second = QTemporaryDir{};
        QVERIFY(first.isValid() && second.isValid());
        auto definition = folderDefinition(first.path());
        definition.targetPath = u"/"_s;
        const auto folder = manager->addFolder(state.data(), definition);
        QVERIFY(folder);
        const auto cleanup = qScopeGuard([manager, folder] {
            manager->removeFolder(folder);
        });
        auto finished = QSignalSpy(folder, &OCC::Folder::syncFinished);
        constexpr auto serviceUnavailable = 503;
        network->setOverride([network](auto operation, const auto &request, QIODevice *) {
            return new FakeErrorReply{operation, request, network, serviceUnavailable};
        });
        folder->prepareToSync();
        folder->startSync();
        QTRY_COMPARE(finished.size(), 1);
        QCOMPARE(folder->syncResult().status(), OCC::SyncResult::Error);
        QVERIFY(!primary->syncConflictReport());
        QCOMPARE(primary->serverErrorsResolvedAt(), 0);

        network->setOverride({});
        finished.clear();
        folder->prepareToSync();
        folder->startSync();
        QTRY_COMPARE(finished.size(), 1);
        QCOMPARE(folder->syncResult().status(), OCC::SyncResult::Success);
        QVERIFY(primary->syncConflictReport());
        QVERIFY(primary->syncConflictReport()->isEmpty());
        const auto recovered = primary->serverErrorsResolvedAt();
        QVERIFY(recovered > 0);

        const auto other = manager->addFolder(accountState.data(), folderDefinition(second.path()));
        QVERIFY(other);
        const auto preserved = primary->syncConflictReport().has_value();
        manager->removeFolder(other);
        QVERIFY(preserved);
        QCOMPARE(primary->serverErrorsResolvedAt(), recovered);

        const auto added = manager->addFolder(state.data(), folderDefinition(second.path()));
        QVERIFY(added);
        const auto invalidated = !primary->syncConflictReport() && primary->serverErrorsResolvedAt() == 0;
        manager->removeFolder(added);
        QVERIFY(invalidated);
        QVERIFY(primary->syncConflictReport());
        QCOMPARE(primary->serverErrorsResolvedAt(), recovered);
    }

    void cleanupTestCase()
    {
        accountState.reset(nullptr);
        account.reset();
    }
};

QTEST_MAIN(TestClientStatusReporting)
#include "testclientstatusreporting.moc"
