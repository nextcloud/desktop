/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "sendtotalkmodel.h"

#include "account.h"
#include "capabilities.h"
#include "common/syncjournalfilerecord.h"
#include "common/utility.h"
#include "networkjobs.h"
#include "sharemanager.h"
#include "theme.h"

#include <QCollator>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLoggingCategory>
#include <QUrlQuery>

#include <algorithm>

using namespace Qt::StringLiterals;

namespace
{

constexpr auto conversationsApiPath = "ocs/v2.php/apps/spreed/api/v4/room"_L1;
constexpr auto conversationAvatarApiPath = "ocs/v2.php/apps/spreed/api/v1/room/%1/avatar"_L1;
constexpr auto conversationWebPath = "index.php/call/%1"_L1;

constexpr auto conversationsApiFeature = "conversation-v4"_L1;
constexpr auto chatPermissionFeature = "chat-permission"_L1;
constexpr auto avatarFeature = "avatar"_L1;
constexpr auto mediaCaptionFeature = "media-caption"_L1;

// Talk constants: read-only state "1" and attendee permission "128" (post chat messages and share items)
constexpr auto readOnlyState = 1;
constexpr auto chatPermission = 128;

constexpr auto ocsSuccessStatusCode = 200;
constexpr auto conversationNotFoundStatusCode = 404;

}

