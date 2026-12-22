/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include <QDateTime>

#include "accountstate.h"
#include "filedetails.h"
#include "folderman.h"
#include "syncengine.h"
#include "syncfilestatustracker.h"

using namespace Qt::StringLiterals;

namespace OCC {

Q_LOGGING_CATEGORY(lcFileDetails, "nextcloud.gui.filedetails", QtInfoMsg)

FileDetails::FileDetails(QObject *parent)
    : QObject(parent)
{
    _filelockStateUpdateTimer.setInterval(6000);
    _filelockStateUpdateTimer.setSingleShot(false);
    connect(&_filelockStateUpdateTimer, &QTimer::timeout, this, &FileDetails::updateLockExpireString);
}

void FileDetails::refreshFileDetails()
{
    _fileInfo.refresh();
    Q_EMIT fileChanged();
}

QString FileDetails::localPath() const
{
    return _localPath;
}

void FileDetails::setProviderItem(AccountState *const state, const QVariantMap &item)
{
    if (!state || !state->account() || item.isEmpty()) {
        return;
    }
    _providerAccount = state;
    _providerItem = item;
    _localPath = item.value(u"localPath"_s).toString();
    _fileInfo = QFileInfo(_localPath);
    _sharingAvailable = state->account()->capabilities().shareAPI();
    const auto remotePath = item.value(u"remotePath"_s).toString();
    _fileTagModel = remotePath.isEmpty() ? nullptr : std::make_unique<FileTagModel>(remotePath, state->account());
    if (const auto status = item.value(u"status"_s).toString(); status == u"error"_s) {
        _syncStatus = SyncFileStatus::StatusError;
    } else if (status == u"syncing"_s) {
        _syncStatus = SyncFileStatus::StatusSync;
    } else if (status == u"synced"_s) {
        _syncStatus = SyncFileStatus::StatusUpToDate;
    } else {
        _syncStatus = SyncFileStatus::StatusNone;
    }
    _filelockState._lockTime = QDateTime::currentSecsSinceEpoch();
    _filelockState._lockTimeout = item.value(u"lockExpiry"_s).toLongLong() - _filelockState._lockTime;
    _filelockState._locked = _filelockState._lockTimeout > 0;
    _filelockState._lockOwnerDisplayName = item.value(u"lockOwner"_s).toString();
    updateLockExpireString();
    Q_EMIT fileTagModelChanged();
    Q_EMIT syncStatusChanged();
    Q_EMIT isFolderChanged();
    Q_EMIT fileChanged();
}

void FileDetails::setLocalPath(const QString &localPath)
{
    if(localPath.isEmpty()) {
        return;
    }

    if(!_localPath.isEmpty()) {
        _fileWatcher.removePath(_localPath);
    }

    if(_fileInfo.exists()) {
        disconnect(&_fileWatcher, &QFileSystemWatcher::fileChanged, this, &FileDetails::refreshFileDetails);
    }

    _localPath = localPath;
    _fileInfo = QFileInfo(localPath);

    _fileWatcher.addPath(localPath);
    connect(&_fileWatcher, &QFileSystemWatcher::fileChanged, this, &FileDetails::refreshFileDetails);

    disconnect(_folderDestroyedConnection);
    disconnect(_fileStatusConnection);
    _folder = FolderMan::instance()->folderForPath(_localPath);
    Q_ASSERT(_folder);
    if (!_folder) {
        qCWarning(lcFileDetails) << "No folder found for path:" << _localPath << "will not load file details.";
        return;
    }

    _folderDestroyedConnection = connect(_folder, &QObject::destroyed, this, [this] {
        _fileRecord = {};
        _syncStatus = SyncFileStatus::StatusNone;
        Q_EMIT syncStatusChanged();
        Q_EMIT fileChanged();
    });

    auto &fileStatusTracker = _folder->syncEngine().syncFileStatusTracker();
    _fileStatusConnection = connect(&fileStatusTracker, &SyncFileStatusTracker::fileStatusChanged, this, &FileDetails::slotFileStatusChanged);
    _syncStatus = fileStatusTracker.fileStatus(_localPath.mid(_folder->cleanPath().size() + 1));
    Q_EMIT syncStatusChanged();

    refreshFileRecord();
    _filelockState = _fileRecord._lockstate;
    updateLockExpireString();

    const auto accountState = _folder->accountState();
    Q_ASSERT(accountState);
    if (!accountState) {
        qCWarning(lcFileDetails) << "No account state found for path:" << _localPath << "will not correctly load file details.";
        return;
    }

    const auto account = accountState->account();
    Q_ASSERT(account);
    if (!account) {
        qCWarning(lcFileDetails) << "No account found for path:" << _localPath << "will not correctly load file details.";
        return;
    }

    _sharingAvailable = account->capabilities().shareAPI();

    updateFileTagModel();

    Q_EMIT fileChanged();
}

void FileDetails::refreshFileRecord()
{
    const auto file = _localPath.mid(_folder->cleanPath().size() + 1);
    if (!_folder->journalDb()->getFileRecord(file, &_fileRecord)) {
        _fileRecord = {};
        qCWarning(lcFileDetails) << "Invalid file record for path:" << _localPath;
    }
}

QString FileDetails::name() const
{
    return _fileInfo.fileName();
}

QString FileDetails::sizeString() const
{
    if (!_providerItem.isEmpty() && !_providerItem.contains(u"size"_s)) {
        return {};
    }
    return _locale.formattedDataSize(_providerItem.isEmpty() ? _fileInfo.size() : _providerItem.value(u"size"_s).toLongLong());
}

QString FileDetails::lastChangedString() const
{
    static constexpr auto secsInMinute = 60;
    static constexpr auto secsInHour = secsInMinute * 60;
    static constexpr auto secsInDay = secsInHour * 24;
    static constexpr auto secsInMonth = secsInDay * 30;
    static constexpr auto secsInYear = secsInMonth * 12;

    if (!_providerItem.isEmpty() && !_providerItem.contains(u"modified"_s)) {
        return {};
    }
    const auto modified = _providerItem.isEmpty() ? _fileInfo.lastModified() : QDateTime::fromSecsSinceEpoch(_providerItem.value(u"modified"_s).toLongLong());
    const auto elapsedSecs = modified.secsTo(QDateTime::currentDateTime());

    if(elapsedSecs < 60) {
        const auto elapsedSecsAsInt = static_cast<int>(elapsedSecs);
        return tr("%1 second(s) ago", "seconds elapsed since file last modified", elapsedSecsAsInt).arg(elapsedSecsAsInt);
    } else if (elapsedSecs < secsInHour) {
        const auto elapsedMinutes = static_cast<int>(elapsedSecs / secsInMinute);
        return tr("%1 minute(s) ago", "minutes elapsed since file last modified", elapsedMinutes).arg(elapsedMinutes);
    } else if (elapsedSecs < secsInDay) {
        const auto elapsedHours = static_cast<int>(elapsedSecs / secsInHour);
        return tr("%1 hour(s) ago", "hours elapsed since file last modified", elapsedHours).arg(elapsedHours);
    } else if (elapsedSecs < secsInMonth) {
        const auto elapsedDays = static_cast<int>(elapsedSecs / secsInDay);
        return tr("%1 day(s) ago", "days elapsed since file last modified", elapsedDays).arg(elapsedDays);
    } else if (elapsedSecs < secsInYear) {
        const auto elapsedMonths = static_cast<int>(elapsedSecs / secsInMonth);
        return tr("%1 month(s) ago", "months elapsed since file last modified", elapsedMonths).arg(elapsedMonths);
    } else {
        const auto elapsedYears = static_cast<int>(elapsedSecs / secsInYear);
        return tr("%1 year(s) ago", "years elapsed since file last modified", elapsedYears).arg(elapsedYears);
    }
}

QString FileDetails::iconUrl() const
{
    return QStringLiteral("image://tray-image-provider/:/fileicon") + _localPath;
}

QString FileDetails::thumbnailUrl() const
{
    auto state = _providerAccount.data();
    auto fileId = _providerItem.value(u"fileId"_s).toByteArray();
    if (_providerItem.isEmpty()) {
        if (!_folder || !_fileRecord.isValid() || _fileRecord.isDirectory()) {
            return {};
        }
        state = _folder->accountState();
        fileId = _fileRecord.numericFileId();
    }
    if (!state || _providerItem.value(u"directory"_s).toBool()) {
        return {};
    }
    const auto account = state->account();
    if (!account || account->uuid().isNull() || fileId.isEmpty()) {
        return {};
    }

    auto url = u"image://tray-image-provider/file-preview/%1/%2"_s.arg(account->uuid().toString(QUuid::WithoutBraces), QString::fromLatin1(fileId));
    if (_providerItem.isEmpty() && !_fileRecord._etag.isEmpty()) {
        // A new revision needs a new Image.source even when its server file ID is unchanged.
        url += u"?v="_s + QString::fromLatin1(_fileRecord._etag.toHex());
    }
    return url;
}

QString FileDetails::syncStatusString() const
{
    switch (_syncStatus.tag()) {
    case SyncFileStatus::StatusSync:
        return tr("Syncing", "sync status of the file shown in the file details");
    case SyncFileStatus::StatusWarning:
        return tr("Synced with warnings", "sync status of the file shown in the file details");
    case SyncFileStatus::StatusUpToDate:
        return tr("Synced", "sync status of the file shown in the file details");
    case SyncFileStatus::StatusError:
        return tr("Sync error", "sync status of the file shown in the file details");
    case SyncFileStatus::StatusExcluded:
        return tr("Excluded from sync", "sync status of the file shown in the file details");
    default:
        return {};
    }
}

void FileDetails::slotFileStatusChanged(const QString &systemFileName, const SyncFileStatus fileStatus)
{
    if (!_folder || systemFileName != _localPath) {
        return;
    }

    if (fileStatus.tag() == SyncFileStatus::StatusUpToDate || fileStatus.tag() == SyncFileStatus::StatusWarning) {
        refreshFileRecord();
        refreshFileDetails();
    }
    if (fileStatus == _syncStatus) {
        return;
    }
    _syncStatus = fileStatus;
    Q_EMIT syncStatusChanged();
}

QString FileDetails::lockExpireString() const
{
    return _lockExpireString;
}

void FileDetails::updateLockExpireString()
{
    if(!_filelockState._locked) {
        _filelockStateUpdateTimer.stop();
        _lockExpireString = QString();
        Q_EMIT lockExpireStringChanged();
        return;
    }

    if(!_filelockStateUpdateTimer.isActive()) {
        _filelockStateUpdateTimer.start();
    }

    static constexpr auto SECONDS_PER_MINUTE = 60;
    const auto lockExpirationTime = _filelockState._lockTime + _filelockState._lockTimeout;
    const auto remainingTime = QDateTime::currentDateTime().secsTo(QDateTime::fromSecsSinceEpoch(lockExpirationTime));
    const auto remainingTimeInMinutes = static_cast<int>(remainingTime > 0 ? remainingTime / SECONDS_PER_MINUTE : 0);

    _lockExpireString = tr("Locked by %1 - Expires in %2 minute(s)", "remaining time before lock expires", remainingTimeInMinutes).arg(_filelockState._lockOwnerDisplayName).arg(remainingTimeInMinutes);
    Q_EMIT lockExpireStringChanged();
}

bool FileDetails::isFolder() const
{
    return _providerItem.isEmpty() ? _fileInfo.isDir() : _providerItem.value(u"directory"_s).toBool();
}

FileTagModel *FileDetails::fileTagModel() const
{
    return _fileTagModel.get();
}

void FileDetails::updateFileTagModel()
{
    const auto localPath = _fileRecord.path();
    QString serverPath = _folder->remotePathTrailingSlash() + _fileRecord.path();
 
    if (const auto vfsMode = _folder->vfs().mode(); _fileRecord.isVirtualFile() && vfsMode == Vfs::WithSuffix) {
        if (const auto suffix = _folder->vfs().fileSuffix(); !suffix.isEmpty() && serverPath.endsWith(suffix)) {
            serverPath.chop(suffix.length());
        }
    }

    _fileTagModel = std::make_unique<FileTagModel>(serverPath, _folder->accountState()->account());
    Q_EMIT fileTagModelChanged();
}

bool FileDetails::sharingAvailable() const
{
    return _sharingAvailable;
}

} // namespace OCC
