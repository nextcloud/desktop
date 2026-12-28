/*
 * SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "clientstatusreportingnetwork.h"

#include "account.h"
#include "clientstatusreportingdatabase.h"
#include "clientstatusreportingrecord.h"
#include <networkjobs.h>

#include <algorithm>

namespace
{
constexpr auto statusReportCategoryE2eErrors = "e2ee_errors";
constexpr auto statusReportCategoryProblems = "problems";
constexpr auto statusReportCategorySyncConflicts = "sync_conflicts";
constexpr auto statusReportCategoryVirus = "virus_detected";
}

namespace OCC
{
using namespace Qt::StringLiterals;
Q_LOGGING_CATEGORY(lcClientStatusReportingNetwork, "nextcloud.sync.clientstatusreportingnetwork", QtInfoMsg)

ClientStatusReportingNetwork::ClientStatusReportingNetwork(Account *account, const QSharedPointer<ClientStatusReportingDatabase> database, QObject *parent)
    : QObject(parent)
    , _account(account)
    , _database(database)
{
    init();
}

ClientStatusReportingNetwork::~ClientStatusReportingNetwork() = default;

void ClientStatusReportingNetwork::init()
{
    Q_ASSERT(!_isInitialized);
    if (_isInitialized) {
        return;
    }

    _clientStatusReportingSendTimer.setInterval(clientStatusReportingTrySendTimerInterval);
    connect(&_clientStatusReportingSendTimer, &QTimer::timeout, this, &ClientStatusReportingNetwork::sendReportToServer);
    _clientStatusReportingSendTimer.start();

    _isInitialized = true;
}

bool ClientStatusReportingNetwork::isInitialized() const
{
    return _isInitialized;
}

void ClientStatusReportingNetwork::sendReportToServer()
{
    if (!_isInitialized) {
        qCWarning(lcClientStatusReportingNetwork) << "Could not send client status report to server. Status reporting is not initialized";
        return;
    }

    if (_reportJob || !_account) {
        return;
    }

    const auto lastSentReportTime = _database->getLastSentReportTimestamp();
    if (QDateTime::currentDateTimeUtc().toMSecsSinceEpoch() - lastSentReportTime < repordSendIntervalMs) {
        qCDebug(lcClientStatusReportingNetwork) << "Skipped sending client status report because interval is not met";
        return;
    }

    const auto records = _database->getClientStatusReportingRecords();
    const auto report = prepareReport(records);
    if (report.isEmpty()) {
        qCDebug(lcClientStatusReportingNetwork) << "Skipped sending client status report because no records are queued";
        return;
    }

    const auto clientStatusReportingJob = new JsonApiJob(_account->sharedFromThis(), QStringLiteral("ocs/v2.php/apps/security_guard/diagnostics"));
    _reportJob = clientStatusReportingJob;
    clientStatusReportingJob->setBody(QJsonDocument::fromVariant(report));
    clientStatusReportingJob->setVerb(SimpleApiJob::Verb::Put);
    connect(clientStatusReportingJob, &JsonApiJob::jsonReceived, this, [this, report, records](const QJsonDocument &json, int statusCode) {
        const auto isSuccess = statusCode == HttpErrorCodeNone || statusCode == HttpErrorCodeSuccess || statusCode == HttpErrorCodeSuccessCreated
            || statusCode == HttpErrorCodeSuccessNoContent;
        if (isSuccess) {
            const auto metaFromJson = json.object().value(QStringLiteral("ocs")).toObject().value(QStringLiteral("meta")).toObject();
            const auto codeFromJson = metaFromJson.value(QStringLiteral("statuscode")).toInt();
            if (codeFromJson == HttpErrorCodeSuccess || codeFromJson == HttpErrorCodeSuccessCreated || codeFromJson == HttpErrorCodeSuccessNoContent) {
                reportToServerSentSuccessfully(report, records);
                return;
            }
            qCWarning(lcClientStatusReportingNetwork) << "Received error when sending client status report statusCode:" << statusCode << "codeFromJson:" << codeFromJson;
        }
    });
    clientStatusReportingJob->start();
}

void ClientStatusReportingNetwork::reportToServerSentSuccessfully(const QVariantMap &report, const QVector<ClientStatusReportingRecord> &records)
{
    qCInfo(lcClientStatusReportingNetwork) << "Succesfully sent client status report";
    if (!records.isEmpty()) {
        const auto result = _database->acknowledgeRecords(records);
        if (!result) {
            qCWarning(lcClientStatusReportingNetwork) << "Could not acknowledge reported events:" << result.error();
        }
    }
    _database->setLastSentReport(report);
    _database->setLastSentReportTimestamp(QDateTime::currentDateTimeUtc().toMSecsSinceEpoch());
}

QVariantMap ClientStatusReportingNetwork::prepareReport(const QVector<ClientStatusReportingRecord> &records) const
{
    const auto previousReport = _database->lastSentReport();
    const auto &conflictReport = _account->syncConflictReport();
    const auto resolvedAt = _account->serverErrorsResolvedAt();
    const auto clearResolvedServerErrors = [resolvedAt](QVariantMap &report) {
        auto problems = report.value(statusReportCategoryProblems).toMap();
        for (const auto status : {ClientStatusReportingStatus::UploadError_ServerError, ClientStatusReportingStatus::DownloadError_ServerError}) {
            const auto key = QString::fromUtf8(clientStatusstatusStringFromNumber(status));
            if (problems.value(key).toMap().value(u"oldest"_s).toULongLong() < resolvedAt) {
                problems.remove(key);
            }
        }
        report[statusReportCategoryProblems] = problems;
    };
    const auto hasOtherRecords = std::ranges::any_of(records, [resolvedAt](const auto &record) {
        return !isResolvedServerError(record, resolvedAt)
            && classifyStatus(static_cast<ClientStatusReportingStatus>(record._status)) != statusReportCategorySyncConflicts;
    });
    const auto inventoryOnly = records.isEmpty() || (_account->usesActivityConflictReports() && !hasOtherRecords);
    if (inventoryOnly && (!conflictReport || (previousReport.isEmpty() && conflictReport->isEmpty()))) {
        return {};
    }

    auto report = _account->usesActivityConflictReports() ? previousReport : QVariantMap{};
    for (const auto category : {statusReportCategorySyncConflicts, statusReportCategoryProblems, statusReportCategoryVirus, statusReportCategoryE2eErrors}) {
        if (!report.contains(category)) {
            report.insert(category, QVariantMap{});
        }
    }

    mergeRecords(report, records, resolvedAt);
    if (conflictReport) {
        report[statusReportCategorySyncConflicts] = *conflictReport;
    } else if (_account->usesActivityConflictReports() && previousReport.contains(statusReportCategorySyncConflicts)) {
        // An incomplete inventory must not clear the last reported conflicts.
        report[statusReportCategorySyncConflicts] = previousReport.value(statusReportCategorySyncConflicts);
    }
    clearResolvedServerErrors(report);
    // Refresh outstanding conflicts before Security Guard expires the report.
    if (inventoryOnly && conflictReport->isEmpty() && report == previousReport) {
        return {};
    }
    return report;
}

bool ClientStatusReportingNetwork::isResolvedServerError(const ClientStatusReportingRecord &record, quint64 resolvedAt)
{
    const auto status = static_cast<ClientStatusReportingStatus>(record._status);
    const auto serverError = status == ClientStatusReportingStatus::UploadError_ServerError || status == ClientStatusReportingStatus::DownloadError_ServerError;
    return serverError && record._lastOccurence < resolvedAt;
}

void ClientStatusReportingNetwork::mergeRecords(QVariantMap &report, const QVector<ClientStatusReportingRecord> &records, quint64 resolvedAt)
{
    auto problems = report.value(statusReportCategoryProblems).toMap();
    auto totals = QMap<QByteArray, QVariantMap>{};
    for (const auto &record : records) {
        if (isResolvedServerError(record, resolvedAt)) {
            continue;
        }
        const auto category = classifyStatus(static_cast<ClientStatusReportingStatus>(record._status));
        if (category.isEmpty()) {
            qCWarning(lcClientStatusReportingNetwork) << "Could not classify status:" << record._status;
            continue;
        }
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
}

QByteArray ClientStatusReportingNetwork::classifyStatus(const ClientStatusReportingStatus status)
{
    Q_ASSERT(static_cast<int>(status) >= 0 && static_cast<int>(status) < static_cast<int>(ClientStatusReportingStatus::Count));
    if (static_cast<int>(status) < 0 || static_cast<int>(status) >= static_cast<int>(ClientStatusReportingStatus::Count)) {
        qCWarning(lcClientStatusReportingNetwork) << "Invalid status:" << static_cast<int>(status);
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

int ClientStatusReportingNetwork::clientStatusReportingTrySendTimerInterval = 1000 * 60 * 2; // check if the time has come, every 2 minutes
quint64 ClientStatusReportingNetwork::repordSendIntervalMs = 24 * 60 * 60 * 1000; // once every 24 hours
}
