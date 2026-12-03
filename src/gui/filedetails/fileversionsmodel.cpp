/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "fileversionsmodel.h"

#include "accountstate.h"
#include "common/syncjournalfilerecord.h"
#include "common/utility.h"
#include "folder.h"
#include "folderman.h"
#include "networkjobs.h"
#include "propagateremotemove.h"

#include <QFileInfo>
#include <QLocale>
#include <QLoggingCategory>

#include <algorithm>

namespace OCC
{

Q_LOGGING_CATEGORY(lcFileVersionsModel, "nextcloud.gui.fileversionsmodel", QtInfoMsg)

namespace
{
constexpr auto versionsDavPathC = "remote.php/dav/versions/";
constexpr auto versionsCollectionC = "/versions/";
constexpr auto restoreTargetC = "/restore/target";
constexpr auto lastModifiedPropertyC = "getlastmodified";
constexpr auto contentLengthPropertyC = "getcontentlength";
constexpr auto versionLabelPropertyC = "version-label";
constexpr auto versionAuthorPropertyC = "version-author";
constexpr auto nextcloudNamespaceC = "http://nextcloud.org/ns:";

QString versionsHomePath(const AccountPtr &account)
{
    return QString::fromLatin1(versionsDavPathC) + account->davUser();
}
}

FileVersionsModel::FileVersionsModel(QObject *parent)
    : QAbstractListModel(parent)
{
}

int FileVersionsModel::rowCount(const QModelIndex &parent) const
{
    if (parent.isValid()) {
        return 0;
    }
    return _versions.size();
}

QVariant FileVersionsModel::data(const QModelIndex &index, int role) const
{
    if (!checkIndex(index, QAbstractItemModel::CheckIndexOption::IndexIsValid | QAbstractItemModel::CheckIndexOption::ParentIsInvalid)) {
        return {};
    }

    const auto &version = _versions.at(index.row());
    switch (role) {
    case Qt::DisplayRole:
    case ModifiedTextRole:
        return QLocale().toString(version.modified.toLocalTime(), QLocale::ShortFormat);
    case SizeTextRole:
        return version.size >= 0 ? Utility::octetsToString(version.size) : QString();
    case AuthorRole: {
        const auto currentAccount = account();
        if (currentAccount && !version.author.isEmpty() && version.author == currentAccount->davUser()) {
            //: Shown as the author of a file version the current user created
            return tr("You");
        }
        return version.author;
    }
    case LabelRole:
        return version.label;
    case IsCurrentRole:
        return isCurrentVersion(version);
    default:
        return {};
    }
}

QHash<int, QByteArray> FileVersionsModel::roleNames() const
{
    auto roles = QAbstractListModel::roleNames();
    roles[ModifiedTextRole] = "modifiedText";
    roles[SizeTextRole] = "sizeText";
    roles[AuthorRole] = "author";
    roles[LabelRole] = "label";
    roles[IsCurrentRole] = "isCurrent";
    return roles;
}

QString FileVersionsModel::localPath() const
{
    return _localPath;
}

void FileVersionsModel::setLocalPath(const QString &localPath)
{
    if (localPath == _localPath) {
        return;
    }

    if (_folder) {
        disconnect(_folder, nullptr, this, nullptr);
    }

    _localPath = localPath;
    _folder = FolderMan::instance()->folderForPath(_localPath);
    _folderRelativePath = _folder ? _localPath.mid(_folder->cleanPath().length() + 1) : QString();
    if (_folder) {
        connect(_folder, &Folder::syncStarted, this, [this] {
            if (_restoreSyncState == RestoreSyncState::WaitingForSync) {
                _restoreSyncState = RestoreSyncState::Syncing;
            }
        });
        connect(_folder, &Folder::syncFinished, this, [this] {
            if (_restoreSyncState != RestoreSyncState::Syncing) {
                return;
            }
            _restoreSyncState = RestoreSyncState::Idle;
            setStatusMessage({});
            reload();
        });
    }
    Q_EMIT localPathChanged();

    reload();
}

QString FileVersionsModel::fileName() const
{
    return QFileInfo(_localPath).fileName();
}

bool FileVersionsModel::busy() const
{
    return _busy;
}

bool FileVersionsModel::canRestore() const
{
    return _canRestore;
}

QString FileVersionsModel::errorMessage() const
{
    return _errorMessage;
}

QString FileVersionsModel::statusMessage() const
{
    return _statusMessage;
}

QList<FileVersionsModel::FileVersion> FileVersionsModel::versions() const
{
    return _versions;
}

QUrl FileVersionsModel::versionsUrl(const AccountPtr &account, const QByteArray &numericFileId)
{
    return Utility::concatUrlPath(account->url(), versionsHomePath(account) + QLatin1String(versionsCollectionC) + QString::fromUtf8(numericFileId));
}

QString FileVersionsModel::restoreDestination(const AccountPtr &account)
{
    return Utility::concatUrlPath(account->url(), versionsHomePath(account) + QLatin1String(restoreTargetC)).path();
}

std::optional<FileVersionsModel::FileVersion>
FileVersionsModel::versionFromPropfindEntry(const QString &collectionPath, const QString &href, const QMap<QString, QString> &properties)
{
    auto parentPath = collectionPath;
    if (!parentPath.endsWith(QLatin1Char('/'))) {
        parentPath += QLatin1Char('/');
    }
    if (!href.startsWith(parentPath)) {
        return {};
    }

    const auto versionId = href.mid(parentPath.size());
    if (versionId.isEmpty() || versionId.contains(QLatin1Char('/'))) {
        return {};
    }

    auto lastModified = properties.value(QLatin1String(lastModifiedPropertyC));
    lastModified.replace(QLatin1String("GMT"), QLatin1String("+0000"));
    const auto modified = QDateTime::fromString(lastModified, Qt::RFC2822Date);
    if (!modified.isValid()) {
        qCWarning(lcFileVersionsModel) << "Ignoring version" << versionId << "without a valid modification date";
        return {};
    }

    FileVersion version;
    version.versionId = versionId;
    version.modified = modified;
    auto sizeIsValid = false;
    const auto size = properties.value(QLatin1String(contentLengthPropertyC)).toLongLong(&sizeIsValid);
    version.size = sizeIsValid && size >= 0 ? size : -1;
    version.author = properties.value(QLatin1String(versionAuthorPropertyC));
    version.label = properties.value(QLatin1String(versionLabelPropertyC));
    return version;
}

void FileVersionsModel::reload()
{
    if (_busy) {
        return;
    }

    setErrorMessage({});
    setCanRestore(false);
    _numericFileId.clear();

    const auto currentAccount = account();
    if (!currentAccount) {
        resetVersions({});
        setErrorMessage(tr("This file is not in a synchronized folder."));
        return;
    }

    SyncJournalFileRecord record;
    if (!_folder->journalDb()->getFileRecord(_folderRelativePath, &record) || !record.isValid() || record.isDirectory()) {
        resetVersions({});
        setErrorMessage(tr("This file has not been synchronized yet."));
        return;
    }

    _numericFileId = record.numericFileId();
    _syncedModtime = record._modtime;
    setCanRestore(record._remotePerm.isNull() || record._remotePerm.hasPermission(RemotePermissions::CanWrite));

    if (!currentAccount->capabilities().filesVersioningAvailable()) {
        resetVersions({});
        setErrorMessage(tr("The server does not keep versions of files."));
        return;
    }

    if (!_folder->accountState()->isConnected()) {
        resetVersions({});
        setErrorMessage(tr("The account is offline."));
        return;
    }

    if (_numericFileId.isEmpty()) {
        resetVersions({});
        setErrorMessage(tr("This file has not been synchronized yet."));
        return;
    }

    setBusy(true);

    const auto url = versionsUrl(currentAccount, _numericFileId);
    const auto collectionPath = url.path();
    auto job = new LsColJob(currentAccount, url);
    job->setProperties({
        QByteArrayLiteral("getlastmodified"),
        QByteArrayLiteral("getcontentlength"),
        QByteArray(nextcloudNamespaceC) + versionLabelPropertyC,
        QByteArray(nextcloudNamespaceC) + versionAuthorPropertyC,
    });

    auto versions = std::make_shared<QList<FileVersion>>();
    connect(job, &LsColJob::directoryListingIterated, this, [versions, collectionPath](const QString &href, const QMap<QString, QString> &properties) {
        if (const auto version = versionFromPropfindEntry(collectionPath, href, properties)) {
            versions->append(*version);
        }
    });
    connect(job, &LsColJob::finishedWithoutError, this, [this, versions] {
        slotListingFinished(*versions);
    });
    connect(job, &LsColJob::finishedWithError, this, &FileVersionsModel::slotListingFailed);
    job->start();
}

void FileVersionsModel::restoreVersion(int row)
{
    if (_busy || row < 0 || row >= _versions.size()) {
        return;
    }

    const auto version = _versions.at(row);
    const auto currentAccount = account();
    if (!currentAccount || !_canRestore || isCurrentVersion(version) || _numericFileId.isEmpty()) {
        qCWarning(lcFileVersionsModel) << "Not restoring version" << version.versionId << "of" << _localPath;
        return;
    }

    setErrorMessage({});
    setStatusMessage({});
    setBusy(true);

    const auto versionUrl = Utility::concatUrlPath(versionsUrl(currentAccount, _numericFileId), version.versionId);
    auto job = new MoveJob(currentAccount, versionUrl, restoreDestination(currentAccount), {}, this);
    connect(job, &MoveJob::finishedSignal, this, [this, job] {
        setBusy(false);

        if (job->reply()->error() != QNetworkReply::NoError) {
            qCWarning(lcFileVersionsModel) << "Restoring a version of" << _localPath << "failed:" << job->errorString();
            //: %1 is the error message returned by the server or the network layer
            setErrorMessage(tr("The version could not be restored: %1").arg(job->errorString()));
            return;
        }

        qCInfo(lcFileVersionsModel) << "Restored a version of" << _localPath;
        if (_folder) {
            _restoreSyncState = RestoreSyncState::WaitingForSync;
            _folder->journalDb()->schedulePathForRemoteDiscovery(_folderRelativePath);
            FolderMan::instance()->scheduleFolder(_folder);
        }
        setStatusMessage(tr("The version was restored. The file is updated with the next synchronization."));
        Q_EMIT versionRestored();
    });
    job->start();
}

void FileVersionsModel::setBusy(bool busy)
{
    if (busy == _busy) {
        return;
    }
    _busy = busy;
    Q_EMIT busyChanged();
}

void FileVersionsModel::setCanRestore(bool canRestore)
{
    if (canRestore == _canRestore) {
        return;
    }
    _canRestore = canRestore;
    Q_EMIT canRestoreChanged();
}

void FileVersionsModel::setErrorMessage(const QString &message)
{
    if (message == _errorMessage) {
        return;
    }
    _errorMessage = message;
    Q_EMIT errorMessageChanged();
}

void FileVersionsModel::setStatusMessage(const QString &message)
{
    if (message == _statusMessage) {
        return;
    }
    _statusMessage = message;
    Q_EMIT statusMessageChanged();
}

void FileVersionsModel::resetVersions(const QList<FileVersion> &versions)
{
    beginResetModel();
    _versions = versions;
    endResetModel();
}

AccountPtr FileVersionsModel::account() const
{
    if (!_folder || !_folder->accountState()) {
        return {};
    }
    return _folder->accountState()->account();
}

bool FileVersionsModel::isCurrentVersion(const FileVersion &version) const
{
    return version.modified.toSecsSinceEpoch() == _syncedModtime;
}

void FileVersionsModel::slotListingFinished(const QList<FileVersion> &versions)
{
    auto sortedVersions = versions;
    std::stable_sort(sortedVersions.begin(), sortedVersions.end(), [](const FileVersion &lhs, const FileVersion &rhs) {
        return lhs.modified > rhs.modified;
    });
    resetVersions(sortedVersions);
    setBusy(false);
}

void FileVersionsModel::slotListingFailed(QNetworkReply *reply)
{
    const auto error = reply ? networkReplyErrorString(*reply) : QString();
    qCWarning(lcFileVersionsModel) << "Listing the versions of" << _localPath << "failed:" << error;
    resetVersions({});
    //: %1 is the error message returned by the server or the network layer
    setErrorMessage(tr("The versions could not be loaded: %1").arg(error));
    setBusy(false);
}

}
