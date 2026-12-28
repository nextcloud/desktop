/*
 * SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "account.h"
#include "clientstatusreportingcommon.h"
#include "clientstatusreportingdatabase.h"
#include "clientstatusreportingnetwork.h"
#include "configfile.h"
#include "syncenginetestutils.h"

#include <QScopedValueRollback>
#include <QTemporaryDir>
#include <QTest>

#include <utility>

using namespace Qt::StringLiterals;

namespace
{
const QByteArray successfulResponse = R"({"ocs":{"meta":{"status":"success","statuscode":200},"data":[]}})";
}

class TestClientStatusReporting : public QObject
{
    Q_OBJECT

    using ReportStatus = OCC::ClientStatusReportingStatus;
    OCC::AccountPtr account;
    QTemporaryDir configDir;
    QVariantMap bodyReceivedAndParsed;
    int requestCount = 0;
    QByteArray response = successfulResponse;
    QList<ReportStatus> eventsDuringRequest;
    QVector<OCC::ClientStatusReportingRecord> pendingAfterResolution;
    bool resolveDuringRequest = false;
    static constexpr auto pollIntervalMs = 100;
    static constexpr auto reportIntervalMs = 3 * pollIntervalMs;
    static constexpr auto quietPeriodMs = reportIntervalMs + 2 * pollIntervalMs;

    [[nodiscard]] bool noFurtherRequests() const
    {
        const auto receivedRequest = [this, before = requestCount] {
            return requestCount != before;
        };
        return !QTest::qWaitFor(receivedRequest, quietPeriodMs);
    }

    [[nodiscard]] bool waitForReport() const
    {
        return QTest::qWaitFor([this] {
            return !bodyReceivedAndParsed.isEmpty();
        });
    }

    static bool waitForEmptyQueue(const OCC::ClientStatusReportingDatabase &database)
    {
        return QTest::qWaitFor([&database] {
            return database.getClientStatusReportingRecords().isEmpty();
        });
    }

    void verifyReportedStatuses(const QByteArray &hydrationKey) const
    {
        QCOMPARE(bodyReceivedAndParsed.value(u"virus_detected"_s).toMap().value(u"count"_s), 3);
        QCOMPARE(bodyReceivedAndParsed.value(u"e2ee_errors"_s).toMap().value(u"count"_s), 2);
        QCOMPARE(bodyReceivedAndParsed.value(u"sync_conflicts"_s).toMap().value(u"count"_s), 2);
        const auto problems = bodyReceivedAndParsed.value(u"problems"_s).toMap();
        QCOMPARE(problems.size(), 3);
        QCOMPARE(problems.value(hydrationKey).toMap().value(u"count"_s), 3);
    }

    void verifyConflictCleared(const QVariantMap &problems) const
    {
        QVERIFY(bodyReceivedAndParsed.value(u"sync_conflicts"_s).toMap().isEmpty());
        QCOMPARE(bodyReceivedAndParsed.value(u"problems"_s).toMap(), problems);
    }

private Q_SLOTS:
    void initTestCase()
    {
        OCC::Logger::instance()->setLogFlush(true);
        OCC::Logger::instance()->setLogDebug(true);

        QStandardPaths::setTestModeEnabled(true);
        QVERIFY(configDir.isValid());
        OCC::ConfigFile::setConfDir(configDir.path());

        OCC::ClientStatusReportingNetwork::clientStatusReportingTrySendTimerInterval = pollIntervalMs;
        OCC::ClientStatusReportingNetwork::repordSendIntervalMs = reportIntervalMs;
    }

    void init()
    {
        OCC::ClientStatusReportingDatabase::dbPathForTesting = configDir.filePath(QString::fromLatin1(QTest::currentTestFunction()) + u".db"_s);
        bodyReceivedAndParsed.clear();
        requestCount = 0;
        eventsDuringRequest.clear();
        resolveDuringRequest = false;
        response = successfulResponse;
        auto *fakeQnam = new FakeQNAM({});
        account = OCC::Account::create();
        account->setCredentials(new FakeCredentials{fakeQnam});
        account->setUrl(QUrl(u"http://example.de"_s));
        account->setCapabilities({{u"security_guard"_s, QVariantMap{{u"diagnostics"_s, true}}}});

        fakeQnam->setOverride([this, fakeQnam](QNetworkAccessManager::Operation op, const QNetworkRequest &req, QIODevice *device) -> QNetworkReply * {
            if (req.url().path() != u"/ocs/v2.php/apps/security_guard/diagnostics"_s) {
                return new FakeErrorReply{op, req, fakeQnam, 404};
            }
            ++requestCount;
            if (op != QNetworkAccessManager::PutOperation || !device) {
                constexpr auto badRequest = 400;
                return new FakeErrorReply{op, req, fakeQnam, badRequest};
            }
            const auto reqBody = device->peek(device->bytesAvailable());
            bodyReceivedAndParsed = QJsonDocument::fromJson(reqBody).toVariant().toMap();
            if (std::exchange(resolveDuringRequest, false)) {
                account->setSyncConflictReport(QVariantMap{});
                pendingAfterResolution = OCC::ClientStatusReportingDatabase(account.data()).getClientStatusReportingRecords();
                account->setSyncConflictReport(std::nullopt);
            }
            for (const auto status : std::exchange(eventsDuringRequest, {})) {
                account->reportClientStatus(status);
            }
            return new FakePayloadReply(op, req, response, fakeQnam);
        });
    }

    void testReportAndSendStatuses()
    {
        const auto database = OCC::ClientStatusReportingDatabase(account.data());
        const auto hydration = ReportStatus::DownloadError_Virtual_File_Hydration_Failure;
        const auto hydrationKey = OCC::clientStatusstatusStringFromNumber(hydration);
        const auto events = QList<ReportStatus>{
            ReportStatus::DownloadError_ConflictInvalidCharacters,
            ReportStatus::DownloadError_ConflictCaseClash,
            ReportStatus::UploadError_ServerError,
            ReportStatus::DownloadError_ServerError,
            hydration,
            hydration,
            hydration,
            ReportStatus::E2EeError_GeneralError,
            ReportStatus::E2EeError_GeneralError,
            ReportStatus::UploadError_Virus_Detected,
            ReportStatus::UploadError_Virus_Detected,
            ReportStatus::UploadError_Virus_Detected,
        };
        for (auto round = 0; round < 2; ++round) {
            for (const auto status : events) {
                account->reportClientStatus(status);
            }
            QVERIFY(waitForEmptyQueue(database));
            verifyReportedStatuses(hydrationKey);
            bodyReceivedAndParsed.clear();
        }
    }

    void testNothingReportedAndNothingSent()
    {
        QVERIFY(noFurtherRequests());
    }

    void testRefreshAfterRestart()
    {
        const auto database = OCC::ClientStatusReportingDatabase(account.data());
        const auto oldest = QDateTime::currentMSecsSinceEpoch();
        const auto snapshot = QVariantMap{{u"count"_s, 5}, {u"oldest"_s, oldest}};
        account->setSyncConflictReport(snapshot);
        for (auto eventIndex = 0; eventIndex < 10; ++eventIndex) {
            account->reportClientStatus(ReportStatus::DownloadError_ConflictCaseClash);
        }
        account->reportClientStatus(ReportStatus::DownloadError_ServerError);
        QVERIFY(waitForReport());
        QCOMPARE(bodyReceivedAndParsed.value(u"sync_conflicts"_s).toMap(), snapshot);
        const auto problems = bodyReceivedAndParsed.value(u"problems"_s).toMap();
        QVERIFY(!problems.isEmpty());
        QVERIFY(QTest::qWaitFor([this, &database] {
            return database.lastSentReport() == bodyReceivedAndParsed;
        }));
        bodyReceivedAndParsed.clear();

        // A restart or reconciliation has no inventory yet, rather than zero conflicts.
        account->setSyncConflictReport(std::nullopt);
        account->setCapabilities({});
        account->setCapabilities({{u"security_guard"_s, QVariantMap{{u"diagnostics"_s, true}}}});
        QVERIFY(noFurtherRequests());

        // Refresh outstanding conflicts when the reporting interval elapses, even without new events.
        account->setSyncConflictReport(snapshot);
        QVERIFY(waitForReport());
        QCOMPARE(bodyReceivedAndParsed.value(u"sync_conflicts"_s).toMap(), snapshot);
        QCOMPARE(bodyReceivedAndParsed.value(u"problems"_s).toMap(), problems);
    }

    void testRetryAfterFailedAcknowledgements()
    {
        const auto database = OCC::ClientStatusReportingDatabase(account.data());
        const auto problems = QVariantMap{{u"Unknown.Error"_s, QVariantMap{{u"count"_s, 1}}}};
        const auto previous = QVariantMap{{u"sync_conflicts"_s, QVariantMap{{u"count"_s, 1}}}, {u"problems"_s, problems}};
        database.setLastSentReport(previous);
        account->setSyncConflictReport(QVariantMap{});
        account->reportClientStatus(ReportStatus::DownloadError_ConflictCaseClash);

        const auto failure = QByteArray(R"({"ocs":{"meta":{"status":"failure","statuscode":500}}})");
        for (const auto &reply : {QByteArray("{}"), failure}) {
            response = reply;
            QVERIFY(waitForReport());
            verifyConflictCleared(problems);
            QCOMPARE(database.lastSentReport(), previous);
            QCOMPARE(database.getClientStatusReportingRecords().size(), 1);
            bodyReceivedAndParsed.clear();
        }

        response = successfulResponse;
        QVERIFY(waitForEmptyQueue(database));
        QCOMPARE(database.lastSentReport(), bodyReceivedAndParsed);
        verifyConflictCleared(problems);
        QVERIFY(noFurtherRequests());
    }

    void testReportCacheIsAccountLocalAndPersistent()
    {
        const auto useAccountPaths = QScopedValueRollback(OCC::ClientStatusReportingDatabase::dbPathForTesting, QString{});
        const auto other = OCC::Account::create();
        other->setUrl(QUrl(u"http://other.example.com"_s));
        const auto original = OCC::ClientStatusReportingDatabase(account.data());
        const auto report = QVariantMap{{u"sync_conflicts"_s, QVariantMap{{u"count"_s, 2}}}};
        {
            const auto database = OCC::ClientStatusReportingDatabase(other.data());
            QVERIFY(database.isInitialized());
            QVERIFY(database.lastSentReport().isEmpty());
            database.setLastSentReport(report);
            QVERIFY(original.lastSentReport().isEmpty());
            QCOMPARE(database.lastSentReport(), report);
        }
        const auto reopened = OCC::ClientStatusReportingDatabase(other.data());
        QCOMPARE(reopened.lastSentReport(), report);
    }

    void testRecoveredServerErrorAfterRestart()
    {
        account->setSyncConflictReport(std::nullopt);
        account->reportClientStatus(ReportStatus::DownloadError_ServerError);
        account->reportClientStatus(ReportStatus::UploadError_ServerError);
        const auto recorded = QDateTime::currentMSecsSinceEpoch();
        QVERIFY(QTest::qWaitFor([recorded] {
            return QDateTime::currentMSecsSinceEpoch() > recorded;
        }));
        account->setServerErrorsResolvedAt(QDateTime::currentMSecsSinceEpoch());
        account->setSyncConflictReport(QVariantMap{});
        QVERIFY(noFurtherRequests());
        account->setCapabilities({});
        account->setSyncConflictReport(std::nullopt);
        account->setServerErrorsResolvedAt(0);
        account->setCapabilities({{u"security_guard"_s, QVariantMap{{u"diagnostics"_s, true}}}});
        account->reportClientStatus(ReportStatus::E2EeError_GeneralError);
        QVERIFY(waitForReport());
        QCOMPARE(bodyReceivedAndParsed.value(u"problems"_s).toMap().size(), 0);
    }

    void testResolvedConflictsStayResolvedAfterRestart()
    {
        account->setSyncConflictReport(std::nullopt);
        account->reportClientStatus(ReportStatus::DownloadError_ConflictCaseClash);
        account->reportClientStatus(ReportStatus::DownloadError_ConflictInvalidCharacters);
        account->setSyncConflictReport(QVariantMap{});
        QCOMPARE(requestCount, 0);

        account->setCapabilities({});
        account->setSyncConflictReport(std::nullopt);
        account->setCapabilities({{u"security_guard"_s, QVariantMap{{u"diagnostics"_s, true}}}});
        account->reportClientStatus(ReportStatus::E2EeError_GeneralError);
        QVERIFY(waitForReport());
        QCOMPARE(bodyReceivedAndParsed.value(u"e2ee_errors"_s).toMap().value(u"count"_s), 1);
        QCOMPARE(bodyReceivedAndParsed.value(u"sync_conflicts"_s), QVariantMap{});
    }

    void testInventorySupersedesOnlyEarlierConflicts()
    {
        const auto database = OCC::ClientStatusReportingDatabase(account.data());
        account->setSyncConflictReport(std::nullopt);
        account->reportClientStatus(ReportStatus::DownloadError_ConflictCaseClash);
        account->reportClientStatus(ReportStatus::UploadError_ServerError);
        resolveDuringRequest = true;
        eventsDuringRequest = {ReportStatus::DownloadError_ConflictCaseClash};
        QVERIFY(QTest::qWaitFor([&database] {
            return database.getLastSentReportTimestamp() > 0;
        }));
        QCOMPARE(pendingAfterResolution.size(), 1);
        QCOMPARE(pendingAfterResolution.first()._status, static_cast<int>(ReportStatus::UploadError_ServerError));
        const auto pending = database.getClientStatusReportingRecords();
        QCOMPARE(pending.size(), 1);
        QCOMPARE(pending.first()._status, static_cast<int>(ReportStatus::DownloadError_ConflictCaseClash));
        QCOMPARE(pending.first()._numOccurences, 1);
    }

    void testEventsDuringRequest()
    {
        const auto database = OCC::ClientStatusReportingDatabase(account.data());
        account->reportClientStatus(ReportStatus::UploadError_ServerError);
        eventsDuringRequest = {ReportStatus::UploadError_ServerError, ReportStatus::UploadError_Virus_Detected};
        QVERIFY(QTest::qWaitFor([&database] {
            return database.getLastSentReportTimestamp() > 0;
        }));
        const auto pending = database.getClientStatusReportingRecords();
        QCOMPARE(pending.size(), 2);
        for (const auto &record : pending) {
            QCOMPARE(record._numOccurences, 1);
        }
        QVERIFY(waitForEmptyQueue(database));
        QCOMPARE(bodyReceivedAndParsed.value(u"virus_detected"_s).toMap().value(u"count"_s).toInt(), 1);
    }

    void cleanup()
    {
        account->setCapabilities({});
        account.reset();
    }
};

QTEST_MAIN(TestClientStatusReporting)
#include "testclientstatusreporting.moc"
