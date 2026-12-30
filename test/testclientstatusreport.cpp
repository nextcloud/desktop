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
        QTest::addColumn<QVariantMap>("cachedProblems");
        QTest::addColumn<bool>("newHydrationError");
        const auto issue = QVariantMap{{u"count"_s, 3}, {u"oldest"_s, firstOccurrence}};
        const auto hydration = eventRecord(ReportStatus::DownloadError_Virtual_File_Hydration_Failure);
        QTest::newRow("preserve cached problems") << QVariantMap{{hydration._name, issue}, {u"Unknown.Error"_s, issue}} << false;
        QTest::newRow("clear cached errors and conflicts without queued events") << QVariantMap{} << false;
        QTest::newRow("new problem while clearing conflicts") << QVariantMap{{u"Unknown.Error"_s, issue}} << true;
    }

    void testServerErrorCleanupPreservesOtherCategories()
    {
        QFETCH(QVariantMap, cachedProblems);
        QFETCH(const bool, newHydrationError);
        const auto client = OCC::Account::create();
        const auto issue = QVariantMap{{u"count"_s, 3}, {u"oldest"_s, firstOccurrence}};
        const auto upload = eventRecord(ReportStatus::UploadError_ServerError);
        const auto download = eventRecord(ReportStatus::DownloadError_ServerError);
        auto previous = QVariantMap{
            {u"sync_conflicts"_s, QVariantMap{}},
            {u"virus_detected"_s, issue},
            {u"e2ee_errors"_s, issue},
        };
        auto expected = previous;
        auto records = QVector<OCC::ClientStatusReportingRecord>{};
        auto problems = cachedProblems;
        problems.insert(upload._name, issue);
        problems.insert(download._name, issue);
        previous[u"problems"_s] = problems;
        if (cachedProblems.isEmpty() || newHydrationError) {
            client->setSyncConflictReport(std::nullopt);
            previous[u"sync_conflicts"_s] = issue;
        } else {
            client->setSyncConflictReport(QVariantMap{});
            records.append(download);
        }
        if (newHydrationError) {
            const auto hydration = eventRecord(ReportStatus::DownloadError_Virtual_File_Hydration_Failure, recovery);
            records.append(hydration);
            cachedProblems[hydration._name] = QVariantMap{{u"count"_s, 1}, {u"oldest"_s, recovery}};
        }
        QVERIFY(OCC::ClientStatusReport::build(*client, previous, {}).isEmpty());

        client->setSyncConflictReport(QVariantMap{}, recovery);
        expected[u"problems"_s] = cachedProblems;
        QCOMPARE(OCC::ClientStatusReport::build(*client, previous, records), expected);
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
        const auto expected = QVariantMap{
            {u"problems"_s, QVariantMap{{upload._name, event}}},
            {u"e2ee_errors"_s, event},
            {u"virus_detected"_s, event},
            {u"sync_conflicts"_s, cachedReport ? conflicts : queued},
        };
        QCOMPARE(report, expected);
    }
};

QTEST_MAIN(TestClientStatusReport)
#include "testclientstatusreport.moc"
