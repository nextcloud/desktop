/*
 * SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "clientstatusreportingcommon.h"
#include "account.h"
#include "clientstatusreportingrecord.h"

#include <QLoggingCategory>

#include <algorithm>
#include <array>

namespace OCC {
Q_LOGGING_CATEGORY(lcClientStatusReportingCommon, "nextcloud.sync.clientstatusreportingcommon", QtInfoMsg)

QByteArray clientStatusstatusStringFromNumber(const ClientStatusReportingStatus status)
{
    Q_ASSERT(static_cast<int>(status) >= 0 && static_cast<int>(status) < static_cast<int>(ClientStatusReportingStatus::Count));
    if (static_cast<int>(status) < 0 || static_cast<int>(status) >= static_cast<int>(ClientStatusReportingStatus::Count)) {
        qCWarning(lcClientStatusReportingCommon) << "Invalid status:" << static_cast<int>(status);
        return {};
    }

    switch (status) {
    case ClientStatusReportingStatus::DownloadError_ConflictCaseClash:
        return QByteArrayLiteral("DownloadError.CONFLICT_CASECLASH");
    case ClientStatusReportingStatus::DownloadError_ConflictInvalidCharacters:
        return QByteArrayLiteral("DownloadError.CONFLICT_INVALID_CHARACTERS");
    case ClientStatusReportingStatus::DownloadError_ServerError:
        return QByteArrayLiteral("DownloadError.SERVER_ERROR");
    case ClientStatusReportingStatus::DownloadError_Virtual_File_Hydration_Failure:
        return QByteArrayLiteral("DownloadError.VIRTUAL_FILE_HYDRATION_FAILURE");
    case ClientStatusReportingStatus::E2EeError_GeneralError:
        return QByteArrayLiteral("E2EeError.General");
    case ClientStatusReportingStatus::UploadError_ServerError:
        return QByteArrayLiteral("UploadError.SERVER_ERROR");
    case ClientStatusReportingStatus::UploadError_Virus_Detected:
        return QByteArrayLiteral("UploadResult.VIRUS_DETECTED");
    case ClientStatusReportingStatus::Count:
        return {};
    };
    return {};
}

namespace ClientStatusReport
{
using namespace Qt::StringLiterals;

constexpr auto statusReportCategoryE2eErrors = "e2ee_errors";
constexpr auto statusReportCategoryProblems = "problems";
constexpr auto statusReportCategorySyncConflicts = "sync_conflicts";
constexpr auto statusReportCategoryVirus = "virus_detected";
constexpr auto serverErrors = std::array{ClientStatusReportingStatus::UploadError_ServerError, ClientStatusReportingStatus::DownloadError_ServerError};

static QByteArray classifyStatus(const ClientStatusReportingStatus status)
{
    Q_ASSERT(static_cast<int>(status) >= 0 && static_cast<int>(status) < static_cast<int>(ClientStatusReportingStatus::Count));
    if (static_cast<int>(status) < 0 || static_cast<int>(status) >= static_cast<int>(ClientStatusReportingStatus::Count)) {
        qCWarning(lcClientStatusReportingCommon) << "Invalid status:" << static_cast<int>(status);
        return {};
    }

    switch (status) {
    case ClientStatusReportingStatus::DownloadError_ConflictCaseClash:
    case ClientStatusReportingStatus::DownloadError_ConflictInvalidCharacters:
        return statusReportCategorySyncConflicts;
    case ClientStatusReportingStatus::DownloadError_ServerError:
    case ClientStatusReportingStatus::DownloadError_Virtual_File_Hydration_Failure:
    case ClientStatusReportingStatus::UploadError_ServerError:
        return statusReportCategoryProblems;
    case ClientStatusReportingStatus::UploadError_Virus_Detected:
        return statusReportCategoryVirus;
    case ClientStatusReportingStatus::E2EeError_GeneralError:
        return statusReportCategoryE2eErrors;
    case ClientStatusReportingStatus::Count:
        return {};
    };
    return {};
}

static bool isResolvedServerError(const ClientStatusReportingRecord &record, quint64 resolvedAt)
{
    const auto status = static_cast<ClientStatusReportingStatus>(record._status);
    return record._lastOccurence < resolvedAt && std::ranges::find(serverErrors, status) != serverErrors.end();
}

bool isSupersededByInventory(const ClientStatusReportingRecord &record, quint64 resolvedAt)
{
    const auto category = classifyStatus(static_cast<ClientStatusReportingStatus>(record._status));
    return category == statusReportCategorySyncConflicts || isResolvedServerError(record, resolvedAt);
}

static QVariantMap unresolvedProblems(QVariantMap problems, quint64 resolvedAt)
{
    for (const auto status : serverErrors) {
        const auto key = QString::fromUtf8(clientStatusstatusStringFromNumber(status));
        if (problems.value(key).toMap().value(u"oldest"_s).toULongLong() < resolvedAt) {
            problems.remove(key);
        }
    }
    return problems;
}

static bool mergeRecords(QVariantMap &report, const QVector<ClientStatusReportingRecord> &records, quint64 resolvedAt, bool useConflictEvents)
{
    auto problems = unresolvedProblems(report.value(statusReportCategoryProblems).toMap(), resolvedAt);
    auto hasNonConflictEvents = false;
    auto totals = QMap<QByteArray, QVariantMap>{};
    for (const auto &record : records) {
        const auto status = static_cast<ClientStatusReportingStatus>(record._status);
        if (isResolvedServerError(record, resolvedAt)) {
            continue;
        }
        const auto category = classifyStatus(status);
        const auto isConflict = category == statusReportCategorySyncConflicts;
        if (category.isEmpty() || (isConflict && !useConflictEvents)) {
            continue;
        }
        hasNonConflictEvents = hasNonConflictEvents || !isConflict;
        if (category == statusReportCategoryProblems) {
            problems[record._name] = QVariantMap{{u"count"_s, record._numOccurences}, {u"oldest"_s, record._lastOccurence}};
            continue;
        }

        auto &total = totals[category];
        total[u"count"_s] = total.value(u"count"_s).toULongLong() + record._numOccurences;
        total[u"oldest"_s] = record._lastOccurence;
    }
    report[statusReportCategoryProblems] = problems;
    for (const auto &[category, total] : totals.asKeyValueRange()) {
        report[category] = total;
    }
    return hasNonConflictEvents;
}

QVariantMap build(const Account &account, const QVariantMap &previousReport, const QVector<ClientStatusReportingRecord> &records)
{
    const auto &inventory = account.syncConflictReport();
    const auto useInventory = account.usesActivityConflictReports();
    const auto useConflictEvents = !useInventory || (!inventory && !previousReport.contains(statusReportCategorySyncConflicts));
    auto report = useInventory ? previousReport : QVariantMap{};
    for (const auto category : {statusReportCategorySyncConflicts, statusReportCategoryVirus, statusReportCategoryE2eErrors}) {
        if (!report.contains(category)) {
            report.insert(category, QVariantMap{});
        }
    }
    const auto hasNonConflictEvents = mergeRecords(report, records, account.serverErrorsResolvedAt(), useConflictEvents);
    const auto hasEvents = useInventory ? hasNonConflictEvents : !records.isEmpty();
    if (!inventory) {
        return hasEvents ? report : QVariantMap{};
    }

    report[statusReportCategorySyncConflicts] = *inventory;
    // Refresh outstanding conflicts before Security Guard expires them. Only clear a known previous report.
    const auto changed = !previousReport.isEmpty() && report != previousReport;
    return hasEvents || !inventory->isEmpty() || changed ? report : QVariantMap{};
}
}
}
