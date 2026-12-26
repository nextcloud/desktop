/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "shellextensionsserver.h"
#include "account.h"
#include "accountstate.h"
#include "boundedthumbnailjob.h"
#include "common/shellextensionutils.h"
#include "folder.h"
#include "folderman.h"
#include <QDateTime>
#include <QDir>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QJsonParseError>
#include <QLocalSocket>
#include <QTimer>
#include <QUrlQuery>
#include <algorithm>
#include <chrono>
#include <libsync/vfs/cfapi/shellext/configvfscfapishellext.h>
#include <limits>
#include <memory>

using namespace Qt::StringLiterals;

namespace
{
constexpr auto isSharedInvalidationInterval = 2 * 60 * 1000; // 2 minutes, so we don't make fetch sharees requests too often
constexpr auto defaultMaxConcurrentThumbnailRequests = 4;
constexpr auto defaultMaxPendingThumbnailRequests = 64;
constexpr auto maxThumbnailDimension = 2048;
constexpr auto defaultMaxThumbnailResponseBytes = qint64{4} * 1024 * 1024;
constexpr auto defaultThumbnailRequestDeadlineMs = qint64{10000};
constexpr auto incomingRequestReadTimeoutMs = 5000;
constexpr auto peerCloseTimeoutMs = 5000;
constexpr auto maxIncomingMessageBytes = qint64{64} * 1024;
constexpr auto thumbnailRequestTimeoutMs = 10000;
constexpr auto davMinPaddedFileIdDigits = 8;

#ifdef Q_OS_WIN
constexpr auto pathCaseSensitivity = Qt::CaseInsensitive;
#else
constexpr auto pathCaseSensitivity = Qt::CaseSensitive;
#endif

qint64 steadyNowMs()
{
    return std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now().time_since_epoch()).count();
}

QString normalizedFolderPrefix(const QString &folderPath)
{
    auto normalized = QDir::fromNativeSeparators(folderPath);
    if (!normalized.isEmpty() && !normalized.endsWith('/'_L1)) {
        normalized.append('/'_L1);
    }
    return normalized;
}

QString trimEdgeSlashes(QString path)
{
    while (path.startsWith('/'_L1)) {
        path.remove(0, 1);
    }
    while (path.endsWith('/'_L1)) {
        path.chop(1);
    }
    return path;
}

QString parentDirectoryPath(const QString &relativePath)
{
    const auto lastSlash = relativePath.lastIndexOf('/'_L1);
    return lastSlash > 0 ? relativePath.left(lastSlash) : QString{};
}

QString buildRemoteParentPath(const QString &folderRemotePath, const QString &relativeParentDir)
{
    const auto remoteRoot = trimEdgeSlashes(folderRemotePath);
    const auto relParent = trimEdgeSlashes(relativeParentDir);
    if (remoteRoot.isEmpty()) {
        return relParent.isEmpty() ? "/"_L1 : QString{'/'_L1 + relParent};
    }
    if (relParent.isEmpty()) {
        return QString{'/'_L1 + remoteRoot};
    }
    return QString{'/'_L1 + remoteRoot + '/'_L1 + relParent};
}

QString mapDavHrefToFolderRelativePath(const OCC::Folder *folder, const QString &davHref)
{
    if (!folder || !folder->accountState() || !folder->accountState()->account()) {
        return {};
    }

    const auto account = folder->accountState()->account();
    const auto urlBasePath = trimEdgeSlashes(account->url().path());
    const auto davRoot = trimEdgeSlashes(account->davPathRoot());
    const auto fullDavPrefix = urlBasePath.isEmpty() ? davRoot : QString{urlBasePath + '/'_L1 + davRoot};

    auto path = trimEdgeSlashes(davHref);
    if (!fullDavPrefix.isEmpty()) {
        if (path == fullDavPrefix) {
            return {};
        }
        if (path.startsWith(fullDavPrefix + '/'_L1)) {
            path = path.mid(fullDavPrefix.size() + 1);
        }
    }

    const auto remoteRoot = trimEdgeSlashes(folder->remotePath());
    if (!remoteRoot.isEmpty()) {
        if (path == remoteRoot) {
            return {};
        }
        if (!path.startsWith(remoteRoot + '/'_L1)) {
            return {};
        }
        path = path.mid(remoteRoot.size() + 1);
    }

    return path;
}

