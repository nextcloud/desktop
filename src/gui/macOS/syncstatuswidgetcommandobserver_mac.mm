/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "syncstatuswidgetcommandobserver.h"

#include "findersyncbrokeridentity.h"

#include <QList>
#include <QLoggingCategory>

#include <dispatch/dispatch.h>
#include <notify.h>

namespace OCC::Mac
{

Q_LOGGING_CATEGORY(lcMacSyncStatusWidgetCommands, "nextcloud.gui.macos.syncstatuswidget.commands", QtInfoMsg)

struct SyncStatusWidgetCommandObserver::Private {
    // Notifications are delivered on this queue and forwarded to the observer's thread, so they
    // do not depend on the Qt event dispatcher running a Core Foundation run loop.
    dispatch_queue_t queue = dispatch_queue_create("SyncStatusWidgetCommandObserver", DISPATCH_QUEUE_SERIAL);
    QList<int> tokens;
};

SyncStatusWidgetCommandObserver::SyncStatusWidgetCommandObserver(QObject *parent)
    : QObject(parent)
    , _d(std::make_unique<Private>())
{
    observe(Command::Pause);
    observe(Command::Resume);
}

SyncStatusWidgetCommandObserver::~SyncStatusWidgetCommandObserver()
{
    for (const auto token : std::as_const(_d->tokens)) {
        notify_cancel(token);
    }
    // Wait for a handler that may still be running; cancelled tokens start no new ones.
    dispatch_sync(_d->queue, ^{});
}

QString SyncStatusWidgetCommandObserver::notificationName(Command command)
{
    const auto suffix = command == Command::Pause ? QStringLiteral("pause") : QStringLiteral("resume");
    return FinderSyncBrokerIdentity::appGroupIdentifier() + QStringLiteral(".syncstatuswidget.") + suffix;
}

void SyncStatusWidgetCommandObserver::observe(Command command)
{
    const auto name = notificationName(command).toUtf8();
    int token = 0;
    const auto status = notify_register_dispatch(name.constData(), &token, _d->queue, ^(int) {
        QMetaObject::invokeMethod(
            this,
            [this, command] {
                Q_EMIT commandReceived(command);
            },
            Qt::QueuedConnection);
    });

    if (status != NOTIFY_STATUS_OK) {
        qCWarning(lcMacSyncStatusWidgetCommands) << "Could not observe" << name << "status" << status;
        return;
    }

    _d->tokens.append(token);
}

} // namespace OCC::Mac
