/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "filecommentsmodel.h"

#include "filecommentsprotocol.h"

#include "common/utility.h"
#include "libsync/networkjobs.h"

#include <QBuffer>
#include <QLoggingCategory>
#include <QNetworkReply>
#include <QScopeGuard>

#include <algorithm>

using namespace Qt::StringLiterals;

namespace
{

constexpr auto xmlContentType = "application/xml; charset=utf-8";
constexpr auto jsonContentType = "application/json";

}

namespace OCC
{

Q_LOGGING_CATEGORY(lcFileCommentsModel, "nextcloud.gui.filecommentsmodel", QtInfoMsg)

FileCommentsModel::FileCommentsModel(QObject *parent)
    : QAbstractListModel(parent)
{
}

int FileCommentsModel::rowCount(const QModelIndex &parent) const
{
    return parent.isValid() ? 0 : static_cast<int>(_comments.size());
}

QVariant FileCommentsModel::data(const QModelIndex &index, int role) const
{
    if (!checkIndex(index, CheckIndexOption::IndexIsValid | CheckIndexOption::ParentIsInvalid)) {
        return {};
    }

    const auto &comment = _comments.at(index.row());
    switch (role) {
    case Qt::DisplayRole:
    case MessageRole:
        return comment.displayMessage();
    case AuthorRole:
        return comment.actorDisplayName.isEmpty() ? comment.actorId : comment.actorDisplayName;
    case CreationDateTimeRole:
        return comment.creationDateTime;
    case TimeAgoRole:
        return comment.creationDateTime.isValid() ? Utility::timeAgoInWords(comment.creationDateTime) : QString{};
    case IsUnreadRole:
        return comment.isUnread;
    case MentionsCurrentUserRole:
        return _account && comment.mentionsUser(_account->davUser());
    default:
        return {};
    }
}

QHash<int, QByteArray> FileCommentsModel::roleNames() const
{
    return {
        {AuthorRole, "author"},
        {MessageRole, "message"},
        {CreationDateTimeRole, "creationDateTime"},
        {TimeAgoRole, "timeAgo"},
        {IsUnreadRole, "isUnread"},
        {MentionsCurrentUserRole, "mentionsCurrentUser"},
    };
}

AccountPtr FileCommentsModel::account() const
{
    return _account;
}

QString FileCommentsModel::fileId() const
{
    return _fileId;
}

bool FileCommentsModel::busy() const
{
    return _runningRequests > 0;
}

QString FileCommentsModel::errorMessage() const
{
    return _errorMessage;
}

int FileCommentsModel::unreadCount() const
{
    return static_cast<int>(std::count_if(_comments.cbegin(), _comments.cend(), [](const FileComment &comment) {
        return comment.isUnread;
    }));
}

bool FileCommentsModel::hasOlderComments() const
{
    return _hasOlderComments;
}

void FileCommentsModel::setAccount(const AccountPtr &account)
{
    if (account == _account) {
        return;
    }
    _account = account;
    // Drops the comments of the previous account, including a request still running for them.
    ++_fetchSerial;
    setComments({}, false);
    Q_EMIT accountChanged();
}

void FileCommentsModel::setFileId(const QString &fileId)
{
    if (fileId == _fileId) {
        return;
    }
    _fileId = fileId;
    // Drops the comments of the previous file, including a request still running for them.
    ++_fetchSerial;
    setComments({}, false);
    Q_EMIT fileIdChanged();
}

void FileCommentsModel::refresh()
{
    if (!_account || _fileId.isEmpty()) {
        qCWarning(lcFileCommentsModel) << "Cannot fetch comments without an account and a file ID";
        return;
    }

    if (!_account->capabilities().filesCommentsAvailable()) {
        // The macOS File Provider action is offered without knowing the server capabilities.
        setErrorMessage(tr("This server does not offer comments on files."));
        return;
    }

    const auto fetchSerial = ++_fetchSerial;
    setErrorMessage({});
    const auto job = sendRequest("REPORT", xmlContentType, FileCommentsProtocol::reportRequestBody(FileCommentsProtocol::maxCommentsPerReport));
    connect(job, &SimpleNetworkJob::finishedSignal, this, [this, job, fetchSerial](QNetworkReply *reply) {
        // Finishes after any follow-up request has started, so busy does not flicker.
        const auto finishRequest = qScopeGuard([this] {
            requestFinished();
        });
        if (fetchSerial != _fetchSerial) {
            return;
        }

        if (reply->error() != QNetworkReply::NoError) {
            //: %1 is the error reported by the server or the network
            setErrorMessage(tr("Could not load the comments: %1").arg(job->errorStringParsingBody()));
            return;
        }

        const auto entries = FileCommentsProtocol::parseReportResponse(reply->readAll());
        if (!entries) {
            qCWarning(lcFileCommentsModel) << "Invalid comments response for file" << _fileId;
            setErrorMessage(tr("Could not load the comments: the server sent an invalid response."));
            return;
        }

        QList<FileComment> comments;
        std::copy_if(entries->cbegin(), entries->cend(), std::back_inserter(comments), [](const FileComment &entry) {
            return entry.verb == QLatin1StringView(FileCommentsProtocol::commentVerb);
        });
        setComments(comments, entries->size() >= FileCommentsProtocol::maxCommentsPerReport);

        const auto hasUnreadEntries = std::any_of(entries->cbegin(), entries->cend(), [](const FileComment &entry) {
            return entry.isUnread;
        });
        if (hasUnreadEntries) {
            const auto newestEntry = std::max_element(entries->cbegin(), entries->cend(), [](const FileComment &lhs, const FileComment &rhs) {
                return lhs.creationDateTime < rhs.creationDateTime;
            });
            markAsRead(newestEntry->rawCreationDateTime);
        }
    });
}

void FileCommentsModel::postComment(const QString &message)
{
    const auto trimmedMessage = message.trimmed();
    if (!_account || _fileId.isEmpty() || trimmedMessage.isEmpty()) {
        qCWarning(lcFileCommentsModel) << "Cannot post a comment without an account, a file ID and a message";
        return;
    }

    setErrorMessage({});
    const auto job = sendRequest("POST", jsonContentType, FileCommentsProtocol::postCommentRequestBody(trimmedMessage));
    connect(job, &SimpleNetworkJob::finishedSignal, this, [this, job](QNetworkReply *reply) {
        const auto finishRequest = qScopeGuard([this] {
            requestFinished();
        });
        if (reply->error() != QNetworkReply::NoError) {
            //: %1 is the error reported by the server or the network
            setErrorMessage(tr("Could not post the comment: %1").arg(job->errorStringParsingBody()));
            return;
        }

        Q_EMIT commentPosted();
        refresh();
    });
}

SimpleNetworkJob *FileCommentsModel::sendRequest(const QByteArray &verb, const QByteArray &contentType, const QByteArray &body)
{
    const auto job = new SimpleNetworkJob(_account, this);
    QNetworkRequest request;
    request.setHeader(QNetworkRequest::ContentTypeHeader, contentType);
    const auto requestBody = new QBuffer(job);
    requestBody->setData(body);
    requestBody->open(QIODevice::ReadOnly);
    requestStarted();
    job->startRequest(verb, FileCommentsProtocol::commentsUrl(_account->url(), _fileId), request, requestBody);
    return job;
}

void FileCommentsModel::setComments(const QList<FileComment> &comments, const bool hasOlderComments)
{
    beginResetModel();
    _comments = comments;
    _hasOlderComments = hasOlderComments;
    endResetModel();
    Q_EMIT commentsChanged();
}

void FileCommentsModel::markAsRead(const QString &readMarker)
{
    const auto job = sendRequest("PROPPATCH", xmlContentType, FileCommentsProtocol::readMarkerRequestBody(readMarker));
    connect(job, &SimpleNetworkJob::finishedSignal, this, [this, job](QNetworkReply *reply) {
        const auto finishRequest = qScopeGuard([this] {
            requestFinished();
        });
        if (reply->error() != QNetworkReply::NoError) {
            qCWarning(lcFileCommentsModel) << "Could not mark the comments of file" << _fileId << "as read:" << job->errorStringParsingBody();
        }
    });
}

void FileCommentsModel::setErrorMessage(const QString &errorMessage)
{
    if (errorMessage == _errorMessage) {
        return;
    }
    _errorMessage = errorMessage;
    Q_EMIT errorMessageChanged();
}

void FileCommentsModel::requestStarted()
{
    if (++_runningRequests == 1) {
        Q_EMIT busyChanged();
    }
}

void FileCommentsModel::requestFinished()
{
    if (--_runningRequests == 0) {
        Q_EMIT busyChanged();
    }
}

}