namespace OCC
{

Q_LOGGING_CATEGORY(lcSendToTalk, "nextcloud.gui.talk.sendtotalk", QtInfoMsg)

SendToTalkModel::SendToTalkModel(QObject *parent)
    : QAbstractListModel(parent)
{
}

bool SendToTalkModel::serverSupportsSendingToTalk(const Capabilities &capabilities)
{
    return capabilities.shareAPI() && capabilities.talkFeatureAvailable(conversationsApiFeature) && Theme::instance()->userGroupSharing();
}

bool SendToTalkModel::canSendToTalk(const Capabilities &capabilities, const SyncJournalFileRecord &record)
{
    return serverSupportsSendingToTalk(capabilities) && record.isValid() && !record.isE2eEncrypted() && record._e2eMangledName.isEmpty()
        && (record._remotePerm.isNull() || record._remotePerm.hasPermission(RemotePermissions::CanReshare));
}

int SendToTalkModel::rowCount(const QModelIndex &parent) const
{
    return parent.isValid() ? 0 : static_cast<int>(_visibleConversations.size());
}

QVariant SendToTalkModel::data(const QModelIndex &index, int role) const
{
    if (!checkIndex(index, CheckIndexOption::IndexIsValid | CheckIndexOption::ParentIsInvalid)) {
        return {};
    }

    const auto &conversation = _visibleConversations.at(index.row());
    switch (role) {
    case static_cast<int>(Role::Token):
        return conversation.token;
    case Qt::DisplayRole:
    case static_cast<int>(Role::DisplayName):
        return conversation.displayName;
    case static_cast<int>(Role::AvatarUrl):
        return conversation.avatarUrl;
    default:
        return {};
    }
}

QHash<int, QByteArray> SendToTalkModel::roleNames() const
{
    return {
        {static_cast<int>(Role::Token), "token"_ba},
        {static_cast<int>(Role::DisplayName), "displayName"_ba},
        {static_cast<int>(Role::AvatarUrl), "avatarUrl"_ba},
    };
}

AccountPtr SendToTalkModel::account() const
{
    return _account;
}

void SendToTalkModel::setAccount(const AccountPtr &account)
{
    if (_account == account) {
        return;
    }

    _account = account;
    delete _shareManager;
    if (_account) {
        _shareManager = new ShareManager(_account, this);
        connect(_shareManager, &ShareManager::shareCreated, this, [this] {
            setBusy(false);
            Q_EMIT fileShared(_sharingConversation.displayName,
                              Utility::concatUrlPath(_account->url(), QString(conversationWebPath).arg(_sharingConversation.token)));
        });
        connect(_shareManager, &ShareManager::serverError, this, &SendToTalkModel::slotShareError);
    }
    Q_EMIT accountChanged();

    fetchConversations();
}

QString SendToTalkModel::serverPath() const
{
    return _serverPath;
}

void SendToTalkModel::setServerPath(const QString &serverPath)
{
    if (_serverPath == serverPath) {
        return;
    }
    _serverPath = serverPath;
    Q_EMIT serverPathChanged();
}

QString SendToTalkModel::filterText() const
{
    return _filterText;
}

void SendToTalkModel::setFilterText(const QString &filterText)
{
    if (_filterText == filterText) {
        return;
    }
    _filterText = filterText;
    Q_EMIT filterTextChanged();
    updateVisibleConversations();
}

bool SendToTalkModel::busy() const
{
    return _busy;
}

QString SendToTalkModel::errorMessage() const
{
    return _errorMessage;
}

bool SendToTalkModel::captionSupported() const
{
    return _account && _account->capabilities().talkFeatureAvailable(mediaCaptionFeature);
}

void SendToTalkModel::shareFile(const QString &token, const QString &caption)
{
    if (_busy || !_shareManager || _serverPath.isEmpty()) {
        return;
    }

    const auto conversation = std::find_if(_conversations.cbegin(), _conversations.cend(), [&token](const Conversation &candidate) {
        return candidate.token == token;
    });
    if (conversation == _conversations.cend()) {
        qCWarning(lcSendToTalk) << "Not sharing into unknown conversation" << token;
        return;
    }

    QJsonObject talkMetaData;
    if (const auto trimmedCaption = caption.trimmed(); !trimmedCaption.isEmpty() && captionSupported()) {
        talkMetaData.insert(u"caption"_s, trimmedCaption);
    }

    _sharingConversation = *conversation;
    setErrorMessage({});
    setBusy(true);
    _shareManager->createShare(_serverPath, Share::TypeRoom, token, SharePermissionAll, {}, talkMetaData);
}

void SendToTalkModel::fetchConversations()
{
    beginResetModel();
    _conversations.clear();
    _visibleConversations.clear();
    endResetModel();
    setErrorMessage({});
    _fetchJob.clear();

    if (!_account) {
        setBusy(false);
        return;
    }

    if (!serverSupportsSendingToTalk(_account->capabilities())) {
        setBusy(false);
        // The macOS File Provider action is offered without knowing the server capabilities.
        setErrorMessage(tr("This server does not support sharing files into Talk conversations."));
        return;
    }

    _fetchJob = new JsonApiJob(_account, conversationsApiPath, this);
    QUrlQuery query;
    query.addQueryItem(u"noStatusUpdate"_s, u"1"_s);
    _fetchJob->addQueryParams(query);
    connect(_fetchJob, &JsonApiJob::jsonReceived, this, [this, job = _fetchJob](const QJsonDocument &reply, int statusCode) {
        if (job != _fetchJob) {
            return;
        }
        setBusy(false);
        if (statusCode != ocsSuccessStatusCode) {
            qCWarning(lcSendToTalk) << "Could not fetch Talk conversations, status code" << statusCode;
            setErrorMessage(tr("Could not load your Talk conversations."));
            return;
        }
        parseConversations(reply);
    });
    setBusy(true);
    _fetchJob->start();
}

void SendToTalkModel::parseConversations(const QJsonDocument &reply)
{
    const auto capabilities = _account->capabilities();
    const auto checkChatPermission = capabilities.talkFeatureAvailable(chatPermissionFeature);
    const auto hasAvatars = capabilities.talkFeatureAvailable(avatarFeature);

    QList<Conversation> conversations;
    const auto conversationsJson = reply.object().value("ocs"_L1).toObject().value("data"_L1).toArray();
    for (const auto &value : conversationsJson) {
        const auto json = value.toObject();
        const auto token = json.value("token"_L1).toString();
        if (token.isEmpty() || json.value("readOnly"_L1).toInt() == readOnlyState
            || (checkChatPermission && (json.value("permissions"_L1).toInt() & chatPermission) == 0) || !json.value("remoteServer"_L1).toString().isEmpty()) {
            continue;
        }

        Conversation conversation;
        conversation.token = token;
        conversation.displayName = json.value("displayName"_L1).toString();
        conversation.lastActivity = json.value("lastActivity"_L1).toInteger();
        if (hasAvatars) {
            QUrlQuery avatarQuery;
            avatarQuery.addQueryItem(u"v"_s, json.value("avatarVersion"_L1).toString());
            conversation.avatarUrl = Utility::concatUrlPath(_account->url(), QString(conversationAvatarApiPath).arg(token), avatarQuery).toString();
        }
        conversations.append(conversation);
    }

    QCollator collator;
    collator.setCaseSensitivity(Qt::CaseInsensitive);
    std::stable_sort(conversations.begin(), conversations.end(), [&collator](const Conversation &left, const Conversation &right) {
        if (left.lastActivity != right.lastActivity) {
            return left.lastActivity > right.lastActivity;
        }
        return collator.compare(left.displayName, right.displayName) < 0;
    });

    _conversations = conversations;
    updateVisibleConversations();
}

void SendToTalkModel::updateVisibleConversations()
{
    beginResetModel();
    _visibleConversations.clear();
    std::copy_if(_conversations.cbegin(), _conversations.cend(), std::back_inserter(_visibleConversations), [this](const Conversation &conversation) {
        return conversation.displayName.contains(_filterText, Qt::CaseInsensitive);
    });
    endResetModel();
}

void SendToTalkModel::setBusy(bool busy)
{
    if (_busy == busy) {
        return;
    }
    _busy = busy;
    Q_EMIT busyChanged();
}

void SendToTalkModel::setErrorMessage(const QString &errorMessage)
{
    if (_errorMessage == errorMessage) {
        return;
    }
    _errorMessage = errorMessage;
    Q_EMIT errorMessageChanged();
}

void SendToTalkModel::slotShareError(int statusCode, const QString &message)
{
    qCWarning(lcSendToTalk) << "Could not share into conversation" << _sharingConversation.token << statusCode << message;
    setBusy(false);
    if (statusCode == conversationNotFoundStatusCode) {
        // The server reports read-only conversations and missing chat permission as "not found".
        //: %1 is the name of a Talk conversation
        setErrorMessage(tr("You cannot post to \"%1\". The conversation may be read-only or no longer available.").arg(_sharingConversation.displayName));
    } else if (!message.isEmpty()) {
        setErrorMessage(message);
    } else {
        //: %1 is the name of a Talk conversation
        setErrorMessage(tr("Could not share to \"%1\".").arg(_sharingConversation.displayName));
    }
}

}
