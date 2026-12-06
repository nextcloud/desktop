/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "queueddavmutationjob.h"

#include "account.h"
#include "common/syncjournalfilerecord.h"
#include "configfile.h"

#include <QCryptographicHash>
#include <QDir>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QRegularExpression>
#include <QSettings>
#include <QUrlQuery>
#include <QUuid>

using namespace Qt::StringLiterals;

namespace OCC
{
namespace
{

constexpr auto queueHeader = "X-NC-Operation-Queue";
constexpr auto queueVersion = "1";
constexpr auto replayHeader = "X-NC-Operation-Replay";
constexpr auto replayMethod = "NC-FILE-OP-REPLAY";
constexpr auto modeHeader = "X-NC-Operation-Mode";
constexpr auto requestIdHeader = "X-NC-Operation-Request-Id";
constexpr auto fileIdHeader = "X-NC-Operation-File-Id";
constexpr auto requestTimeout = 10000;
constexpr auto pollInterval = 1000;
constexpr auto maxModeResponseLength = 1024;
constexpr auto acceptedStatus = 202;
constexpr auto finalDavCreationStatus = 201;
constexpr auto finalDavNoContentStatus = 204;
constexpr auto finalDavMultiStatus = 207;
constexpr auto jsonSuccessStatus = 200;
constexpr auto clientErrorStatus = 400;
constexpr auto notFoundStatus = 404;
constexpr auto methodNotAllowedStatus = 405;
constexpr auto requestTimeoutStatus = 408;
constexpr auto conflictStatus = 409;
constexpr auto tooManyRequestsStatus = 429;
constexpr auto serverErrorStatus = 500;
constexpr auto notImplementedStatus = 501;
constexpr auto rediscoveredPrefix = "rediscovered:";
constexpr auto batchEndpoint = "/ocs/v2.php/apps/files/api/v1/operation-batches";
bool desktopEnabled = false;

QString settingsPath()
{
    return QDir(ConfigFile().configPath()).filePath(u"pending-dav-operations.ini"_s);
}

QString mutationKey(const AccountPtr &account, const QByteArray &verb, const QString &path, const QNetworkRequest &request, const QByteArray &fileId)
{
    const auto key = QJsonArray{account->url().toString(QUrl::FullyEncoded),
                                account->davUser(),
                                QString::fromLatin1(verb),
                                path,
                                QString::fromLatin1(request.rawHeader("Destination")),
                                QString::fromLatin1(request.rawHeader("Overwrite")),
                                QString::fromLatin1(fileId)};
    return QString::fromLatin1(QCryptographicHash::hash(QJsonDocument(key).toJson(QJsonDocument::Compact), QCryptographicHash::Sha256).toHex());
}

QByteArray numericFileId(const QByteArray &fileId)
{
    auto record = SyncJournalFileRecord();
    record._fileId = fileId;
    bool parsed = false;
    const auto id = record.numericFileId().toLongLong(&parsed);
    return parsed && id > 0 ? QByteArray::number(id) : QByteArray();
}

bool validHexId(const QString &id)
{
    static const auto expression = QRegularExpression(u"\\A[0-9a-f]{32}\\z"_s);
    return expression.match(id).hasMatch();
}

int effectivePort(const QUrl &url)
{
    return url.port(url.scheme() == u"https" ? 443 : 80);
}

} // namespace

QueuedDavMutationJob::QueuedDavMutationJob(const AccountPtr &account,
                                           const QByteArray &verb,
                                           const QString &path,
                                           const QNetworkRequest &mutation,
                                           const QByteArray &fileId,
                                           QObject *parent,
                                           std::chrono::milliseconds confirmationTimeout)
    : AbstractNetworkJob(account, path, parent)
    , _verb(verb)
    , _mutation(mutation)
    , _fileId(numericFileId(fileId))
    , _settingsKey(mutationKey(account, verb, path, mutation, fileId))
    , _confirmationTimeout(confirmationTimeout)
{
    setFollowRedirects(false);
    _pollTimer.setSingleShot(true);
    connect(&_pollTimer, &QTimer::timeout, this, &QueuedDavMutationJob::poll);
}

bool QueuedDavMutationJob::enabled()
{
    return desktopEnabled;
}

void QueuedDavMutationJob::enableInDesktopApplication()
{
#ifdef Q_OS_WIN
    desktopEnabled = true;
#endif
}

void QueuedDavMutationJob::start()
{
    setTimeout(requestTimeout);

    const auto settings = QSettings(settingsPath(), QSettings::IniFormat);
    _submissionId = settings.value(_settingsKey).toByteArray();
    if (_submissionId.startsWith(rediscoveredPrefix)) {
        _rediscovered = true;
        _submissionId.remove(0, QByteArray(rediscoveredPrefix).size());
    }
    if (!_submissionId.isEmpty()) {
        const auto storedId = QUuid::fromString(QString::fromLatin1(_submissionId));
        if (storedId.isNull() || storedId.toByteArray(QUuid::WithoutBraces) != _submissionId) {
            QTimer::singleShot(0, this, [this] {
                if (!_cancelled) {
                    complete(Outcome::Unconfirmed);
                    deleteLater();
                }
            });
            return;
        }
        _recoveredSubmission = true;
        _waitTime.start();
        poll();
        return;
    }

    // A DAV source without a stable file identity cannot be associated with a later sync run.
    if (_fileId.isEmpty()) {
        QTimer::singleShot(0, this, [this] {
            if (!_cancelled) {
                complete(Outcome::UseLegacy);
                deleteLater();
            }
        });
        return;
    }

    discover();
    AbstractNetworkJob::start();
}

void QueuedDavMutationJob::discover()
{
    _phase = Phase::Discovery;
    auto request = QNetworkRequest();
    request.setRawHeader(queueHeader, queueVersion);
    sendRequest("OPTIONS", makeDavUrl(path()), request);
}

void QueuedDavMutationJob::cancel()
{
    _cancelled = true;
    _pollTimer.stop();
    if (reply() && reply()->isRunning()) {
        reply()->abort();
    } else {
        deleteLater();
    }
}

QString QueuedDavMutationJob::operationError() const
{
    return _operationError;
}

bool QueuedDavMutationJob::confirmJournalCommit(bool committed)
{
    if (_needRediscoveryAck) {
        if (!committed) {
            return false;
        }
        auto settings = QSettings(settingsPath(), QSettings::IniFormat);
        const auto stored = settings.value(_settingsKey).toByteArray();
        if (stored != _submissionId && stored != QByteArray(rediscoveredPrefix).append(_submissionId)) {
            return false;
        }
        // A missing receipt may still belong to an in-flight request. A completed
        // move whose source reappeared is final: any newly discovered move is a
        // distinct intent. Both must pass the server's guarded replay checks.
        const auto nextId = _phase == Phase::VerifyRecoveredSource ? QUuid::createUuid().toByteArray(QUuid::WithoutBraces) : _submissionId;
        settings.setValue(_settingsKey, QByteArray(rediscoveredPrefix).append(nextId));
        settings.sync();
        _needRediscoveryAck = false;
        return settings.status() == QSettings::NoError;
    }
    if (_needSuccessAck) {
        if (!committed) {
            return false;
        }
        clearSubmissionId();
        _needSuccessAck = false;
    }
    return true;
}

bool QueuedDavMutationJob::automaticRetriesEnabled() const
{
    // A closed connection after submission is ambiguous. Recovery uses the read-only request lookup.
    return _phase != Phase::Submit;
}

void QueuedDavMutationJob::submit()
{
    _phase = Phase::Submit;
    if (_submissionId.isEmpty()) {
        _submissionId = QUuid::createUuid().toByteArray(QUuid::WithoutBraces);
    }
    _rediscovered = false;
    auto settings = QSettings(settingsPath(), QSettings::IniFormat);
    settings.setValue(_settingsKey, _submissionId);
    settings.sync();
    if (settings.status() != QSettings::NoError) {
        _operationError = tr("Could not save the pending server operation.");
        complete(Outcome::Failed);
        deleteLater();
        return;
    }

    _waitTime.start();
    _mutation.setRawHeader(queueHeader, queueVersion);
    _mutation.setRawHeader("Prefer", "respond-async");
    if (_verb == "MOVE" && !_mutation.hasRawHeader("Overwrite")) {
        // A conflicting destination may have appeared since sync discovery.
        _mutation.setRawHeader("Overwrite", "F");
    }
    _mutation.setRawHeader(requestIdHeader, _submissionId);
    _mutation.setRawHeader(fileIdHeader, _fileId);
    if (_recoveredSubmission) {
        _mutation.setRawHeader(replayHeader, _verb);
    }
    sendRequest(_recoveredSubmission ? QByteArray(replayMethod) : _verb, makeDavUrl(path()), _mutation);
}

void QueuedDavMutationJob::poll()
{
    _phase = Phase::Poll;
    auto request = QNetworkRequest();
    request.setRawHeader("OCS-APIRequest", "true");
    request.setRawHeader("Accept", "application/json");

    const auto lookupUrl = makeAccountUrl(QString::fromLatin1(batchEndpoint) + u"/request/"_s + QString::fromLatin1(_submissionId));
    auto url = _statusUrl.isEmpty() ? lookupUrl : _statusUrl;
    // AccessManager normalizes Accept, so request the JSON representation explicitly.
    QUrlQuery query;
    query.addQueryItem(u"format"_s, u"json"_s);
    url.setQuery(query);
    sendRequest("GET", url, request);
}

void QueuedDavMutationJob::verifyRecoveredSource()
{
    _phase = Phase::VerifyRecoveredSource;
    sendRequest("HEAD", makeDavUrl(path()), QNetworkRequest());
}

bool QueuedDavMutationJob::retryPoll()
{
    if (_waitTime.durationElapsed() >= _confirmationTimeout) {
        return complete(Outcome::Unconfirmed);
    }
    _pollTimer.start(pollInterval);
    return false;
}

bool QueuedDavMutationJob::complete(Outcome outcome)
{
    if (outcome == Outcome::Rediscover) {
        _needRediscoveryAck = true;
    } else if (outcome == Outcome::Succeeded) {
        // The propagator confirms its journal update before removing this receipt.
        _needSuccessAck = true;
    } else if (!_submissionId.isEmpty() && outcome != Outcome::Unconfirmed) {
        clearSubmissionId();
    }
    if (outcome == Outcome::Unconfirmed || outcome == Outcome::Rediscover) {
        _operationError = tr("Could not confirm the result of the pending server operation.");
    }
    Q_EMIT completed(outcome);
    return true;
}

void QueuedDavMutationJob::clearSubmissionId()
{
    auto settings = QSettings(settingsPath(), QSettings::IniFormat);
    const auto stored = settings.value(_settingsKey).toByteArray();
    if (stored == _submissionId || stored == QByteArray(rediscoveredPrefix).append(_submissionId)) {
        settings.remove(_settingsKey);
        settings.sync();
    }
}

QUrl QueuedDavMutationJob::validateStatusLocation(const QByteArray &location) const
{
    if (location.isEmpty()) {
        return {};
    }
    const auto url = reply()->url().resolved(QUrl::fromEncoded(location, QUrl::StrictMode));
    const auto base = makeAccountUrl(QString::fromLatin1(batchEndpoint) + u'/');
    const auto basePath = base.path();
    if (!url.isValid() || url.scheme() != base.scheme() || url.host() != base.host() || effectivePort(url) != effectivePort(base) || !url.userInfo().isEmpty()
        || url.hasQuery() || url.hasFragment() || !url.path().startsWith(basePath) || !validHexId(url.path().sliced(basePath.size()))) {
        return {};
    }
    return url;
}

bool QueuedDavMutationJob::finished()
{
    if (_cancelled) {
        return true;
    }
    const auto httpStatus = reply()->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();

    if (_phase == Phase::Discovery) {
        if (reply()->error() == QNetworkReply::NoError && reply()->rawHeader(queueHeader) == queueVersion && reply()->rawHeader(modeHeader) == "server"
            && (!_recoveredSubmission || reply()->rawHeader(replayHeader) == replayMethod)) {
            QTimer::singleShot(0, this, [this] {
                if (!_cancelled) {
                    submit();
                }
            });
            return false;
        }
        if (_recoveredSubmission) {
            return complete(Outcome::Unconfirmed);
        }
        if ((httpStatus < jsonSuccessStatus || httpStatus >= 300) && httpStatus != methodNotAllowedStatus && httpStatus != notImplementedStatus) {
            _operationError = tr("Could not determine how the server runs file operations.");
            return complete(Outcome::Failed);
        }
        return complete(Outcome::UseLegacy);
    }

    if (_phase == Phase::Submit) {
        if (_recoveredSubmission && httpStatus >= clientErrorStatus && httpStatus < serverErrorStatus) {
            // A proxy or a downgraded server may reject the replay method. Never issue legacy DAV here.
            return complete(Outcome::Unconfirmed);
        }
        if (httpStatus == conflictStatus
            && QJsonDocument::fromJson(reply()->peek(maxModeResponseLength)).object().value(u"code"_s).toString() == u"operation_mode_changed") {
            // The server changed mode after discovery and declined this request before writing anything.
            return complete(Outcome::UseLegacy);
        }
        if (!_recoveredSubmission && httpStatus == finalDavMultiStatus) {
            // A synchronous DAV handler may have changed only some descendants. Let
            // sync rediscover the affected paths before deciding what still needs work.
            return complete(Outcome::Rediscover);
        }
        if (!_recoveredSubmission
            && (httpStatus == finalDavCreationStatus || httpStatus == finalDavNoContentStatus
                || (httpStatus >= clientErrorStatus && httpStatus < serverErrorStatus && httpStatus != requestTimeoutStatus
                    && httpStatus != tooManyRequestsStatus))) {
            return complete(Outcome::SynchronousResult);
        }
        if (httpStatus == acceptedStatus) {
            _statusUrl = validateStatusLocation(reply()->rawHeader("Location"));
        }
        return retryPoll();
    }

    if (_phase == Phase::VerifyRecoveredSource) {
        if (httpStatus == notFoundStatus) {
            return complete(Outcome::Succeeded);
        }
        if (httpStatus == jsonSuccessStatus) {
            if (_verb == "MOVE") {
                return complete(Outcome::Rediscover);
            }
            _operationError = tr("The source has reappeared since the previous server operation completed.");
            return complete(Outcome::Failed);
        }
        return retryPoll();
    }

    if (httpStatus == notFoundStatus) {
        const auto data = QJsonDocument::fromJson(reply()->peek(maxModeResponseLength)).object().value(u"ocs"_s).toObject().value(u"data"_s).toObject();
        if (data.value(u"code"_s).toString() == u"operation_batch_not_found") {
            if (!_statusUrl.isEmpty()) {
                // A stale Location does not prove that the request index is empty.
                _statusUrl.clear();
                return retryPoll();
            }
            if (_rediscovered) {
                // Fresh sync discovery selected the same object and action. Reuse its UUID.
                QTimer::singleShot(0, this, [this] {
                    if (!_cancelled) {
                        discover();
                    }
                });
                return false;
            }
            if (_recoveredSubmission || _waitTime.durationElapsed() >= _confirmationTimeout) {
                return complete(Outcome::Rediscover);
            }
        }
    }
    if (httpStatus != jsonSuccessStatus || reply()->error() != QNetworkReply::NoError) {
        return retryPoll();
    }

    const auto envelope = QJsonDocument::fromJson(reply()->readAll()).object().value(u"ocs"_s).toObject();
    const auto batch = envelope.value(u"data"_s).toObject();
    const auto entries = batch.value(u"entries"_s).toArray();
    if (envelope.value(u"meta"_s).toObject().value(u"status"_s).toString() != u"ok" || !validHexId(batch.value(u"id"_s).toString()) || entries.size() != 1
        || (!_statusUrl.isEmpty() && !_statusUrl.path().endsWith(u"/"_s + batch.value(u"id"_s).toString()))) {
        return retryPoll();
    }
    const auto entry = entries.first().toObject();
    const auto state = entry.value(u"status"_s).toString();
    if (state == u"succeeded") {
        // A sync may have reconciled a completed operation without reading this receipt.
        // If a later change at the same path reuses the key, only confirm an effect still present.
        if (_recoveredSubmission && (_verb == "MOVE" || _verb == "DELETE")) {
            QTimer::singleShot(0, this, [this] {
                if (!_cancelled) {
                    verifyRecoveredSource();
                }
            });
            return false;
        }
        return complete(Outcome::Succeeded);
    }
    if (state == u"failed" || state == u"conflict" || state == u"skipped") {
        const auto detail = entry.value(u"error"_s).toString();
        if (detail.isEmpty()) {
            _operationError = tr("The server could not complete the operation.");
        } else {
            //: %1 is the error code returned with the server's final operation result.
            _operationError = tr("The server could not complete the operation (%1).").arg(detail);
        }
        return complete(Outcome::Failed);
    }
    if (state == u"queued" || state == u"running") {
        // The worker is still authoritative, even when a large operation runs for hours.
        _waitTime.restart();
    }
    if (state == u"uncertain") {
        return complete(Outcome::Unconfirmed);
    }
    return retryPoll();
}

} // namespace OCC