QVariantMap composeCustomStateReplyFromRecord(const OCC::SyncJournalFileRecord &record)
{
    auto states = QVariantList{};
    if (record._lockstate._locked) {
        states.push_back(QString(CUSTOM_STATE_ICON_LOCKED_INDEX).toInt() - QString(CUSTOM_STATE_ICON_INDEX_OFFSET).toInt());
    }
    if (record._isShared) {
        states.push_back(QString(CUSTOM_STATE_ICON_SHARED_INDEX).toInt() - QString(CUSTOM_STATE_ICON_INDEX_OFFSET).toInt());
    }
    return QVariantMap{{VfsShellExtensions::Protocol::CustomStateDataKey, QVariantMap{{VfsShellExtensions::Protocol::CustomStateStatesKey, states}}}};
}
}

namespace OCC
{

Q_LOGGING_CATEGORY(lcShellExtServer, "nextcloud.gui.shellextensions.server", QtInfoMsg)

ShellExtensionsServer::ShellExtensionsServer(QObject *parent)
    : QObject(parent)
{
    _isSharedInvalidationInterval = isSharedInvalidationInterval;
    _maxConcurrentThumbnailRequests = defaultMaxConcurrentThumbnailRequests;
    _maxPendingThumbnailRequests = defaultMaxPendingThumbnailRequests;
    _maxThumbnailResponseBytes = defaultMaxThumbnailResponseBytes;
    _thumbnailRequestDeadlineMs = defaultThumbnailRequestDeadlineMs;
    _localServer.listen(VfsShellExtensions::serverNameForApplicationNameDefault());
    connect(&_localServer, &QLocalServer::newConnection, this, &ShellExtensionsServer::slotNewConnection);
}

ShellExtensionsServer::~ShellExtensionsServer()
{
    _isShuttingDown = true;

    if (_localServer.isListening()) {
        _localServer.close();
    }

    const auto runningLsColJobs = std::move(_runningLsColJobs);
    _runningLsColJobs.clear();
    for (const auto &entry : runningLsColJobs) {
        if (entry.job) {
            entry.job->disconnect(this);
            if (auto *const activeReply = entry.job->reply(); activeReply && activeReply->isRunning()) {
                activeReply->abort();
            }
        }
    }

    _pendingThumbnailRequests.clear();

    const auto activeThumbnailJobs = std::move(_activeThumbnailJobs);
    _activeThumbnailJobs.clear();
    for (const auto &job : activeThumbnailJobs) {
        if (job) {
            job->disconnect(this);
            if (auto *const activeReply = job->reply(); activeReply && activeReply->isRunning()) {
                activeReply->abort();
            }
        }
    }

    // Disconnect and dispose all accepted sockets while server members are still alive;
    // on Windows, destroying a connected QLocalSocket can synchronously emit disconnected().
    const auto sockets = _localServer.findChildren<QLocalSocket *>(Qt::FindDirectChildrenOnly);
    for (auto *const socket : sockets) {
        socket->disconnect(this);
        socket->abort();
        delete socket;
    }
}

QString ShellExtensionsServer::getFetchThumbnailPath()
{
    return QStringLiteral("/index.php/core/preview");
}

void ShellExtensionsServer::setIsSharedInvalidationInterval(qint64 interval)
{
    _isSharedInvalidationInterval = interval;
}

void ShellExtensionsServer::setMaxConcurrentThumbnailRequests(int maxConcurrent)
{
    _maxConcurrentThumbnailRequests = qMax(1, maxConcurrent);
}

void ShellExtensionsServer::setMaxPendingThumbnailRequests(int maxPending)
{
    _maxPendingThumbnailRequests = qMax(1, maxPending);
}

void ShellExtensionsServer::setMaxThumbnailResponseBytes(qint64 maxBytes)
{
    _maxThumbnailResponseBytes = qMax<qint64>(1, maxBytes);
}

void ShellExtensionsServer::setThumbnailRequestDeadlineMs(qint64 deadlineMs)
{
    _thumbnailRequestDeadlineMs = qMax<qint64>(50, deadlineMs);
}

void ShellExtensionsServer::sendJsonMessageWithVersion(QLocalSocket *socket, const QVariantMap &message)
{
    if (!socket || socket->state() != QLocalSocket::ConnectedState) {
        return;
    }

    socket->write(VfsShellExtensions::Protocol::createJsonMessage(message));
}

void ShellExtensionsServer::sendEmptyDataAndCloseSession(QLocalSocket *socket)
{
    sendJsonMessageWithVersion(socket, QVariantMap{});
    closeSession(socket);
}

void ShellExtensionsServer::closeSession(QLocalSocket *socket)
{
    if (!socket) {
        return;
    }

    if (socket->state() == QLocalSocket::UnconnectedState) {
        socket->deleteLater();
        return;
    }

    // Let the client close the pipe after reading the full JSON reply so Windows
    // DisconnectNamedPipe() cannot discard unread trailing bytes; enforce a fallback deadline.
    const auto socketPtr = QPointer<QLocalSocket>{socket};
    auto *const peerCloseTimer = new QTimer(socket);
    peerCloseTimer->setSingleShot(true);
    peerCloseTimer->setInterval(peerCloseTimeoutMs);
    connect(peerCloseTimer, &QTimer::timeout, socket, [socketPtr]() {
        if (!socketPtr) {
            return;
        }
        if (socketPtr->state() != QLocalSocket::UnconnectedState) {
            socketPtr->abort();
        }
    });
    peerCloseTimer->start();
}

QString ShellExtensionsServer::findFolderAliasForPath(const QString &itemPath)
{
    const auto normalizedItemPath = QDir::fromNativeSeparators(itemPath);
    for (const auto *const folder : FolderMan::instance()->map()) {
        const auto folderPrefix = normalizedFolderPrefix(folder->path());
        if (!folderPrefix.isEmpty() && normalizedItemPath.startsWith(folderPrefix, pathCaseSensitivity)) {
            return folder->alias();
        }
    }
    return {};
}

QString ShellExtensionsServer::relativePathForFolder(const Folder *folder, const QString &itemPath)
{
    if (!folder) {
        return {};
    }

    const auto folderPrefix = normalizedFolderPrefix(folder->path());
    const auto normalizedItemPath = QDir::fromNativeSeparators(itemPath);
    if (folderPrefix.isEmpty() || !normalizedItemPath.startsWith(folderPrefix, pathCaseSensitivity)) {
        return {};
    }

    return normalizedItemPath.mid(folderPrefix.size());
}

QByteArray ShellExtensionsServer::resolveNumericFileId(const Folder *folder, const SyncJournalFileRecord &record)
{
    if (folder) {
        const auto instanceId = folder->rootFileIdInstanceId();
        if (!instanceId.isEmpty() && record._fileId.size() > instanceId.size() && record._fileId.endsWith(instanceId)) {
            const auto candidate = record._fileId.chopped(instanceId.size());
            const auto allDigits = std::all_of(candidate.cbegin(), candidate.cend(), [](char ch) {
                return ch >= '0' && ch <= '9';
            });
            if (!candidate.isEmpty() && allDigits) {
                return candidate;
            }
        }
    }

    const auto prefix = record.numericFileId();
    // DAV pads numeric file IDs to at least 8 digits, so any >8-digit prefix is ambiguous without a
    // persisted rootFileIdInstanceId (e.g., 12345678 + 1abcde vs 123456781 + abcde, or 00021543 + 12345abcde).
    // Defer until discovery persists rootFileIdInstanceId rather than requesting a wrong preview ID.
    if (prefix.size() > davMinPaddedFileIdDigits) {
        return {};
    }

    return prefix;
}

void ShellExtensionsServer::processCustomStateRequest(QLocalSocket *socket, const CustomStateRequestInfo &customStateRequestInfo)
{
    if (_isShuttingDown || !customStateRequestInfo.isValid()) {
        sendEmptyDataAndCloseSession(socket);
        return;
    }

    const auto folder = FolderMan::instance()->folder(customStateRequestInfo.folderAlias);
    if (!folder) {
        sendEmptyDataAndCloseSession(socket);
        return;
    }

    const auto filePathRelative = relativePathForFolder(folder, customStateRequestInfo.path);

    auto record = SyncJournalFileRecord{};
    if (filePathRelative.isEmpty() || !folder->journalDb()->getFileRecord(filePathRelative, &record) || !record.isValid() || record.path().isEmpty()) {
        qCWarning(lcShellExtServer) << "Record not found in SyncJournal for: " << filePathRelative;
        sendEmptyDataAndCloseSession(socket);
        return;
    }

    if (QDateTime::currentMSecsSinceEpoch() - record._lastShareStateFetchedTimestamp < _isSharedInvalidationInterval) {
        qCInfo(lcShellExtServer) << record.path() << " record._lastShareStateFetchedTimestamp has less than " << _isSharedInvalidationInterval
                                 << " ms difference with QDateTime::currentMSecsSinceEpoch(). Returning data from SyncJournal.";
        sendJsonMessageWithVersion(socket, composeCustomStateReplyFromRecord(record));
        closeSession(socket);
        return;
    }

    const auto canonicalRelativePath = record.path();
    const auto relativeParentDir = parentDirectoryPath(canonicalRelativePath);
    const auto folderAlias = customStateRequestInfo.folderAlias;
    const auto jobKey = qMakePair(folderAlias, relativeParentDir);
    const auto socketPtr = QPointer<QLocalSocket>{socket};

    if (const auto existingIt = _runningLsColJobs.find(jobKey); existingIt != _runningLsColJobs.end()) {
        qCInfo(lcShellExtServer) << "Joining running LsColJob for folder" << folderAlias << "path:" << relativeParentDir;
        const auto existingJobId = existingIt->jobId;
        existingIt->waiters.append(CustomStateWaiter{socketPtr, canonicalRelativePath});
        connect(socket, &QLocalSocket::disconnected, this, [this, jobKey, existingJobId, socketPtr]() {
            if (_isShuttingDown) {
                return;
            }
            const auto it = _runningLsColJobs.find(jobKey);
            if (it == _runningLsColJobs.end() || it->jobId != existingJobId) {
                return;
            }
            it->waiters.erase(std::remove_if(it->waiters.begin(),
                                             it->waiters.end(),
                                             [&socketPtr](const CustomStateWaiter &waiter) {
                                                 return !waiter.socket || waiter.socket == socketPtr;
                                             }),
                              it->waiters.end());
        });
        return;
    }

    if (!folder->accountState() || !folder->accountState()->account()) {
        sendEmptyDataAndCloseSession(socket);
        return;
    }

    const auto lsColRemotePath = buildRemoteParentPath(folder->remotePath(), relativeParentDir);
    auto *const lsColJob = new LsColJob(folder->accountState()->account(), lsColRemotePath);
    lsColJob->setProperties({QByteArrayLiteral("http://owncloud.org/ns:share-types"),
                             QByteArrayLiteral("http://owncloud.org/ns:permissions"),
                             QByteArrayLiteral("http://nextcloud.org/ns:is-mount-root")});

    const auto jobId = ++_nextLsColJobId;
    _runningLsColJobs.insert(jobKey, RunningLsColJob{jobId, QPointer<LsColJob>{lsColJob}, {CustomStateWaiter{socketPtr, canonicalRelativePath}}});

    connect(socket, &QLocalSocket::disconnected, this, [this, jobKey, jobId, socketPtr]() {
        if (_isShuttingDown) {
            return;
        }
        const auto it = _runningLsColJobs.find(jobKey);
        if (it == _runningLsColJobs.end() || it->jobId != jobId) {
            return;
        }
        it->waiters.erase(std::remove_if(it->waiters.begin(),
                                         it->waiters.end(),
                                         [&socketPtr](const CustomStateWaiter &waiter) {
                                             return !waiter.socket || waiter.socket == socketPtr;
                                         }),
                          it->waiters.end());
    });

    connect(lsColJob,
            &LsColJob::directoryListingIterated,
            this,
            [this, folderAlias, relativeParentDir](const QString &name, const QMap<QString, QString> &properties) {
                if (_isShuttingDown) {
                    return;
                }

                const auto currentFolder = FolderMan::instance()->folder(folderAlias);
                if (!currentFolder) {
                    qCWarning(lcShellExtServer) << "No folder found for folderAlias: " << folderAlias;
                    return;
                }

                const auto mappedRelativePath = mapDavHrefToFolderRelativePath(currentFolder, name);
                if (mappedRelativePath.isEmpty() || mappedRelativePath == relativeParentDir) {
                    return;
                }

                auto entryRecord = SyncJournalFileRecord{};
                if (!currentFolder->journalDb()->getFileRecord(mappedRelativePath, &entryRecord) || !entryRecord.isValid()) {
                    return;
                }

                const auto isIncomingShare = properties.contains(QStringLiteral("permissions"))
                    && RemotePermissions::fromServerString(properties.value(QStringLiteral("permissions"))).hasPermission(OCC::RemotePermissions::IsShared);
                const auto sharedByMe = !properties.value(QStringLiteral("share-types")).isEmpty();

                entryRecord._sharedByMe = sharedByMe;
                entryRecord._isShared = isIncomingShare || sharedByMe;
                entryRecord._lastShareStateFetchedTimestamp = QDateTime::currentMSecsSinceEpoch();

                if (!currentFolder->journalDb()->setFileRecord(entryRecord)) {
                    qCWarning(lcShellExtServer) << "Could not set file record for path: " << entryRecord._path;
                }
            });

    connect(lsColJob, &LsColJob::finishedWithError, this, [this, jobKey, jobId](QNetworkReply *reply) {
        const auto httpCode = reply ? reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt() : 0;
        if (reply) {
            qCWarning(lcShellExtServer) << "LSCOL job error" << reply->errorString() << httpCode << reply->error();
        }
        completeCustomStateJob(jobKey, jobId);
    });

    connect(lsColJob, &LsColJob::finishedWithoutError, this, [this, jobKey, jobId]() {
        completeCustomStateJob(jobKey, jobId);
    });

    connect(lsColJob, &QObject::destroyed, this, [this, jobKey, jobId]() {
        completeCustomStateJob(jobKey, jobId);
    });

    lsColJob->start();
}

void ShellExtensionsServer::completeCustomStateJob(const QPair<QString, QString> &jobKey, quint64 jobId)
{
    if (_isShuttingDown) {
        return;
    }

    const auto it = _runningLsColJobs.find(jobKey);
    if (it == _runningLsColJobs.end() || it->jobId != jobId) {
        return;
    }

    const auto waiters = std::move(it->waiters);
    _runningLsColJobs.erase(it);

    const auto folder = FolderMan::instance()->folder(jobKey.first);
    for (const auto &waiter : waiters) {
        if (!waiter.socket || waiter.socket->state() != QLocalSocket::ConnectedState) {
            continue;
        }

        auto record = SyncJournalFileRecord{};
        if (!folder || !folder->journalDb()->getFileRecord(waiter.relativeFilePath, &record) || !record.isValid()) {
            qCWarning(lcShellExtServer) << "Record not found in SyncJournal for: " << waiter.relativeFilePath;
            sendEmptyDataAndCloseSession(waiter.socket);
            continue;
        }

        qCInfo(lcShellExtServer) << "Sending reply from LsColJob for socket: " << waiter.socket->socketDescriptor() << " and record: " << record.path();
        sendJsonMessageWithVersion(waiter.socket, composeCustomStateReplyFromRecord(record));
        closeSession(waiter.socket);
    }
}

void ShellExtensionsServer::processThumbnailRequest(QLocalSocket *socket, const ThumbnailRequestInfo &thumbnailRequestInfo)
{
    if (_isShuttingDown || !thumbnailRequestInfo.isValid()) {
        sendEmptyDataAndCloseSession(socket);
        return;
    }

    if (thumbnailRequestInfo.size.width() <= 0 || thumbnailRequestInfo.size.height() <= 0 || thumbnailRequestInfo.size.width() > maxThumbnailDimension
        || thumbnailRequestInfo.size.height() > maxThumbnailDimension) {
        sendEmptyDataAndCloseSession(socket);
        return;
    }

    if (_pendingThumbnailRequests.size() >= _maxPendingThumbnailRequests) {
        _pendingThumbnailRequests.erase(std::remove_if(_pendingThumbnailRequests.begin(),
                                                       _pendingThumbnailRequests.end(),
                                                       [](const PendingThumbnailRequest &entry) {
                                                           return !entry.socket || entry.socket->state() != QLocalSocket::ConnectedState;
                                                       }),
                                        _pendingThumbnailRequests.end());
    }

    if (_pendingThumbnailRequests.size() >= _maxPendingThumbnailRequests) {
        qCWarning(lcShellExtServer) << "Thumbnail request queue limit reached; rejecting request for" << thumbnailRequestInfo.path;
        sendEmptyDataAndCloseSession(socket);
        return;
    }

    const auto folder = FolderMan::instance()->folder(thumbnailRequestInfo.folderAlias);
    if (!folder) {
        sendEmptyDataAndCloseSession(socket);
        return;
    }

    const auto filePathRelative = relativePathForFolder(folder, thumbnailRequestInfo.path);

    auto record = SyncJournalFileRecord{};
    if (filePathRelative.isEmpty() || !folder->journalDb()->getFileRecord(filePathRelative, &record) || !record.isValid() || record.isDirectory()) {
        sendEmptyDataAndCloseSession(socket);
        return;
    }

    const auto numericFileId = resolveNumericFileId(folder, record);
    if (numericFileId.isEmpty()) {
        sendEmptyDataAndCloseSession(socket);
        return;
    }

    const auto socketPtr = QPointer<QLocalSocket>{socket};
    const auto deadlineMs = steadyNowMs() + _thumbnailRequestDeadlineMs;
    auto *const queuedDeadlineTimer = new QTimer(socket);
    queuedDeadlineTimer->setSingleShot(true);
    queuedDeadlineTimer->setInterval(static_cast<int>(qMin<qint64>(_thumbnailRequestDeadlineMs, std::numeric_limits<int>::max())));
    connect(queuedDeadlineTimer, &QTimer::timeout, this, [this, socketPtr]() {
        if (_isShuttingDown || !socketPtr || socketPtr->state() != QLocalSocket::ConnectedState) {
            return;
        }
        auto removedFromQueue = false;
        for (auto i = _pendingThumbnailRequests.size() - 1; i >= 0; --i) {
            if (_pendingThumbnailRequests.at(i).socket == socketPtr) {
                _pendingThumbnailRequests.removeAt(i);
                removedFromQueue = true;
            }
        }
        if (removedFromQueue) {
            sendEmptyDataAndCloseSession(socketPtr);
        }
    });
    queuedDeadlineTimer->start();

    _pendingThumbnailRequests.enqueue(PendingThumbnailRequest{socketPtr, thumbnailRequestInfo, numericFileId, deadlineMs});
    drainThumbnailQueue();
}

void ShellExtensionsServer::drainThumbnailQueue()
{
    if (_isShuttingDown) {
        return;
    }

    while (_activeThumbnailJobs.size() < _maxConcurrentThumbnailRequests && !_pendingThumbnailRequests.isEmpty()) {
        const auto request = _pendingThumbnailRequests.dequeue();
        if (!request.socket || request.socket->state() != QLocalSocket::ConnectedState) {
            continue;
        }

        const auto remainingDeadlineMs = request.deadlineMs - steadyNowMs();
        if (remainingDeadlineMs <= 0) {
            sendEmptyDataAndCloseSession(request.socket);
            continue;
        }

        const auto folder = FolderMan::instance()->folder(request.info.folderAlias);
        if (!folder || !folder->accountState() || !folder->accountState()->account()) {
            sendEmptyDataAndCloseSession(request.socket);
            continue;
        }

        auto queryItems = QUrlQuery{};
        queryItems.addQueryItem("fileId"_L1, QString::fromUtf8(request.numericFileId));
        queryItems.addQueryItem("x"_L1, QString::number(request.info.size.width()));
        queryItems.addQueryItem("y"_L1, QString::number(request.info.size.height()));
        queryItems.addQueryItem("a"_L1, "true"_L1); // Keep aspect ratio
        const auto jobUrl = Utility::concatUrlPath(folder->accountState()->account()->url(), getFetchThumbnailPath(), queryItems);
        auto *const job = new BoundedThumbnailJob(folder->accountState()->account(), _maxThumbnailResponseBytes, this);
        job->setTimeout(qMin<qint64>(thumbnailRequestTimeoutMs, remainingDeadlineMs));

        const auto jobId = ++_nextThumbnailJobId;
        _activeThumbnailJobs.insert(jobId, QPointer<SimpleNetworkJob>{job});

        auto *const deadlineTimer = new QTimer(job);
        deadlineTimer->setSingleShot(true);
        deadlineTimer->setInterval(static_cast<int>(qMin<qint64>(remainingDeadlineMs, std::numeric_limits<int>::max())));
        connect(deadlineTimer, &QTimer::timeout, job, [job]() {
            if (auto *const activeReply = job->reply(); activeReply && activeReply->isRunning()) {
                activeReply->abort();
            }
        });
        deadlineTimer->start();

        const auto releaseSlot = [this, jobId]() {
            if (_isShuttingDown) {
                return;
            }
            if (_activeThumbnailJobs.remove(jobId) > 0) {
                drainThumbnailQueue();
            }
        };

        connect(job, &QObject::destroyed, this, releaseSlot);

        const auto socketPtr = request.socket;
        connect(socketPtr, &QLocalSocket::disconnected, job, [job]() {
            if (auto *const activeReply = job->reply(); activeReply && activeReply->isRunning()) {
                activeReply->abort();
            }
        });

        connect(job, &SimpleNetworkJob::finishedSignal, this, [this, job, socketPtr, deadlineMs = request.deadlineMs, releaseSlot](QNetworkReply *reply) {
            if (_isShuttingDown) {
                return;
            }
            if (socketPtr && socketPtr->state() == QLocalSocket::ConnectedState) {
                const auto contentType = reply ? reply->header(QNetworkRequest::ContentTypeHeader).toByteArray() : QByteArray{};
                const auto expired = steadyNowMs() >= deadlineMs;
                if (!reply || expired || job->isOversized() || reply->error() != QNetworkReply::NoError || !contentType.startsWith("image/"_ba)
                    || job->responseData().isEmpty()) {
                    sendEmptyDataAndCloseSession(socketPtr);
                } else {
                    const auto messageReplyWithThumbnail = QVariantMap{{VfsShellExtensions::Protocol::ThumnailProviderDataKey, job->responseData().toBase64()}};
                    sendJsonMessageWithVersion(socketPtr, messageReplyWithThumbnail);
                    closeSession(socketPtr);
                }
            }
            releaseSlot();
        });

        job->startRequest("GET"_ba, jobUrl);
    }
}

void ShellExtensionsServer::slotNewConnection()
{
    if (_isShuttingDown) {
        return;
    }
    while (auto *const socket = _localServer.nextPendingConnection()) {
        handleNewConnection(socket);
    }
}

void ShellExtensionsServer::handleNewConnection(QLocalSocket *socket)
{
    connect(socket, &QLocalSocket::disconnected, socket, &QObject::deleteLater);

    const auto buffer = std::make_shared<QByteArray>();
    const auto handled = std::make_shared<bool>(false);
    auto *const readTimer = new QTimer(socket);
    readTimer->setSingleShot(true);
    readTimer->setInterval(incomingRequestReadTimeoutMs);

    const auto socketPtr = QPointer<QLocalSocket>{socket};
    connect(readTimer, &QTimer::timeout, this, [this, socketPtr, handled]() {
        if (_isShuttingDown || *handled || !socketPtr) {
            return;
        }
        *handled = true;
        qCWarning(lcShellExtServer) << "Timed out waiting for complete request from shell extension";
        sendEmptyDataAndCloseSession(socketPtr);
    });
    readTimer->start();

    const auto processAvailableBytes = [this, socketPtr, buffer, handled, readTimer]() {
        if (_isShuttingDown || *handled || !socketPtr) {
            return;
        }

        buffer->append(socketPtr->readAll());
        if (buffer->size() > maxIncomingMessageBytes) {
            *handled = true;
            readTimer->stop();
            qCWarning(lcShellExtServer) << "Incoming shell extension message exceeded maximum size";
            sendEmptyDataAndCloseSession(socketPtr);
            return;
        }

        if (buffer->isEmpty() || !buffer->endsWith('}')) {
            return;
        }

        auto parseError = QJsonParseError{};
        const auto doc = QJsonDocument::fromJson(*buffer, &parseError);
        if (parseError.error != QJsonParseError::NoError || !doc.isObject()) {
            return;
        }

        *handled = true;
        readTimer->stop();
        handleIncomingMessage(socketPtr, doc.toVariant().toMap());
    };

    connect(socket, &QLocalSocket::readyRead, this, processAvailableBytes);
    if (socket->bytesAvailable() > 0) {
        processAvailableBytes();
    }
}

void ShellExtensionsServer::handleIncomingMessage(QLocalSocket *socket, const QVariantMap &message)
{
    if (!VfsShellExtensions::Protocol::validateProtocolVersion(message)) {
        sendEmptyDataAndCloseSession(socket);
        return;
    }

    if (message.contains(VfsShellExtensions::Protocol::ThumbnailProviderRequestKey)) {
        parseThumbnailRequest(socket, message);
        return;
    } else if (message.contains(VfsShellExtensions::Protocol::CustomStateProviderRequestKey)) {
        parseCustomStateRequest(socket, message);
        return;
    }
    qCWarning(lcShellExtServer) << "Invalid message received from shell extension: " << message;
    sendEmptyDataAndCloseSession(socket);
}

void ShellExtensionsServer::parseCustomStateRequest(QLocalSocket *socket, const QVariantMap &message)
{
    const auto customStateRequestMessage = message.value(VfsShellExtensions::Protocol::CustomStateProviderRequestKey).toMap();
    const auto itemFilePath = QDir::fromNativeSeparators(customStateRequestMessage.value(VfsShellExtensions::Protocol::FilePathKey).toString());

    if (itemFilePath.isEmpty()) {
        sendEmptyDataAndCloseSession(socket);
        return;
    }

    const auto foundFolderAlias = findFolderAliasForPath(itemFilePath);
    if (foundFolderAlias.isEmpty()) {
        sendEmptyDataAndCloseSession(socket);
        return;
    }

    const auto customStateRequestInfo = CustomStateRequestInfo{itemFilePath, foundFolderAlias};
    processCustomStateRequest(socket, customStateRequestInfo);
}

void ShellExtensionsServer::parseThumbnailRequest(QLocalSocket *socket, const QVariantMap &message)
{
    const auto thumbnailRequestMessage = message.value(VfsShellExtensions::Protocol::ThumbnailProviderRequestKey).toMap();
    const auto thumbnailFilePath = QDir::fromNativeSeparators(thumbnailRequestMessage.value(VfsShellExtensions::Protocol::FilePathKey).toString());
    const auto thumbnailFileSize = thumbnailRequestMessage.value(VfsShellExtensions::Protocol::ThumbnailProviderRequestFileSizeKey).toMap();

    if (thumbnailFilePath.isEmpty() || thumbnailFileSize.isEmpty()) {
        sendEmptyDataAndCloseSession(socket);
        return;
    }

    const auto foundFolderAlias = findFolderAliasForPath(thumbnailFilePath);
    if (foundFolderAlias.isEmpty()) {
        sendEmptyDataAndCloseSession(socket);
        return;
    }

    const auto thumbnailRequestInfo = ThumbnailRequestInfo{thumbnailFilePath,
                                                           QSize(thumbnailFileSize.value("width"_L1).toInt(), thumbnailFileSize.value("height"_L1).toInt()),
                                                           foundFolderAlias};
    processThumbnailRequest(socket, thumbnailRequestInfo);
}

} // namespace OCC
