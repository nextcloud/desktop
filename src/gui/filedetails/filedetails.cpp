/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include <QDateTime>
#include <QUrlQuery>

#include "accountstate.h"
#include "filedetails.h"
#include "folderman.h"
#include "syncengine.h"
#include "syncfilestatustracker.h"

namespace OCC {

Q_LOGGING_CATEGORY(lcFileDetails, "nextcloud.gui.filedetails", QtInfoMsg)

namespace
{
// Edge length requested from the server; the image provider scales it down to the displayed size.
constexpr auto thumbnailPixelSize = 256;
}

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

    _folder = FolderMan::instance()->folderForPath(_localPath);
    Q_ASSERT(_folder);
    if (!_folder) {
        qCWarning(lcFileDetails) << "No folder found for path:" << _localPath << "will not load file details.";
        return;
    }

    const auto file = _localPath.mid(_folder->cleanPath().length() + 1);

    auto &fileStatusTracker = _folder->syncEngine().syncFileStatusTracker();
    disconnect(_fileStatusConnection);
    _fileStatusConnection = connect(&fileStatusTracker, &SyncFileStatusTracker::fileStatusChanged, this, &FileDetails::slotFileStatusChanged);
    _syncStatus = fileStatusTracker.fileStatus(file);
    Q_EMIT syncStatusChanged();

    if (!_folder->journalDb()->getFileRecord(file, &_fileRecord)) {
        qCWarning(lcFileDetails) << "Invalid file record for path:"
                                 << _localPath
                                 << "will not load file details.";
    }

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

QString FileDetails::name() const
{
    return _fileInfo.fileName();
}

QString FileDetails::sizeString() const
{
    return _locale.formattedDataSize(_fileInfo.size());
}

QString FileDetails::lastChangedString() const
{
    static constexpr auto secsInMinute = 60;
    static constexpr auto secsInHour = secsInMinute * 60;
    static constexpr auto secsInDay = secsInHour * 24;
    static constexpr auto secsInMonth = secsInDay * 30;
    static constexpr auto secsInYear = secsInMonth * 12;

    const auto elapsedSecs = _fileInfo.lastModified().secsTo(QDateTime::currentDateTime());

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
    if (!_folder || !_fileRecord.isValid() || _fileRecord.isDirectory() || !_folder->accountState()) {
        return {};
    }

    const auto account = _folder->accountState()->account();
    if (!account) {
        return {};
    }

    const auto previewSize = QString::number(thumbnailPixelSize);
    QUrlQuery query;
    query.addQueryItem(QStringLiteral("fileId"), QString::fromUtf8(_fileRecord.numericFileId()));
    query.addQueryItem(QStringLiteral("x"), previewSize);
    query.addQueryItem(QStringLiteral("y"), previewSize);
    query.addQueryItem(QStringLiteral("a"), QStringLiteral("true")); // Keep aspect ratio
    const auto previewUrl = Utility::concatUrlPath(account->url(), QStringLiteral("index.php/core/preview"), query);
    return QStringLiteral("image://tray-image-provider/") + previewUrl.toString();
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
    case SyncFileStatus::StatusNone:
        break;
    }
    return {};
}

void FileDetails::slotFileStatusChanged(const QString &systemFileName, const SyncFileStatus fileStatus)
{
    if (systemFileName != _localPath || fileStatus == _syncStatus) {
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
    return _fileInfo.isDir();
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
