/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "socketapi/socketapi_p.h"

#include <QDBusContext>
#include <QList>
#include <QLoggingCategory>
#include <QMap>
#include <QObject>
#include <QStringList>

namespace OCC
{

Q_DECLARE_LOGGING_CATEGORY(lcDBusCloudClientApi)

class SocketApi;

/**
 * @brief Offers the commands and messages of SocketApi on the session bus.
 *
 * com.nextcloud.desktopclient.CloudClientApi1.xml describes the methods and signals. Their names
 * follow the D-Bus convention, because the adaptor that is generated from that file calls them.
 *
 * SocketApi sends its broadcast messages to this object, which turns them into signals.
 */
class CloudClientApi : public QObject, public SocketListener, protected QDBusContext
{
    Q_OBJECT

public:
    explicit CloudClientApi(SocketApi *socketApi);

    void sendMessage(const QString &text, bool doWait = false) const override;

    QString Version(QString &api);
    [[nodiscard]] QStringList RegisteredPaths() const;
    [[nodiscard]] QMap<QString, QString> GetStrings(const QString &name) const;
    [[nodiscard]] QList<QMap<QString, QString>> GetMenuItems(const QStringList &files) const;
    QString ExecuteCommand(const QString &command, const QStringList &files);
    QString RetrieveFileStatus(const QString &path);
    QString RetrieveFolderStatus(const QString &path);
    QString ShareMenuTitle();
    QString HydrateFile(const QString &file, const QString &fileId);

Q_SIGNALS:
    void PathRegistered(const QString &path) const;
    void PathUnregistered(const QString &path) const;
    void StatusChanged(const QString &path, const QString &status) const;
    void ViewUpdated(const QString &path) const;

private:
    /** @brief Returns the result of @p process, and logs it together with the current call. */
    template<typename Function>
    auto logCall(const Function &process) const;

    /** @brief Runs a command that replies immediately, and returns its reply without the name of the command. */
    QString run(const QByteArray &command, const QString &argument = {});

    SocketApi *_socketApi;
};

}
