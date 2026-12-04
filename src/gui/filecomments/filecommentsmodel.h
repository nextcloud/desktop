/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "filecomment.h"

#include "libsync/account.h"

#include <QAbstractListModel>

namespace OCC
{

class SimpleNetworkJob;

/**
 * Lists the comments on one file, newest first, and lets the user add comments.
 *
 * Loading the comments marks them as read on the server. The comments keep
 * their unread state in the model until the next refresh, so they can still be
 * highlighted.
 */
class FileCommentsModel : public QAbstractListModel
{
    Q_OBJECT

    Q_PROPERTY(OCC::AccountPtr account READ account WRITE setAccount NOTIFY accountChanged)
    Q_PROPERTY(QString fileId READ fileId WRITE setFileId NOTIFY fileIdChanged)
    Q_PROPERTY(bool busy READ busy NOTIFY busyChanged)
    Q_PROPERTY(QString errorMessage READ errorMessage NOTIFY errorMessageChanged)
    Q_PROPERTY(int unreadCount READ unreadCount NOTIFY commentsChanged)
    Q_PROPERTY(bool hasOlderComments READ hasOlderComments NOTIFY commentsChanged)

public:
    enum Roles {
        AuthorRole = Qt::UserRole + 1,
        MessageRole,
        CreationDateTimeRole,
        TimeAgoRole,
        IsUnreadRole,
        MentionsCurrentUserRole,
    };
    Q_ENUM(Roles)

    explicit FileCommentsModel(QObject *parent = nullptr);

    [[nodiscard]] int rowCount(const QModelIndex &parent = QModelIndex()) const override;
    [[nodiscard]] QVariant data(const QModelIndex &index, int role) const override;
    [[nodiscard]] QHash<int, QByteArray> roleNames() const override;

    [[nodiscard]] AccountPtr account() const;
    /// The numeric server file ID, e.g. "123".
    [[nodiscard]] QString fileId() const;
    [[nodiscard]] bool busy() const;
    [[nodiscard]] QString errorMessage() const;
    [[nodiscard]] int unreadCount() const;
    /// Whether the file has more comments than the server returns at once.
    [[nodiscard]] bool hasOlderComments() const;

public Q_SLOTS:
    void setAccount(const OCC::AccountPtr &account);
    void setFileId(const QString &fileId);

    void refresh();
    void postComment(const QString &message);

Q_SIGNALS:
    void accountChanged();
    void fileIdChanged();
    void busyChanged();
    void errorMessageChanged();
    void commentsChanged();
    void commentPosted();

private:
    [[nodiscard]] SimpleNetworkJob *sendRequest(const QByteArray &verb, const QByteArray &contentType, const QByteArray &body);
    void setComments(const QList<FileComment> &comments, bool hasOlderComments);
    void markAsRead(const QString &readMarker);
    void setErrorMessage(const QString &errorMessage);
    void requestStarted();
    void requestFinished();

    AccountPtr _account;
    QString _fileId;
    QList<FileComment> _comments;
    bool _hasOlderComments = false;
    QString _errorMessage;
    int _runningRequests = 0;
    int _fetchSerial = 0;
};

}
