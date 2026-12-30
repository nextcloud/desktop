/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "cloudclientapi.h"

#include "cloudclientapiadaptor.h"
#include "config.h"
#include "dbusreplylistener.h"
#include "socketapi/socketapi.h"

#include <QDBusConnection>
#include <QDBusError>
#include <QDBusMetaType>
#include <QJsonDocument>
#include <QJsonObject>

using namespace Qt::StringLiterals;

namespace OCC
{

Q_LOGGING_CATEGORY(lcDBusCloudClientApi, "nextcloud.gui.dbus.cloudclientapi", QtInfoMsg)

CloudClientApi::CloudClientApi(SocketApi *socketApi)
    : SocketListener(nullptr)
    , _socketApi(socketApi)
{
    qDBusRegisterMetaType<QMap<QString, QString>>();
    qDBusRegisterMetaType<QList<QMap<QString, QString>>>();
    new CloudClientApiAdaptor(this);

    auto bus = QDBusConnection::sessionBus();
    // KDBusService may already own the name for this process, which is not an error.
    if (!bus.registerObject(QStringLiteral(CLOUD_CLIENT_API_DBUS_PATH), this) || !bus.registerService(QStringLiteral(CLOUD_CLIENT_API_DBUS_SERVICE))) {
        qCWarning(lcDBusCloudClientApi) << "Could not register" << CLOUD_CLIENT_API_DBUS_SERVICE << "on the session bus:" << bus.lastError().message();
    } else {
        qCInfo(lcDBusCloudClientApi) << "Registered" << CLOUD_CLIENT_API_DBUS_SERVICE << "on the session bus";
    }
}

template<typename Function>
auto CloudClientApi::logCall(const Function &process) const
{
    qCDebug(lcDBusCloudClientApi) << "Received call <--" << message();
    const auto result = process();
    qCDebug(lcDBusCloudClientApi) << "Result -->" << result << "to" << message().service();
    return result;
}

void CloudClientApi::sendMessage(const QString &text, bool) const
{
    qCDebug(lcDBusCloudClientApi) << "Sending signal -->" << text;
    const auto type = text.section(u':', 0, 0);
    if (type == "STATUS"_L1) {
        Q_EMIT StatusChanged(text.section(u':', 2), text.section(u':', 1, 1));
    } else if (type == "UPDATE_VIEW"_L1) {
        Q_EMIT ViewUpdated(text.section(u':', 1));
    } else if (type == "REGISTER_PATH"_L1) {
        Q_EMIT PathRegistered(text.section(u':', 1));
    } else if (type == "UNREGISTER_PATH"_L1) {
        Q_EMIT PathUnregistered(text.section(u':', 1));
    }
}

QString CloudClientApi::Version(QString &api)
{
    const auto versions = run("VERSION"_ba);
    api = versions.section(u':', 1, 1);
    return versions.section(u':', 0, 0);
}

QStringList CloudClientApi::RegisteredPaths() const
{
    return logCall(SocketApi::syncedFolderPaths);
}

QMap<QString, QString> CloudClientApi::GetStrings(const QString &name) const
{
    return logCall([&] {
        return _socketApi->strings(name);
    });
}

QList<QMap<QString, QString>> CloudClientApi::GetMenuItems(const QStringList &files) const
{
    return logCall([&] {
        return _socketApi->menuItems(files);
    });
}

QString CloudClientApi::ExecuteCommand(const QString &command, const QStringList &files)
{
    return run(command.toUtf8(), files.join(SocketApi::RecordSeparator)).section(u':', 0, 0);
}

QString CloudClientApi::RetrieveFileStatus(const QString &path)
{
    return run("RETRIEVE_FILE_STATUS"_ba, path).section(u':', 0, 0);
}

QString CloudClientApi::RetrieveFolderStatus(const QString &path)
{
    return run("RETRIEVE_FOLDER_STATUS"_ba, path).section(u':', 0, 0);
}

QString CloudClientApi::ShareMenuTitle()
{
    return run("SHARE_MENU_TITLE"_ba);
}

QString CloudClientApi::HydrateFile(const QString &file, const QString &fileId)
{
    qCDebug(lcDBusCloudClientApi) << "Received call <--" << message();
    setDelayedReply(true);
    // The ID only matters to transports that share one listener between several requests.
    const auto request = QJsonObject{{u"id"_s, u"1"_s}, {u"arguments"_s, QJsonObject{{u"file"_s, file}, {u"fileId"_s, fileId}}}};
    _socketApi->dispatchCommand("V2/HYDRATE_FILE"_ba,
                                QString::fromUtf8(QJsonDocument{request}.toJson(QJsonDocument::Compact)),
                                QSharedPointer<DBusReplyListener>::create(connection(), message()));
    return {};
}

QString CloudClientApi::run(const QByteArray &command, const QString &argument)
{
    const auto listener = QSharedPointer<ReplyCollector>::create(this);
    const auto reply = logCall([&] {
        _socketApi->dispatchCommand(command, argument, listener);
        return listener->messages.value(0);
    });
    const auto result = reply.section(u':', 1);
    if (reply.startsWith("ERROR:"_L1)) {
        qCWarning(lcDBusCloudClientApi) << "Could not process" << message() << "because of" << result;
        sendErrorReply(QDBusError::Failed, result);
    }
    return result;
}

}
