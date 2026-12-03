/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "account.h"
#include "accountstate.h"

#include <QAbstractListModel>
#include <QDateTime>
#include <QPointer>
#include <QQmlParserStatus>
#include <QUrl>

#include <optional>

class QNetworkReply;

namespace OCC
{

class Folder;

/**
 * @brief Lists the server-side versions of a synchronized file and restores them.
 *
 * Uses the WebDAV endpoint of the files_versions server app:
 * a PROPFIND on remote.php/dav/versions/<user>/versions/<fileId> lists the versions,
 * a MOVE of a version to remote.php/dav/versions/<user>/restore/target restores it.
 *
 * A file in a sync folder is identified by its local path alone. A file outside of sync
 * folders, such as a macOS File Provider item, also needs its account and numeric file ID.
 */
class FileVersionsModel : public QAbstractListModel, public QQmlParserStatus
{
    Q_OBJECT
    Q_INTERFACES(QQmlParserStatus)

    Q_PROPERTY(QString localPath READ localPath WRITE setLocalPath NOTIFY localPathChanged)
    Q_PROPERTY(AccountState *accountState READ accountState WRITE setAccountState NOTIFY accountStateChanged)
    Q_PROPERTY(QString fileId READ fileId WRITE setFileId NOTIFY fileIdChanged)
    Q_PROPERTY(QString fileName READ fileName NOTIFY localPathChanged)
    Q_PROPERTY(bool busy READ busy NOTIFY busyChanged)
    Q_PROPERTY(bool canRestore READ canRestore NOTIFY canRestoreChanged)
    Q_PROPERTY(QString errorMessage READ errorMessage NOTIFY errorMessageChanged)
    Q_PROPERTY(QString statusMessage READ statusMessage NOTIFY statusMessageChanged)

public:
    enum Roles {
        ModifiedTextRole = Qt::UserRole + 1,
        SizeTextRole,
        AuthorRole,
        LabelRole,
        IsCurrentRole,
    };
    Q_ENUM(Roles)

    struct FileVersion {
        QString versionId;
        QDateTime modified;
        qint64 size = -1;
        QString author;
        QString label;
    };

    explicit FileVersionsModel(QObject *parent = nullptr);

    [[nodiscard]] int rowCount(const QModelIndex &parent = QModelIndex()) const override;
    [[nodiscard]] QVariant data(const QModelIndex &index, int role) const override;
    [[nodiscard]] QHash<int, QByteArray> roleNames() const override;

    void classBegin() override;
    void componentComplete() override;

    [[nodiscard]] QString localPath() const;
    void setLocalPath(const QString &localPath);

    /// The account of a file outside of sync folders. Sync folder files take their account from the folder.
    [[nodiscard]] AccountState *accountState() const;
    void setAccountState(AccountState *accountState);

    /// The numeric server file ID of a file outside of sync folders.
    [[nodiscard]] QString fileId() const;
    void setFileId(const QString &fileId);

    [[nodiscard]] QString fileName() const;
    [[nodiscard]] bool busy() const;
    [[nodiscard]] bool canRestore() const;
    [[nodiscard]] QString errorMessage() const;
    [[nodiscard]] QString statusMessage() const;
    [[nodiscard]] QList<FileVersion> versions() const;

    /// The DAV collection that lists the versions of the file with the given numeric file ID.
    [[nodiscard]] static QUrl versionsUrl(const AccountPtr &account, const QByteArray &numericFileId);
    /// The server path a version is moved to in order to restore it.
    [[nodiscard]] static QString restoreDestination(const AccountPtr &account);
    /// Converts one PROPFIND response entry below @p collectionPath into a version.
    /// Returns nothing for the collection itself and for entries without a valid date.
    [[nodiscard]] static std::optional<FileVersion>
    versionFromPropfindEntry(const QString &collectionPath, const QString &href, const QMap<QString, QString> &properties);

public Q_SLOTS:
    void reload();
    void restoreVersion(int row);

Q_SIGNALS:
    void localPathChanged();
    void accountStateChanged();
    void fileIdChanged();
    void busyChanged();
    void canRestoreChanged();
    void errorMessageChanged();
    void statusMessageChanged();
    void versionRestored();

private:
    void setBusy(bool busy);
    void setCanRestore(bool canRestore);
    void setErrorMessage(const QString &message);
    void setStatusMessage(const QString &message);
    void resetVersions(const QList<FileVersion> &versions);
    /// Reloads unless QML is still setting the initial properties.
    void reloadWhenComplete();
    [[nodiscard]] bool loadSyncFolderFile();
    void loadFileOutsideSyncFolders();
    void refreshFileOutsideSyncFolders(const FileVersion &restoredVersion);
    [[nodiscard]] AccountState *currentAccountState() const;
    [[nodiscard]] AccountPtr account() const;
    [[nodiscard]] bool isCurrentVersion(const FileVersion &version) const;
    void slotListingFinished(const QList<FileVersion> &versions);
    void slotListingFailed(QNetworkReply *reply);

    QString _localPath;
    QPointer<AccountState> _accountState;
    QString _fileId;
    bool _componentComplete = true;
    QPointer<Folder> _folder;
    QString _folderRelativePath;
    QByteArray _numericFileId;
    qint64 _syncedModtime = 0;
    bool _canRestore = false;
    // The list is reloaded once the first sync that starts after a restore has finished.
    enum class RestoreSyncState {
        Idle,
        WaitingForSync,
        Syncing,
    };
    RestoreSyncState _restoreSyncState = RestoreSyncState::Idle;
    bool _busy = false;
    QString _errorMessage;
    QString _statusMessage;
    QList<FileVersion> _versions;
};

}
