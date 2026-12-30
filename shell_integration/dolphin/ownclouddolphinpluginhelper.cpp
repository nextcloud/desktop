/*
 * SPDX-FileCopyrightText: 2020 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2014 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "ownclouddolphinpluginhelper.h"
#include "cloudclientapiinterface.h"
#include <QDBusConnection>
#include <QDBusMetaType>
#include <QDBusPendingCallWatcher>
#include <QDBusPendingReply>
#include <QDBusServiceWatcher>

namespace
{
constexpr auto DefaultTimeout = -1;
constexpr auto MenuTimeoutMs = 100;

template<typename T, typename Handler>
void handleReply(const QDBusPendingReply<T> &reply, QObject *context, Handler handler)
{
    const auto watcher = new QDBusPendingCallWatcher(reply, context);
    QObject::connect(watcher, &QDBusPendingCallWatcher::finished, context, [handler, watcher] {
        const QDBusPendingReply<T> finishedReply = *watcher;
        if (finishedReply.isValid()) {
            handler(finishedReply.value());
        }
        watcher->deleteLater();
    });
}
}

OwncloudDolphinPluginHelper *OwncloudDolphinPluginHelper::instance()
{
    static OwncloudDolphinPluginHelper self;
    return &self;
}

OwncloudDolphinPluginHelper::OwncloudDolphinPluginHelper()
    : _api(new CloudClientApiInterface(QStringLiteral(CLOUD_CLIENT_API_DBUS_SERVICE),
                                       QStringLiteral(CLOUD_CLIENT_API_DBUS_PATH),
                                       QDBusConnection::sessionBus(),
                                       this))
{
    qDBusRegisterMetaType<QMap<QString, QString>>();
    qDBusRegisterMetaType<QList<QMap<QString, QString>>>();

    connect(_api, &CloudClientApiInterface::StatusChanged, this, &OwncloudDolphinPluginHelper::statusChanged);
    connect(_api, &CloudClientApiInterface::PathRegistered, this, [this](const QString &path) {
        _paths.append(path);
    });
    connect(_api, &CloudClientApiInterface::PathUnregistered, this, [this](const QString &path) {
        _paths.removeAll(path);
    });

    const auto watcher = new QDBusServiceWatcher(_api->service(), _api->connection(), QDBusServiceWatcher::WatchForOwnerChange, this);
    connect(watcher, &QDBusServiceWatcher::serviceRegistered, this, &OwncloudDolphinPluginHelper::slotClientStarted);
    connect(watcher, &QDBusServiceWatcher::serviceUnregistered, this, [this] {
        _paths.clear();
    });
    if (isConnected()) {
        slotClientStarted();
    }
}

bool OwncloudDolphinPluginHelper::isConnected() const
{
    return _api->isValid();
}

void OwncloudDolphinPluginHelper::slotClientStarted()
{
    handleReply<QMap<QString, QString>>(_api->GetStrings(QString()), this, [this](const QMap<QString, QString> &strings) {
        _strings = strings;
    });
    handleReply<QStringList>(_api->RegisteredPaths(), this, [this](const QStringList &paths) {
        _paths = paths;
    });
}

QList<QMap<QString, QString>> OwncloudDolphinPluginHelper::menuItems(const QStringList &files)
{
    // The file manager is blocked until the reply arrives.
    _api->setTimeout(MenuTimeoutMs);
    auto reply = _api->GetMenuItems(files);
    _api->setTimeout(DefaultTimeout);
    reply.waitForFinished();
    return reply.value();
}

void OwncloudDolphinPluginHelper::executeCommand(const QString &command, const QStringList &files)
{
    _api->ExecuteCommand(command, files);
}

void OwncloudDolphinPluginHelper::retrieveFileStatus(const QString &path)
{
    handleReply<QString>(_api->RetrieveFileStatus(path), this, [this, path](const QString &status) {
        Q_EMIT statusChanged(path, status);
    });
}
