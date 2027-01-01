/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "dbusreplylistener.h"

#include "cloudclientapi.h"

#include <QDBusError>
#include <QJsonDocument>
#include <QJsonObject>

using namespace Qt::StringLiterals;

namespace OCC
{

DBusReplyListener::DBusReplyListener(const QDBusConnection &connection, const QDBusMessage &call)
    : SocketListener(nullptr)
    , _connection(connection)
    , _call(call)
    , _reply(call.createErrorReply(QDBusError::Failed, u"The client did not process the request"_s))
{
}

DBusReplyListener::~DBusReplyListener()
{
    if (_reply.type() == QDBusMessage::ErrorMessage) {
        qCWarning(lcDBusCloudClientApi) << "Could not process" << _call << "because of" << _reply.errorMessage();
    } else {
        qCDebug(lcDBusCloudClientApi) << "Result -->" << _reply.arguments() << "to" << _call.service();
    }
    _connection.send(_reply);
}

void DBusReplyListener::sendMessage(const QString &message, bool) const
{
    const auto result = QJsonDocument::fromJson(message.section(u':', 1).toUtf8()).object()["arguments"_L1].toObject();
    if (const auto error = result["error"_L1]; !error.isUndefined()) {
        _reply = _call.createErrorReply(QDBusError::Failed, error.toString());
    } else {
        _reply = _call.createReply(result["status"_L1].toString());
    }
}

}
