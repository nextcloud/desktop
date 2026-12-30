/*
 * SPDX-FileCopyrightText: 2020 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#pragma once

#include "owncloudlib.h"

#include <QNetworkReply>
#include <QNetworkRequest>
#include <QUrl>

namespace OCC {
namespace HttpLogger {
    inline constexpr auto MetadataOnlyAttribute = static_cast<QNetworkRequest::Attribute>(QNetworkRequest::User + 1);

    inline bool isMetadataOnly(const QNetworkRequest &request)
    {
        return request.attribute(MetadataOnlyAttribute).toBool();
    }

    QString OWNCLOUDSYNC_EXPORT requestLogContext(const QNetworkReply &reply);

    void OWNCLOUDSYNC_EXPORT logRequest(QNetworkReply *reply, QNetworkAccessManager::Operation operation, QIODevice *device);

    /**
    * Helper to construct the HTTP verb used in the request
    */
    QByteArray OWNCLOUDSYNC_EXPORT requestVerb(QNetworkAccessManager::Operation operation, const QNetworkRequest &request);
    inline QByteArray requestVerb(const QNetworkReply &reply)
    {
        return requestVerb(reply.operation(), reply.request());
    }
}
}
