/*
 * SPDX-FileCopyrightText: 2020 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2014 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "ownclouddolphinpluginhelper.h"
#include <KFileItem>
#include <KOverlayIconPlugin>
#include <KPluginFactory>
#include <QDir>

class OwncloudDolphinPlugin : public KOverlayIconPlugin
{
    Q_PLUGIN_METADATA(IID "com.owncloud.ovarlayiconplugin" FILE "ownclouddolphinoverlayplugin.json")
    Q_OBJECT

    using StatusMap = QHash<QString, QByteArray>;
    StatusMap m_status;

public:
    OwncloudDolphinPlugin()
    {
        auto helper = OwncloudDolphinPluginHelper::instance();
        QObject::connect(helper, &OwncloudDolphinPluginHelper::statusChanged, this, &OwncloudDolphinPlugin::slotStatusChanged);
    }

    QStringList getOverlays(const QUrl &url) override
    {
        auto helper = OwncloudDolphinPluginHelper::instance();
        if (!helper->isConnected()) {
            return QStringList();
        }
        if (!url.isLocalFile()) {
            return QStringList();
        }
        QDir localPath(url.toLocalFile());
        const auto localFile = localPath.canonicalPath();

        helper->retrieveFileStatus(localFile);

        StatusMap::iterator it = m_status.find(localFile);
        if (it != m_status.constEnd()) {
            return overlaysForString(*it);
        }
        return QStringList();
    }

private:
    QStringList overlaysForString(const QByteArray &status)
    {
        QStringList r;
        if (status.startsWith("NOP")) {
            return r;
        }

        if (status.startsWith("OK")) {
            r << QStringLiteral("vcs-normal");
        }
        if (status.startsWith("SYNC") || status.startsWith("NEW")) {
            r << QStringLiteral("vcs-update-required");
        }
        if (status.startsWith("IGNORE") || status.startsWith("WARN")) {
            r << QStringLiteral("vcs-locally-modified-unstaged");
        }
        if (status.startsWith("ERROR")) {
            r << QStringLiteral("vcs-conflicting");
        }

        if (status.contains("+SWM")) {
            r << QStringLiteral("document-share");
        }

        return r;
    }

    void slotStatusChanged(const QString &path, const QString &newStatus)
    {
        QByteArray &status = m_status[path]; // reference to the item in the hash
        if (status == newStatus.toLatin1()) {
            return;
        }
        status = newStatus.toLatin1();

        Q_EMIT overlaysChanged(QUrl::fromLocalFile(path), overlaysForString(status));
    }
};

#include "ownclouddolphinoverlayplugin.moc"
