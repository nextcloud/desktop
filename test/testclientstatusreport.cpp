/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "account.h"
#include "clientstatusreportingcommon.h"
#include "clientstatusreportingrecord.h"

#include <QTest>

using namespace Qt::StringLiterals;

class TestClientStatusReport : public QObject
{
    Q_OBJECT

    using ReportStatus = OCC::ClientStatusReportingStatus;
    static constexpr quint64 firstOccurrence = 10;
    static constexpr quint64 recovery = firstOccurrence + 1;

    static OCC::ClientStatusReportingRecord eventRecord(ReportStatus status, quint64 timestamp = firstOccurrence)
    {
        return {OCC::clientStatusstatusStringFromNumber(status), static_cast<int>(status), 1, timestamp};
    }

private Q_SLOTS:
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

    void testServerErrorCleanupPreservesOtherCategories_data()
    {
        QTest::addColumn<bool>("keepOtherProblems");
        QTest::newRow("preserve other problems") << true;
        QTest::newRow("empty problems category") << false;
    }

    void testServerErrorCleanupPreservesOtherCategories()
    {
        QFETCH(const bool, keepOtherProblems);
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
        QFETCH(const bool, cachedReport);
        QFETCH(const bool, queuedConflicts);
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

    void testCleanupWithNewProblem() const
    {
        const auto client = OCC::Account::create();
        const auto issue = QVariantMap{{u"count"_s, 1}, {u"oldest"_s, firstOccurrence}};
        const auto upload = eventRecord(ReportStatus::UploadError_ServerError);
        const auto hydration = eventRecord(ReportStatus::DownloadError_Virtual_File_Hydration_Failure, recovery);
        const auto previous = QVariantMap{
            {u"sync_conflicts"_s, issue},
            {u"virus_detected"_s, issue},
            {u"e2ee_errors"_s, issue},
            {u"problems"_s, QVariantMap{{upload._name, issue}, {u"Unknown.Error"_s, issue}}},
        };
        client->setSyncConflictReport(QVariantMap{});
        client->setServerErrorsResolvedAt(recovery);
        const auto report = OCC::ClientStatusReport::build(*client, previous, {hydration});
        const auto problems = report.value(u"problems"_s).toMap();
        QVERIFY(problems.contains(hydration._name));
        QVERIFY(!problems.contains(upload._name));
        QVERIFY(report.value(u"sync_conflicts"_s).toMap().isEmpty());
        QCOMPARE(problems.value(u"Unknown.Error"_s).toMap(), issue);
        QCOMPARE(report.value(u"virus_detected"_s).toMap(), issue);
        QCOMPARE(report.value(u"e2ee_errors"_s).toMap(), issue);
    }
};

QTEST_MAIN(TestClientStatusReport)
#include "testclientstatusreport.moc"
