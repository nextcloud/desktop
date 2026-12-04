/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "accountfwd.h"

#include <QFileSystemWatcher>
#include <QList>
#include <QObject>
#include <QPointer>
#include <QStringList>

namespace OCC
{

class Folder;
class SyncResult;

namespace Mac
{

/**
 * @brief Receives the files sent with "Share → Nextcloud" from the macOS Share extension.
 *
 * The sandboxed extension and the client exchange data through a directory in their shared
 * App Group container, so the extension needs neither credentials nor a connection to the
 * client, and requests made while the client is not running are handled on its next start:
 *
 * - `targets.json`, written by the client: the sync folders the extension offers.
 * - `Requests/<id>/`, written by the extension: one ShareExtensionRequest each. The extension
 *   assembles a request elsewhere and renames it into `Requests` once it is complete.
 *
 * The client moves the shared files into the chosen sync folder and lets the sync engine
 * upload them. When a share link was asked for, it is created once the files are uploaded
 * and copied to the clipboard.
 */
class ShareExtensionInbox : public QObject
{
    Q_OBJECT

public:
    static constexpr auto targetsFileName = "targets.json";
    static constexpr auto requestsDirectoryName = "Requests";
    static constexpr auto targetsFormatVersion = 1;

    /// Syncs to wait for before giving up on creating a link for a file that is not uploaded.
    static constexpr auto maxSyncsBeforeLinkCreation = 3;

    explicit ShareExtensionInbox(const QString &location, QObject *parent = nullptr);

    /// The inbox directory inside the App Group container.
    [[nodiscard]] static QString defaultLocation();

    /// Writes the targets, handles queued requests and watches for new ones.
    void start();

public Q_SLOTS:
    void writeTargets();
    void processRequests();

Q_SIGNALS:
    /// A message the user should see as a notification.
    void notificationRequested(const QString &title, const QString &message);

private Q_SLOTS:
    void slotFolderSyncFinished(const OCC::SyncResult &result);

private:
    struct PendingLinks {
        QPointer<Folder> folder;
        QStringList fileNames;
        int remainingSyncs = maxSyncsBeforeLinkCreation;
    };

    void processRequest(const QString &requestDirectory);
    void createLinks(const AccountPtr &account, const QString &remotePathTrailingSlash, const QStringList &fileNames);
    void notify(const QString &message);

    QString _location;
    QFileSystemWatcher _watcher;
    QList<PendingLinks> _pendingLinks;
};

}

}
