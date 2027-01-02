/*
 * SPDX-FileCopyrightText: 2018 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2014 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include <QHttp1Configuration>
#include <QLoggingCategory>
#include <QNetworkRequest>
#include <QNetworkReply>
#include <QNetworkProxy>
#include <QAuthenticator>
#include <QSslConfiguration>
#include <QNetworkCookie>
#include <QNetworkCookieJar>
#include <QNetworkInformation>
#include <QUuid>

#include "cookiejar.h"
#include "accessmanager.h"
#include "common/utility.h"
#include "httplogger.h"

using namespace Qt::StringLiterals;

namespace OCC {

Q_LOGGING_CATEGORY(lcAccessManager, "nextcloud.sync.accessmanager", QtInfoMsg)

namespace {
// Upper bound only: connections are opened on demand, the sync engine limits how many requests run in parallel.
constexpr auto maxHttp1ConnectionsPerHost = 32;
}

AccessManager::AccessManager(QObject *parent)
    : QNetworkAccessManager(parent)
{
    setCookieJar(new CookieJar);

    // Enable HSTS (HTTP Strict Transport Security) for all connections
    enableStrictTransportSecurityStore(true);
    setStrictTransportSecurityEnabled(true);

    connect(this, &QNetworkAccessManager::authenticationRequired, this, [](QNetworkReply *reply, QAuthenticator *authenticator) {
        Q_UNUSED(reply)

        if (authenticator->user().isEmpty()) {
            qCWarning(lcAccessManager) << "Server requested authentication and we didn't provide a user";
            authenticator->setUser(QUuid::createUuid().toString());
        }
    });
}

QByteArray AccessManager::generateRequestId()
{
    return QUuid::createUuid().toByteArray(QUuid::WithoutBraces);
}

QNetworkReply *AccessManager::createRequest(QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *outgoingData)
{
    const auto opToText = [] (QNetworkAccessManager::Operation op) -> QByteArray {
        auto result = QByteArray{};
        switch (op) {
        case QNetworkAccessManager::HeadOperation:
            result = "HEAD";
            break;
        case QNetworkAccessManager::GetOperation:
            result = "GET";
            break;
        case QNetworkAccessManager::PutOperation:
            result = "PUT";
            break;
        case QNetworkAccessManager::PostOperation:
            result = "POST";
            break;
        case QNetworkAccessManager::DeleteOperation:
            result = "DELETE";
            break;
        case QNetworkAccessManager::CustomOperation:
            result = "CUSTOM";
            break;
        case QNetworkAccessManager::UnknownOperation:
            result = "UNKNOWN";
            break;
        };

        return result;
    };

    QNetworkRequest newRequest(request);

    // Respect request specific user agent if any
    if (!newRequest.header(QNetworkRequest::UserAgentHeader).isValid()) {
        newRequest.setHeader(QNetworkRequest::UserAgentHeader, Utility::userAgentString());
    }

    // Some firewalls reject requests that have a "User-Agent" but no "Accept" header
    newRequest.setRawHeader(QByteArray("Accept"), "*/*");

    QByteArray verb = newRequest.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray();
    // For PROPFIND (assumed to be a WebDAV op), set xml/utf8 as content type/encoding
    // This needs extension
    if (verb == "PROPFIND") {
        newRequest.setHeader(QNetworkRequest::ContentTypeHeader, QLatin1String("text/xml; charset=utf-8"));
    }

    // Generate a new request id
    QByteArray requestId = generateRequestId();
    qInfo(lcAccessManager) << opToText(op) << verb << newRequest.url().toString() << "has X-Request-ID" << requestId;
    newRequest.setRawHeader("X-Request-ID", requestId);

    if (newRequest.url().scheme() == "https") { // Not for "http": QTBUG-61397
        // http2 seems to cause issues, as with our recommended server setup we don't support http2, disable it by default for now
        static const bool http2EnabledEnv = qEnvironmentVariableIntValue("OWNCLOUD_HTTP2_ENABLED") == 1;

        newRequest.setAttribute(QNetworkRequest::Http2AllowedAttribute, http2EnabledEnv);
    }

    auto http1Configuration = newRequest.http1Configuration();
    http1Configuration.setNumberOfConnectionsPerHost(maxHttp1ConnectionsPerHost);
    newRequest.setHttp1Configuration(http1Configuration);

    if (!newRequest.attribute(QNetworkRequest::RedirectPolicyAttribute).isValid()) {
        // We handle redirects ourselves in AbstractNetworkJob::slotFinished
        // Qt's automatic handling of redirects will transmit all set headers from the original
        // request again, including e.g. `Authorization`.
        newRequest.setAttribute(QNetworkRequest::RedirectPolicyAttribute, QNetworkRequest::ManualRedirectPolicy);
    }

    const auto reply = QNetworkAccessManager::createRequest(op, newRequest, outgoingData);
    HttpLogger::logRequest(reply, op, outgoingData);
    QObject::connect(reply, &QNetworkReply::requestSent, reply, [reply] {
        qCInfo(lcAccessManager()) << "Request has been sent"
                                  << reply->url().toString()
                                  << reply->request().rawHeader("X-Request-ID"_ba)
                                  << reply->header(QNetworkRequest::ContentTypeHeader).toString()
                                  << reply->rawHeaderPairs()
                                  << reply;
    });
    return reply;
}

} // namespace OCC
