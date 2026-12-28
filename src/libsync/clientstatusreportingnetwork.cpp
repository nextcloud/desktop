/*
 * SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "clientstatusreportingnetwork.h"

#include "account.h"
#include "clientstatusreportingdatabase.h"
#include "clientstatusreportingrecord.h"
#include <algorithm>
#include <networkjobs.h>
#include <utility>

namespace OCC
{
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

    if (_account) {
        connect(_account, &Account::syncConflictInventoryReady, this, &ClientStatusReportingNetwork::discardSupersededEvents);
        if (_account->syncConflictReport()) {
            discardSupersededEvents();
        }
    }

    _clientStatusReportingSendTimer.setInterval(clientStatusReportingTrySendTimerInterval);
    connect(&_clientStatusReportingSendTimer, &QTimer::timeout, this, &ClientStatusReportingNetwork::sendReportToServer);
    _clientStatusReportingSendTimer.start();

    _isInitialized = true;
}

void ClientStatusReportingNetwork::discardSupersededEvents()
{
    auto obsolete = _database->getClientStatusReportingRecords();
    obsolete.removeIf([resolvedAt = _account->serverErrorsResolvedAt()](const auto &record) {
        return !ClientStatusReport::isSupersededByInventory(record, resolvedAt);
    });
    if (obsolete.isEmpty()) {
        return;
    }
    const auto result = _database->acknowledgeRecords(obsolete);
    if (!result) {
        qCWarning(lcClientStatusReportingNetwork) << "Could not discard superseded events:" << result.error();
        return;
    }
    // A late acknowledgement must leave subsequent occurrences of the same event queued.
    _inFlightRecords.removeIf([&obsolete](const auto &record) {
        return std::ranges::find(obsolete, record._name, &ClientStatusReportingRecord::_name) != obsolete.end();
    });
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
    const auto report = ClientStatusReport::build(*_account, _database->lastSentReport(), records);
    if (report.isEmpty()) {
        qCDebug(lcClientStatusReportingNetwork) << "Skipped sending client status report because no records are queued";
        return;
    }

    const auto clientStatusReportingJob = new JsonApiJob(_account->sharedFromThis(), QStringLiteral("ocs/v2.php/apps/security_guard/diagnostics"));
    _reportJob = clientStatusReportingJob;
    _inFlightRecords = records;
    clientStatusReportingJob->setBody(QJsonDocument::fromVariant(report));
    clientStatusReportingJob->setVerb(SimpleApiJob::Verb::Put);
    connect(clientStatusReportingJob, &JsonApiJob::jsonReceived, this, [this, report](const QJsonDocument &json, int statusCode) {
        const auto isSuccess = statusCode == HttpErrorCodeNone || statusCode == HttpErrorCodeSuccess || statusCode == HttpErrorCodeSuccessCreated
            || statusCode == HttpErrorCodeSuccessNoContent;
        if (isSuccess) {
            const auto metaFromJson = json.object().value(QStringLiteral("ocs")).toObject().value(QStringLiteral("meta")).toObject();
            const auto codeFromJson = metaFromJson.value(QStringLiteral("statuscode")).toInt();
            if (codeFromJson == HttpErrorCodeSuccess || codeFromJson == HttpErrorCodeSuccessCreated || codeFromJson == HttpErrorCodeSuccessNoContent) {
                reportToServerSentSuccessfully(report, std::exchange(_inFlightRecords, {}));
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

int ClientStatusReportingNetwork::clientStatusReportingTrySendTimerInterval = 1000 * 60 * 2; // check if the time has come, every 2 minutes
quint64 ClientStatusReportingNetwork::repordSendIntervalMs = 24 * 60 * 60 * 1000; // once every 24 hours
}
