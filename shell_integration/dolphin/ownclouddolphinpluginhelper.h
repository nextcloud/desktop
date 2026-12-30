/*
 * SPDX-FileCopyrightText: 2019 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2014 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once
#include "config.h"
#include "ownclouddolphinpluginhelper_export.h"
#include <QMap>
#include <QObject>
#include <QStringList>

class CloudClientApiInterface;

/** @brief Connects the plugins to the desktop client over D-Bus. */
class OWNCLOUDDOLPHINPLUGINHELPER_EXPORT OwncloudDolphinPluginHelper : public QObject
{
    Q_OBJECT
public:
    static OwncloudDolphinPluginHelper *instance();

    [[nodiscard]] bool isConnected() const;
    [[nodiscard]] QStringList paths() const
    {
        return _paths;
    }

    [[nodiscard]] QString contextMenuTitle() const
    {
        return _strings.value(QStringLiteral("CONTEXT_MENU_TITLE"), QStringLiteral(APPLICATION_NAME));
    }
    [[nodiscard]] QString contextMenuIconName() const
    {
        return _strings.value(QStringLiteral("CONTEXT_MENU_ICON"), QStringLiteral(APPLICATION_ICON_NAME));
    }

    /** @brief Returns the entries of the context menu, or none if the client takes too long to reply. */
    [[nodiscard]] QList<QMap<QString, QString>> menuItems(const QStringList &files);

    void executeCommand(const QString &command, const QStringList &files);

    /** @brief Requests the status of a file. statusChanged() delivers it. */
    void retrieveFileStatus(const QString &path);

Q_SIGNALS:
    void statusChanged(const QString &path, const QString &status);

private:
    OwncloudDolphinPluginHelper();
    void slotClientStarted();

    CloudClientApiInterface *_api;
    QStringList _paths;
    QMap<QString, QString> _strings;
};
