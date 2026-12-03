/*
 * SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "owncloudlib.h"

#include "account.h"
#include "common/syncjournaldb.h"
#include "rootencryptedfolderinfo.h"
#include "syncfileitem.h"

#include <QHash>
#include <QMutex>
#include <QObject>
#include <QSslCertificate>
#include <QString>
#include <QPointer>

namespace OCC {
class FolderMetadata;
class SyncJournalDb;
// all metadata operations with server must be performed via this class
class OWNCLOUDSYNC_EXPORT EncryptedFolderMetadataHandler
    : public QObject
{
    Q_OBJECT

public:
    enum class FetchMode {
        NonEmptyMetadata = 0,
        AllowEmptyMetadata
    };
    Q_ENUM(FetchMode);

    enum class UploadMode {
        DoNotKeepLock = 0,
        KeepLock
    };
    Q_ENUM(UploadMode);

    enum class UnlockFolderWithResult {
        Success = 0,
        Failure
    };
    Q_ENUM(UnlockFolderWithResult);

    explicit EncryptedFolderMetadataHandler(const AccountPtr &account, const QString &folderPath, const QString &remoteFolderRoot, SyncJournalDb *const journalDb, const QString &pathForTopLevelFolder, QObject *parent = nullptr);

    // Status for a sync item whose metadata fetch, folder lock or metadata upload failed.
    // A server refusal (e.g. 429 rate limiting or 423 locked) only fails that item, so it is retried
    // in a later sync with the usual error backoff; local failures abort the sync.
    [[nodiscard]] static SyncFileItem::Status itemErrorStatus(const int httpErrorCode);

    [[nodiscard]] QSharedPointer<FolderMetadata> folderMetadata() const;

    // use this when metadata is already fetched so no fetching will happen in this class
    void setPrefetchedMetadataAndId(const QSharedPointer<FolderMetadata> &metadata, const QByteArray &id);

    // use this when modifying metadata for multiple folders inside top-level one which is locked
    void setFolderToken(const QByteArray &token);
    [[nodiscard]] const QByteArray& folderToken() const;

    [[nodiscard]] const QByteArray& folderId() const;

    [[nodiscard]] bool isUnlockRunning() const;
    [[nodiscard]] bool isFolderLocked() const;

    void fetchMetadata(const RootEncryptedFolderInfo &rootEncryptedFolderInfo, const FetchMode fetchMode = FetchMode::NonEmptyMetadata);
    void fetchMetadata(const FetchMode fetchMode = FetchMode::NonEmptyMetadata);
    void uploadMetadata(const UploadMode uploadMode = UploadMode::DoNotKeepLock);
    void unlockFolder(const UnlockFolderWithResult result = UnlockFolderWithResult::Success);

private:
    void lockFolder();
    void startUploadMetadata();
    void startFetchMetadata();
    void fetchFolderEncryptedId();
    bool validateBeforeLock();

private Q_SLOTS:
    void slotFolderEncryptedIdReceived(const QStringList &list);
    void slotFolderEncryptedIdError(QNetworkReply *reply);

    void slotMetadataReceived(const QJsonDocument &json, int statusCode);
    void slotMetadataReceivedError(const QByteArray &folderId, int httpReturnCode);

    void slotFolderLockedSuccessfully(const QByteArray &folderId, const QByteArray &token);
    void slotFolderLockedError(const QByteArray &folderId, int httpErrorCode);

    void slotUploadMetadataSuccess(const QByteArray &folderId);
    void slotUploadMetadataError(const QByteArray &folderId, int httpReturnCode);

    void slotEmitUploadSuccess();
    void slotEmitUploadError();

public: Q_SIGNALS:
    void fetchFinished(int code, const QString &message = {});
    void uploadFinished(int code, const QString &message = {});
    void folderUnlocked(const QByteArray &folderId, int httpStatus);

private:
    AccountPtr _account;
    QPointer<SyncJournalDb> _journalDb;
    QString _folderFullRemotePath;
    QString _remoteFolderRoot;
    QByteArray _folderId;
    QByteArray _folderToken;

    QSharedPointer<FolderMetadata> _folderMetadata;

    RootEncryptedFolderInfo _rootEncryptedFolderInfo;

    int _uploadErrorCode = 200;

    FetchMode _fetchMode = FetchMode::NonEmptyMetadata;
    bool _isFolderLocked = false;
    bool _isUnlockRunning = false;
    bool _isNewMetadataCreated = false;
    UploadMode _uploadMode = UploadMode::DoNotKeepLock;
};

}
