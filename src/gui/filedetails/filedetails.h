/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QFileInfo>
#include <QFileSystemWatcher>
#include <QLocale>
#include <QPointer>
#include <QTimer>

#include "common/syncfilestatus.h"
#include "common/syncjournalfilerecord.h"

#include "gui/accountstate.h"
#include "gui/filetagmodel.h"

namespace OCC {

class Folder;

class FileDetails : public QObject
{
    Q_OBJECT
    Q_PROPERTY(QString localPath READ localPath WRITE setLocalPath NOTIFY localPathChanged)
    Q_PROPERTY(QString name READ name NOTIFY fileChanged)
    Q_PROPERTY(QString sizeString READ sizeString NOTIFY fileChanged)
    Q_PROPERTY(QString lastChangedString READ lastChangedString NOTIFY fileChanged)
    Q_PROPERTY(QString iconUrl READ iconUrl NOTIFY fileChanged)
    Q_PROPERTY(QString thumbnailUrl READ thumbnailUrl NOTIFY fileChanged)
    Q_PROPERTY(QString syncStatusString READ syncStatusString NOTIFY syncStatusChanged)
    Q_PROPERTY(QString lockExpireString READ lockExpireString NOTIFY lockExpireStringChanged)
    Q_PROPERTY(bool isFolder READ isFolder NOTIFY isFolderChanged)
    Q_PROPERTY(FileTagModel* fileTagModel READ fileTagModel NOTIFY fileTagModelChanged)
    Q_PROPERTY(bool sharingAvailable READ sharingAvailable NOTIFY fileChanged)

public:
    explicit FileDetails(QObject *parent = nullptr);

    [[nodiscard]] QString localPath() const;
    [[nodiscard]] QString name() const;
    [[nodiscard]] QString sizeString() const;
    [[nodiscard]] QString lastChangedString() const;
    [[nodiscard]] QString iconUrl() const;
    // Empty when the file cannot have a server preview.
    [[nodiscard]] QString thumbnailUrl() const;
    [[nodiscard]] QString syncStatusString() const;
    [[nodiscard]] QString lockExpireString() const;
    [[nodiscard]] bool isFolder() const;
    [[nodiscard]] FileTagModel *fileTagModel() const;
    [[nodiscard]] bool sharingAvailable() const;

public Q_SLOTS:
    void setProviderItem(OCC::AccountState *state, const QVariantMap &item);
    void setLocalPath(const QString &localPath);

Q_SIGNALS:
    void localPathChanged();
    void fileChanged();
    void lockExpireStringChanged();
    void isFolderChanged();
    void fileTagModelChanged();
    void syncStatusChanged();

private Q_SLOTS:
    void refreshFileDetails();
    void updateLockExpireString();
    void updateFileTagModel();
    void slotFileStatusChanged(const QString &systemFileName, OCC::SyncFileStatus fileStatus);

private:
    void refreshFileRecord();

    QString _localPath;

    QFileInfo _fileInfo;
    QFileSystemWatcher _fileWatcher;
    QPointer<Folder> _folder;
    SyncJournalFileRecord _fileRecord;
    SyncJournalFileLockInfo _filelockState;
    QVariantMap _providerItem;
    QPointer<AccountState> _providerAccount;
    QString _lockExpireString;
    SyncFileStatus _syncStatus;
    QMetaObject::Connection _fileStatusConnection;
    QMetaObject::Connection _folderDestroyedConnection;
    QTimer _filelockStateUpdateTimer;

    QLocale _locale;

    std::unique_ptr<FileTagModel> _fileTagModel;
    bool _sharingAvailable = true;
};

} // namespace OCC
