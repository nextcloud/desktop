/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "accountfwd.h"

#include <QAbstractListModel>
#include <QList>
#include <QPointer>
#include <QUrl>
#include <QtQml/qqmlregistration.h>

class QJsonDocument;

namespace OCC
{

class Capabilities;
class JsonApiJob;
class ShareManager;
class SyncJournalFileRecord;

/**
 * Lists the Talk conversations a file can be shared into, most recent activity first,
 * and shares a file into the chosen conversation.
 *
 * Conversations the user cannot post to (read-only, without chat permission or federated)
 * are left out, because the server refuses room shares for them.
 */
class SendToTalkModel : public QAbstractListModel
{
    Q_OBJECT
    QML_ELEMENT

    Q_PROPERTY(OCC::AccountPtr account READ account WRITE setAccount NOTIFY accountChanged FINAL)
    Q_PROPERTY(QString serverPath READ serverPath WRITE setServerPath NOTIFY serverPathChanged FINAL)
    Q_PROPERTY(QString filterText READ filterText WRITE setFilterText NOTIFY filterTextChanged FINAL)
    Q_PROPERTY(bool busy READ busy NOTIFY busyChanged FINAL)
    Q_PROPERTY(QString errorMessage READ errorMessage NOTIFY errorMessageChanged FINAL)
    Q_PROPERTY(bool captionSupported READ captionSupported NOTIFY accountChanged FINAL)

public:
    enum class Role {
        Token = Qt::UserRole + 1,
        DisplayName,
        AvatarUrl,
    };
    Q_ENUM(Role)

    explicit SendToTalkModel(QObject *parent = nullptr);

    /// Whether a server with @p capabilities accepts files shared into Talk conversations.
    [[nodiscard]] static bool serverSupportsSendingToTalk(const Capabilities &capabilities);

    /// Whether the synced item described by @p record can be shared into a Talk conversation on a server with @p capabilities.
    [[nodiscard]] static bool canSendToTalk(const Capabilities &capabilities, const SyncJournalFileRecord &record);

    [[nodiscard]] int rowCount(const QModelIndex &parent = QModelIndex()) const override;
    [[nodiscard]] QVariant data(const QModelIndex &index, int role = Qt::DisplayRole) const override;
    [[nodiscard]] QHash<int, QByteArray> roleNames() const override;

    [[nodiscard]] AccountPtr account() const;
    /// Setting an account loads its conversations.
    void setAccount(const AccountPtr &account);

    /// Path of the file or folder to share, relative to the user's root folder on the server.
    [[nodiscard]] QString serverPath() const;
    void setServerPath(const QString &serverPath);

    /// Only conversations whose name contains this text, ignoring case, are listed.
    [[nodiscard]] QString filterText() const;
    void setFilterText(const QString &filterText);

    [[nodiscard]] bool busy() const;
    [[nodiscard]] QString errorMessage() const;

    /// Whether the server shows a message together with the shared file.
    [[nodiscard]] bool captionSupported() const;

    /// Shares serverPath into the conversation with @p token; @p caption is sent only when captionSupported().
    Q_INVOKABLE void shareFile(const QString &token, const QString &caption);

Q_SIGNALS:
    void accountChanged();
    void serverPathChanged();
    void filterTextChanged();
    void busyChanged();
    void errorMessageChanged();
    void fileShared(const QString &conversationName, const QUrl &conversationUrl);

private:
    struct Conversation {
        QString token;
        QString displayName;
        QString avatarUrl;
        qint64 lastActivity = 0;
    };

    void fetchConversations();
    void parseConversations(const QJsonDocument &reply);
    void updateVisibleConversations();
    void setBusy(bool busy);
    void setErrorMessage(const QString &errorMessage);
    void slotShareError(int statusCode, const QString &message);

    AccountPtr _account;
    QString _serverPath;
    QString _filterText;
    QString _errorMessage;
    bool _busy = false;
    QList<Conversation> _conversations;
    QList<Conversation> _visibleConversations;
    QPointer<JsonApiJob> _fetchJob;
    QPointer<ShareManager> _shareManager;
    Conversation _sharingConversation;
};

}
