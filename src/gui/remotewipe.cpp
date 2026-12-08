/*
 * SPDX-FileCopyrightText: 2019 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "remotewipe.h"
#include "folderman.h"

#include "creds/webflowcredentials.h"
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QNetworkRequest>
#ifdef BUILD_FILE_PROVIDER_MODULE
#include "macOS/fileprovider.h"
#endif
#include <QPointer>

namespace OCC {

using namespace std::chrono_literals;
using namespace Qt::StringLiterals;

namespace
{
constexpr auto cleanupTimeout = 30s;
constexpr auto retryDelay = 5s;
constexpr auto maxAttempts = 3;
}

Q_LOGGING_CATEGORY(lcRemoteWipe, "nextcloud.gui.remotewipe", QtInfoMsg)

RemoteWipe::RemoteWipe(AccountPtr account, QObject *parent)
    : QObject(parent),
      _account(account),
      _appPassword(QString()),
      _networkManager{new QNetworkAccessManager{this}}
{
    _retryTimer.setSingleShot(true);
    _retryTimer.setInterval(retryDelay);
    connect(&_retryTimer, &QTimer::timeout, this, [this] {
        _wiping = false;
        const auto state = AccountManager::instance()->accountState(_account);
        if (awaitingAuthentication(state.data())) {
            startCheckJobWithAppPassword(_appPassword);
        } else {
            _appPassword.clear();
            _attempt = 0;
        }
    });
    _cleanupTimer.setSingleShot(true);
    connect(&_cleanupTimer, &QTimer::timeout, this, [this] {
        qCWarning(lcRemoteWipe) << "Credential cleanup timed out";
        cleanupFailed();
    });

    if (FolderMan::instance()) {
        qCDebug(lcRemoteWipe) << "FolderMan instance is present, a remote wipe will clean up local data first";
        _canWipeLocalFiles = true;
        QObject::connect(this, &RemoteWipe::authorized, FolderMan::instance(),
                         &FolderMan::slotWipeFolderForAccount);
        QObject::connect(FolderMan::instance(), &FolderMan::wipeDone, this,
                         &RemoteWipe::slotWipeDone);
    }

    QObject::connect(_account.data(), &Account::appPasswordRetrieved, this,
                     &RemoteWipe::startCheckJobWithAppPassword);
}

void RemoteWipe::startCheckJobWithAppPassword(QString pwd)
{
    if (_networkReplyCheck || _wiping || _account->remoteWipeCleanupComplete()) {
        return;
    }
    if (pwd.isEmpty()) {
        qCDebug(lcRemoteWipe) << "not checking remote wipe status: app password is empty";
        return;
    }

    _appPassword = pwd;
    _networkReplyCheck = postToken(u"/index.php/core/wipe/check"_s);
    QObject::connect(_networkReplyCheck, &QNetworkReply::finished, this,
                     &RemoteWipe::slotCheckJob);
}

QNetworkReply *RemoteWipe::postToken(const QString &path)
{
    auto request = QNetworkRequest(Utility::concatUrlPath(_account->url(), path));
    request.setHeader(QNetworkRequest::ContentTypeHeader, u"application/x-www-form-urlencoded"_s);
    request.setSslConfiguration(_account->getOrCreateSslConfig());
    request.setTransferTimeout();
    connect(_networkManager, &QNetworkAccessManager::sslErrors, _account.data(), &Account::slotHandleSslErrors, Qt::UniqueConnection);
    return _networkManager->post(request, "token="_ba + QUrl::toPercentEncoding(_appPassword));
}

void RemoteWipe::slotCheckJob()
{
    const auto status = _networkReplyCheck->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
    const auto result = QJsonDocument::fromJson(_networkReplyCheck->readAll()).object().value("wipe"_L1);
    const auto valid = _networkReplyCheck->error() == QNetworkReply::NoError && status == 200 && result.isBool();
    if (!valid && status != 404) {
        qCWarning(lcRemoteWipe) << "Remote wipe check failed" << status << _networkReplyCheck->error();
    }
    const auto wipe = valid && result.toBool();
    _networkReplyCheck->deleteLater();
    _networkReplyCheck = nullptr;
    const auto state = AccountManager::instance()->accountState(_account);
    if (!wipe || !awaitingAuthentication(state.data())) {
        if (wipe) {
            qCWarning(lcRemoteWipe) << "Ignoring stale authorization after account state changed";
        }
        _appPassword.clear();
        _attempt = 0;
        if (state && !wipe) {
            state->handleInvalidCredentials();
        }
        return;
    }

    _wiping = true;
    ++_attempt;
    ++_generation;
    qCInfo(lcRemoteWipe) << "Starting remote wipe for" << _account->displayName();
    if (_canWipeLocalFiles) {
        Q_EMIT authorized(state.data());
    } else {
        slotWipeDone(state.data(), true);
    }
}

void RemoteWipe::slotWipeDone(AccountState *state, bool dataWiped)
{
    if (!_wiping || _retryTimer.isActive() || !state || state->account() != _account || _cleanupTimer.isActive()) {
        return;
    }
    if (!dataWiped) {
        qCWarning(lcRemoteWipe) << "Sync folder cleanup incomplete";
        cleanupFailed();
        return;
    }
    if (auto *credentials = qobject_cast<WebFlowCredentials *>(_account->credentials())) {
        _cleanupTimer.start(cleanupTimeout);
        credentials->wipeSensitiveData([self = QPointer<RemoteWipe>(this), generation = _generation](bool ok) {
            if (self && self->_cleanupTimer.isActive() && self->_generation == generation) {
                self->_cleanupTimer.stop();
                self->finishCleanup(ok);
            }
        });
    } else {
        finishCleanup(true);
    }
}

bool RemoteWipe::awaitingAuthentication(const AccountState *state)
{
    return state && (state->isSignedOut() || state->state() == AccountState::AskingCredentials);
}

bool RemoteWipe::wipeFileProvider(AccountState *state)
{
#ifdef BUILD_FILE_PROVIDER_MODULE
    if (!state->account()->fileProviderDomainIdentifier().isEmpty()) {
        const auto provider = Mac::FileProvider::instance();
        return provider && provider->domainManager() && provider->service() && provider->domainManager()->wipeDomainForAccount(state);
    }
#else
    Q_UNUSED(state)
#endif
    return true;
}

void RemoteWipe::finishCleanup(bool credentialsRemoved)
{
    auto *manager = AccountManager::instance();
    const auto state = manager->accountState(_account);
    if (!credentialsRemoved || !awaitingAuthentication(state.data()) || !_wipeFileProvider(state.data())) {
        qCWarning(lcRemoteWipe) << "Remote wipe incomplete, withholding acknowledgement. Credentials removed" << credentialsRemoved;
        cleanupFailed();
        return;
    }
    if (manager->accountState(_account) != state || !awaitingAuthentication(state.data())) {
        cleanupFailed();
        return;
    }
    _account->markRemoteWipeCleanupComplete();
    manager->deleteAccount(state.data());
    manager->save();
    if (manager->accountState(_account)) {
        qCWarning(lcRemoteWipe) << "Account removal failed, withholding acknowledgement";
        _appPassword.clear();
        _wiping = false;
        return;
    }
    // The acknowledgement must outlive the account state being removed.
    setParent(manager);
    connect(this, &RemoteWipe::acknowledgementFinished, this, &QObject::deleteLater);
    notifyServerSuccess();
}

void RemoteWipe::cleanupFailed()
{
    if (_attempt >= maxAttempts) {
        _appPassword.clear();
        _wiping = false;
        _attempt = 0;
        qCWarning(lcRemoteWipe) << "Remote wipe retry limit reached";
        return;
    }
    qCInfo(lcRemoteWipe) << "Will recheck authorization before retrying remote wipe";
    _retryTimer.start();
}

void RemoteWipe::notifyServerSuccess()
{
    qCInfo(lcRemoteWipe) << "Requesting server acknowledgement of local wipe for" << _account->displayName();
    _networkReplySuccess = postToken(u"/index.php/core/wipe/success"_s);
    _appPassword.clear();
    QObject::connect(_networkReplySuccess, &QNetworkReply::finished, this,
                        &RemoteWipe::slotNotifyServerSuccessFinished);
}

void RemoteWipe::slotNotifyServerSuccessFinished()
{
    const auto status = _networkReplySuccess->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
    const auto response = QJsonDocument::fromJson(_networkReplySuccess->readAll());
    const auto accepted = _networkReplySuccess->error() == QNetworkReply::NoError && status == 200
        && ((response.isArray() && response.array().isEmpty()) || (response.isObject() && response.object().isEmpty()));
    if (accepted) {
        qCInfo(lcRemoteWipe) << "Server acknowledged remote wipe for" << _account->displayName();
    } else {
        qCWarning(lcRemoteWipe) << "Remote wipe acknowledgement failed" << status << _networkReplySuccess->error();
    }
    _networkReplySuccess->deleteLater();
    _networkReplySuccess = nullptr;
    _wiping = false;
    Q_EMIT acknowledgementFinished(accepted);
}
}
