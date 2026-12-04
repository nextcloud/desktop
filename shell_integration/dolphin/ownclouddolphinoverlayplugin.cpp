/*
 * SPDX-FileCopyrightText: 2020 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2014 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "ownclouddolphinpluginhelper.h"
#include <KFileItem>
#include <KOverlayIconPlugin>
#include <KPluginFactory>
#include <QCache>
#include <QDir>
#include <QTimer>
#include <QtNetwork/QLocalSocket>

class OwncloudDolphinPlugin : public KOverlayIconPlugin
{
    Q_PLUGIN_METADATA(IID "com.owncloud.ovarlayiconplugin" FILE "ownclouddolphinoverlayplugin.json")
    Q_OBJECT

    static constexpr auto recentPathLimit = 4096;
    QCache<QString, bool> m_recentPaths{recentPathLimit};
    QHash<QString, QByteArray> m_status;
    QTimer m_refreshTimer;

public:

    OwncloudDolphinPlugin() {
        auto helper = OwncloudDolphinPluginHelper::instance();
        QObject::connect(helper, &OwncloudDolphinPluginHelper::commandRecieved,
                         this, &OwncloudDolphinPlugin::slotCommandRecieved);
        QObject::connect(helper, &OwncloudDolphinPluginHelper::pathRegistrationChanged, this, &OwncloudDolphinPlugin::slotPathRegistrationChanged);
        m_refreshTimer.setSingleShot(true);
        QObject::connect(&m_refreshTimer, &QTimer::timeout, this, &OwncloudDolphinPlugin::refreshRecentPaths);
    }

    QStringList getOverlays(const QUrl& url) override {
        if (!url.isLocalFile()) {
            return {};
        }
        const auto requestedPath = url.toLocalFile();
        if (!m_recentPaths.object(requestedPath)) {
            m_recentPaths.insert(requestedPath, new bool{});
        }
        const auto helper = OwncloudDolphinPluginHelper::instance();
        if (!helper->hasRegisteredPaths()) {
            return {};
        }
        const auto path = QDir(requestedPath).canonicalPath();
        if (!helper->isRegisteredPath(path)) {
            return {};
        }
        if (!m_status.contains(path)) {
            m_status.insert(path, {});
        }
        requestStatus(path);
        return overlaysForString(m_status.value(path));
    }

private:
    void requestStatus(const QString &path)
    {
        const auto helper = OwncloudDolphinPluginHelper::instance();
        if (helper->isConnected()) {
            helper->sendCommand(QByteArray("RETRIEVE_FILE_STATUS:" + path.toUtf8() + '\n').constData());
        }
    }

    void slotPathRegistrationChanged(const QString &root, bool registered)
    {
        if (registered) {
            // The client can register several roots in the same socket read.
            m_refreshTimer.start(0);
            return;
        }
        const auto paths = m_status.keys();
        for (const auto &path : paths) {
            if (!OwncloudDolphinPluginHelper::isPathInRoot(path, root)) {
                continue;
            }
            if (!overlaysForString(m_status.take(path)).isEmpty()) {
                Q_EMIT overlaysChanged(QUrl::fromLocalFile(path), {});
            }
        }
    }

    void refreshRecentPaths()
    {
        const auto helper = OwncloudDolphinPluginHelper::instance();
        if (!helper->hasRegisteredPaths()) {
            return;
        }
        const auto paths = m_recentPaths.keys();
        for (const auto &requestedPath : paths) {
            const auto path = QDir(requestedPath).canonicalPath();
            if (helper->isRegisteredPath(path) && !m_status.contains(path)) {
                m_status.insert(path, {});
                requestStatus(path);
            }
        }
    }

    QStringList overlaysForString(const QByteArray &status) {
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

    void slotCommandRecieved(const QByteArray &line) {

        QList<QByteArray> tokens = line.split(':');
        if (tokens.count() < 3) {
            return;
        }
        if (tokens[0] != "STATUS" && tokens[0] != "BROADCAST") {
            return;
        }
        if (tokens[2].isEmpty()) {
            return;
        }

        // We can't use tokens[2] because the filename might contain ':'
        int secondColon = line.indexOf(":", line.indexOf(":") + 1);
        const auto path = QString::fromUtf8(line.mid(secondColon + 1));
        if (!OwncloudDolphinPluginHelper::instance()->isRegisteredPath(path)) {
            return;
        }
        const auto status = m_status.find(path);
        if (status == m_status.end() || *status == tokens[1]) {
            return;
        }
        *status = tokens[1];

        Q_EMIT overlaysChanged(QUrl::fromLocalFile(path), overlaysForString(*status));
    }
};

#include "ownclouddolphinoverlayplugin.moc"
