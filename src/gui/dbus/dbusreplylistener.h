/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "socketapi/socketapi_p.h"

#include <QDBusConnection>
#include <QDBusMessage>

namespace OCC
{

/**
 * @brief Answers a D-Bus call with the result of a SocketApiJobV2.
 *
 * It replies when it is destroyed, so the caller also gets an error if the job ends without a result.
 */
class DBusReplyListener : public SocketListener
{
public:
    DBusReplyListener(const QDBusConnection &connection, const QDBusMessage &call);
    ~DBusReplyListener() override;
    Q_DISABLE_COPY_MOVE(DBusReplyListener)

    void sendMessage(const QString &message, bool doWait = false) const override;

private:
    QDBusConnection _connection;
    QDBusMessage _call;
    mutable QDBusMessage _reply;
};

}
