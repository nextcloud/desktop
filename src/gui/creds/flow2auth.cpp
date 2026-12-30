/*
 * SPDX-FileCopyrightText: 2019 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "flow2auth.h"

#include "abstractnetworkjob.h"
#include "account.h"
#include "config.h"
#include "creds/abstractcredentials.h"
#include "guiutility.h"
#include "networkjobs.h"
#include "theme.h"

#include <QDesktopServices>
#include <QApplication>
#include <QClipboard>
#include <QTimer>
#include <QBuffer>
#include <QJsonObject>
#include <QJsonDocument>

using namespace Qt::StringLiterals;

namespace OCC {

Q_LOGGING_CATEGORY(lcFlow2auth, "nextcloud.sync.credentials.flow2auth", QtInfoMsg)

namespace {
constexpr auto loginFlowPollIntervalSeconds = 3LL;
constexpr auto pollTimerIntervalMilliseconds = 1000;
}

Flow2Auth::Flow2Auth(Account *account, QObject *parent, const QString &expectedLogin)
    : QObject(parent)
    , _account(account)
    , _expectedLogin(expectedLogin)
{
    _pollTimer.setInterval(pollTimerIntervalMilliseconds);
    QObject::connect(&_pollTimer, &QTimer::timeout, this, &Flow2Auth::slotPollTimerTimeout);
}

Flow2Auth::~Flow2Auth() = default;

void Flow2Auth::start()
{
    // Note: All startup code is in openBrowser() to allow reinitiate a new request with
    //       fresh tokens. Opening the same pollEndpoint link twice triggers an expiration
    //       message by the server (security, intended design).
    openBrowser();
}

QUrl Flow2Auth::authorisationLink() const
{
    return _loginUrl;
}

void Flow2Auth::openBrowser()
{
    fetchNewToken(TokenAction::actionOpenBrowser);
}

void Flow2Auth::copyLinkToClipboard()
{
    fetchNewToken(TokenAction::actionCopyLinkToClipboard);
}

void Flow2Auth::fetchNewToken(const TokenAction action)
{
    if (_isBusy) {
        return;
    }

    _isBusy = true;
    _hasToken = false;

    Q_EMIT statusChanged(PollStatus::statusFetchToken, 0);

    // Step 1: Initiate a login, do an anonymous POST request
    const auto loginV2url = Utility::concatUrlPath(_account->url().toString(), QLatin1String("/index.php/login/v2"));
    _enforceHttps = loginV2url.scheme() == QStringLiteral("https");

    // add 'Content-Length: 0' header (see https://github.com/nextcloud/desktop/issues/1473)
    QNetworkRequest request;
    request.setHeader(QNetworkRequest::ContentLengthHeader, "0");
    request.setHeader(QNetworkRequest::UserAgentHeader, Utility::userAgentString());

    auto job = _account->sendRequest("POST", loginV2url, request);
    job->setTimeout(qMin(30 * 1000ll, job->timeoutMsec()));

    QObject::connect(job, &SimpleNetworkJob::finishedSignal, this, [this, action](QNetworkReply *reply) {
        const auto json = handleResponse(reply);
        QString pollToken, pollEndpoint, loginUrl;

        if (!json.isEmpty()) {
            pollToken = json.value("poll").toObject().value("token").toString();
            pollEndpoint = json.value("poll").toObject().value("endpoint").toString();
            loginUrl = json["login"].toString();
        }

        if (json.isEmpty() || pollToken.isEmpty() || pollEndpoint.isEmpty() || loginUrl.isEmpty()) {
            _pollTimer.stop();
            _isBusy = false;
            return;
        }

        _loginUrl = loginUrl;

        if (_account->isUsernamePrefillSupported()) {
            constexpr auto setUserNameForLogin = [] (const auto &userName, auto &loginUrl) -> void {
                auto query = QUrlQuery(loginUrl);
                query.addQueryItem(QStringLiteral("user"), userName);
                loginUrl.setQuery(query);
            };

            if (const auto userNameFromCredentials = _account->userFromCredentials(); !userNameFromCredentials.isEmpty()) {
                setUserNameForLogin(userNameFromCredentials, _loginUrl);
            } else if (const auto currentUserName = Utility::getCurrentUserName(); !WIN_DISABLE_USERNAME_PREFILL && !currentUserName.isEmpty()) {
                setUserNameForLogin(currentUserName, _loginUrl);
            }
        }

        _pollToken = pollToken;
        _pollEndpoint = pollEndpoint;

        // Start polling
        qCInfo(lcFlow2auth) << "setting login flow poll timer interval to" << _pollTimer.interval() << "msec";
        _secondsInterval = loginFlowPollIntervalSeconds;
        _secondsLeft = _secondsInterval;
        Q_EMIT statusChanged(PollStatus::statusPollCountdown, _secondsLeft);

        if (!_pollTimer.isActive()) {
            _pollTimer.start();
        }

        switch (action) {
        case actionOpenBrowser:
            // Try to open Browser
            if (!Utility::openBrowser(authorisationLink())) {
                // We cannot open the browser, then we claim we don't support Flow2Auth.
                // Our UI callee will ask the user to copy and open the link.
                Q_EMIT result(NotSupported);
            }
            break;
        case actionCopyLinkToClipboard:
            QApplication::clipboard()->setText(authorisationLink().toString(QUrl::FullyEncoded));
            Q_EMIT statusChanged(PollStatus::statusCopyLinkToClipboard, 0);
            break;
        }

        _isBusy = false;
        _hasToken = true;
    });
}

void Flow2Auth::slotPollTimerTimeout()
{
    if (_isBusy || !_hasToken) {
        return;
    }

    _isBusy = true;

    _secondsLeft--;
    if(_secondsLeft > 0) {
        Q_EMIT statusChanged(PollStatus::statusPollCountdown, _secondsLeft);
        _isBusy = false;
        return;
    }
    Q_EMIT statusChanged(PollStatus::statusPollNow, 0);

    // Step 2: Poll
    QNetworkRequest request;
    request.setHeader(QNetworkRequest::ContentTypeHeader, "application/x-www-form-urlencoded");

    auto requestBody = new QBuffer;
    QUrlQuery arguments(QStringLiteral("token=%1").arg(_pollToken));
    requestBody->setData(arguments.query(QUrl::FullyEncoded).toLatin1());

    auto job = _account->sendRequest("POST", _pollEndpoint, request, requestBody);
    job->setTimeout(qMin(30 * 1000ll, job->timeoutMsec()));

    QObject::connect(job, &SimpleNetworkJob::finishedSignal, this, [this](QNetworkReply *reply) {
        const QJsonObject json = handleResponse(reply);
        QUrl serverUrl;
        QString loginName, appPassword;

        if (!json.isEmpty()) {
            serverUrl = json["server"].toString();
            loginName = json["loginName"].toString();
            appPassword = json["appPassword"].toString();
        }

        if (json.isEmpty() || serverUrl.isEmpty() || loginName.isEmpty() || appPassword.isEmpty()) {
            // Forget sensitive data
            appPassword.clear();
            loginName.clear();

            // Failed: poll again
            _secondsLeft = _secondsInterval;
            Q_EMIT statusChanged(PollStatus::statusPollCountdown, _secondsLeft);
            _isBusy = false;
            return;
        }

        _pollTimer.stop();

        _loginUrl.clear();
        _pollToken.clear();
        _pollEndpoint.clear();

        _hasToken = false;

        // A migration can change the DAV user ID. We assume the login name stays the same.
        if (!_expectedLogin.isEmpty() && QString::compare(loginName, _expectedLogin, Qt::CaseInsensitive) != 0) {
            // A user can have several login names, for example the user ID and the email address.
            checkAccountUser(serverUrl, loginName, appPassword);
            return;
        }

        _isBusy = false;
        acceptLogin(serverUrl, loginName, appPassword);

        // Forget sensitive data
        appPassword.clear();
        loginName.clear();
    });
}

void Flow2Auth::acceptLogin(const QUrl &serverUrl, const QString &loginName, const QString &appPassword)
{
    qCInfo(lcFlow2auth) << "Success getting the appPassword for user: " << loginName << ", server: " << serverUrl.toString();

    _account->setUrl(serverUrl);

    Q_EMIT result(LoggedIn, QString(), loginName, appPassword);
}

void Flow2Auth::checkAccountUser(const QUrl &serverUrl, const QString &loginName, const QString &appPassword)
{
    // Authenticate with the new app password alone, without the account's credentials and session cookies.
    QNetworkRequest request;
    request.setAttribute(AbstractCredentials::DontAddCredentialsAttribute, true);
    request.setAttribute(QNetworkRequest::CookieLoadControlAttribute, QNetworkRequest::Manual);
    request.setAttribute(QNetworkRequest::CookieSaveControlAttribute, QNetworkRequest::Manual);
    request.setRawHeader("Authorization", "Basic " + QByteArray(loginName.toUtf8() + ':' + appPassword.toUtf8()).toBase64());
    request.setRawHeader("OCS-APIREQUEST", "true");

    // Stays busy until the server answers, so no other login can start in the meantime.
    const auto userInfoJob =
        _account->sendRequest("GET", Utility::concatUrlPath(serverUrl, u"/ocs/v1.php/cloud/user"_s, QUrlQuery{{u"format"_s, u"json"_s}}), request);
    userInfoJob->setIgnoreCredentialFailure(true);
    connect(userInfoJob, &SimpleNetworkJob::finishedSignal, this, [this, serverUrl, loginName, appPassword, request](QNetworkReply *const reply) {
        _isBusy = false;

        // The DAV user is normally saved from the user ID that the server reports, so it is compared exactly.
        const auto userId = QJsonDocument::fromJson(reply->readAll()).object().value("ocs"_L1).toObject().value("data"_L1).toObject().value("id"_L1).toString();
        if (reply->error() == QNetworkReply::NoError && userId == _account->davUser()) {
            acceptLogin(serverUrl, loginName, appPassword);
            return;
        }

        qCWarning(lcFlow2auth) << "Refusing login name" << loginName << "of user" << userId << "for user" << _account->davUser() << reply->error();

        // The server created the app password when the user granted access in the browser.
        const auto revokeJob = _account->sendRequest("DELETE", Utility::concatUrlPath(serverUrl, u"/ocs/v2.php/core/apppassword"_s), request);
        revokeJob->setIgnoreCredentialFailure(true);

        // The server did not name a user, so the right user may have signed in.
        if (reply->error() != QNetworkReply::NoError || userId.isEmpty()) {
            Q_EMIT result(Error,
                          tr("An unexpected error occurred when trying to access the server. "
                             "Please try to access it again later or contact your server administrator if the issue continues."));
            return;
        }

        //: %1 is the login name saved for the existing account.
        Q_EMIT result(Error, tr("Please sign in as %1 to reconnect this account.").arg(_expectedLogin));
    });
}

QJsonObject Flow2Auth::handleResponse(QNetworkReply *reply)
{
    const auto jsonData = reply->readAll();
    QJsonParseError jsonParseError{};
    const auto json = QJsonDocument::fromJson(jsonData, &jsonParseError).object();
    if (reply->error() == QNetworkReply::NoError && jsonParseError.error == QJsonParseError::NoError
        && !json.isEmpty()) {
        const auto isHttps = [&]() {
            const auto endpoint = json["server"].toString().isEmpty()
                ? json.value("poll").toObject().value("endpoint").toString() //from login/v2 endpoint
                : json["server"].toString(); //from login/v2/poll endpoint

            if (endpoint.isEmpty()) {
                return false;
            }

            qCDebug(lcFlow2auth) << "Server url returned is" << endpoint;
            if (QUrl(endpoint).scheme() != QStringLiteral("https")) {
                return false;
            }

            return true;
        };

        if (_enforceHttps && !isHttps()) {
            qCWarning(lcFlow2auth) << "Returned server url | poll endpoint does not start with https";
            Q_EMIT result(Error, tr("The returned server URL does not start with HTTPS despite the login URL started with HTTPS. "
                                  "Login will not be possible because this might be a security issue. Please contact your administrator."));
            return {};
        }
    }

    if (reply->error() != QNetworkReply::NoError || jsonParseError.error != QJsonParseError::NoError) {
        QString errorReason;
        const auto httpStatus = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();

        if (httpStatus == 503) {
            errorReason = tr("The server is temporarily unavailable because it is in maintenance mode. "
                             "Please try again once maintenance has finished.");
        } else if (const auto errorFromJson = json["error"].toString();
            !errorFromJson.isEmpty()) {
            errorReason = tr("An unexpected error occurred when trying to access the server. "
                "Please try to access it again later or contact your server administrator if the issue continues.");
            qCWarning(lcFlow2auth) << "Error returned from JSON:" << errorFromJson;
        } else if (reply->error() != QNetworkReply::NoError) {
            auto errorStringFromReply = reply->errorString();
            if (const auto hstsError = AbstractNetworkJob::hstsErrorStringFromReply(reply)) {
                errorStringFromReply = *hstsError;
            }
            errorReason = tr("An unexpected error occurred when trying to access the server. "
                "Please try to access it again later or contact your server administrator if the issue continues.");
            qCWarning(lcFlow2auth) << "Error string returned from the server:" << errorStringFromReply;
        } else if (jsonParseError.error != QJsonParseError::NoError || json.isEmpty()) {
            // Could not parse the JSON returned from the server
            errorReason = tr("We couldn't parse the server response. "
                "Please try connecting again later or contact your server administrator if the issue continues.");
        } else if (json.isEmpty()) {
            // The reply from the server did not contain all expected fields
            errorReason = tr("The server did not reply with the expected data. "
                "Please try connecting again later or contact your server administrator if the issue continues.");
        }

        qCWarning(lcFlow2auth) << "Error when requesting:" << reply->url()
                               << "- json returned:" << json
                               << "- http status code:" << httpStatus
                               << "- error:" << jsonParseError.errorString();

        // We get a 404 until authentication is done, so don't show this error in the GUI.
        if (reply->error() != QNetworkReply::ContentNotFoundError) {
            Q_EMIT result(Error, errorReason);
        }

        return {};
    }

    return json;
}

void Flow2Auth::slotPollNow()
{
    // poll now if we're not already doing so
    if (_isBusy || !_hasToken) {
        return;
    }

    _secondsLeft = 1;
    slotPollTimerTimeout();
}

} // namespace OCC
