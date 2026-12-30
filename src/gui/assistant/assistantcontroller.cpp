/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "assistantcontroller.h"
#include "assistantattachment.h"
#include "common/utility.h"

#include <QHash>
#include <QRegularExpression>
#include <QTextBlock>
#include <QTextCursor>
#include <QTextDocument>

#include "account.h"
#include "assistantclient.h"
#include "assistantutils.h"

#include <QDateTime>
#include <QJsonArray>
#include <QJsonObject>
#include <QLoggingCategory>

#include <algorithm>
#include <chrono>
#include <utility>

using namespace Qt::StringLiterals;
using namespace std::chrono_literals;

namespace OCC
{

namespace
{

Q_LOGGING_CATEGORY(lcAssistantController, "nextcloud.gui.assistant", QtInfoMsg)

constexpr auto assistantControllerChatTaskTypeId = "core:text2text:chat"_L1;
constexpr auto successMinStatusCode = 200;
constexpr auto successMaxStatusCode = 300;
constexpr auto chatGenerationPendingStatusCode = 417;

enum class ChatReplyStatus {
    Success,
    Pending,
    Failure,
};

bool statusSuccess(int statusCode)
{
    return statusCode == 100 || (statusCode >= successMinStatusCode && statusCode < successMaxStatusCode);
}

ChatReplyStatus chatReplyStatus(const QJsonDocument &json, int statusCode)
{
    if (statusCode == chatGenerationPendingStatusCode) {
        return ChatReplyStatus::Pending;
    }
    if (statusSuccess(statusCode) || (statusCode == 0 && !json.isNull())) {
        return ChatReplyStatus::Success;
    }
    return ChatReplyStatus::Failure;
}

qint64 taskIdFromSchedule(const QJsonDocument &json)
{
    const auto task = json.object().value("ocs"_L1).toObject().value("data"_L1).toObject().value("task"_L1).toObject();
    return AssistantUtils::jsonInteger(task.value("id"_L1));
}

QJsonDocument chatDataFromResponse(const QJsonDocument &json)
{
    if (!json.isObject()) {
        return json;
    }

    const auto data = json.object().value("ocs"_L1).toObject().value("data"_L1);
    if (data.isArray()) {
        return QJsonDocument{data.toArray()};
    }
    if (data.isObject()) {
        return QJsonDocument{data.toObject()};
    }
    return json;
}
}

QVariantList AssistantController::pendingActions() const
{
    return _pendingActions.value_or(QVariantList{});
}

bool AssistantController::chatSubmissionBlocked() const
{
    return !_pendingActions || !_pendingActions->isEmpty();
}

bool AssistantController::hasActionDetails(const QVariant &value) const
{
    const auto action = QJsonObject::fromVariantMap(value.toMap());
    return !action.value("name"_L1).toString().isEmpty() && action.value("args"_L1).isObject();
}

bool AssistantController::canConfirmPendingActions() const
{
    const auto actions = pendingActions();
    return !actions.isEmpty() && std::ranges::all_of(actions, [this](const auto &action) {
        return hasActionDetails(action);
    });
}

std::optional<QJsonArray> AssistantController::pendingActionsFromResponse(const QJsonDocument &response)
{
    // An OCS envelope still present after chatDataFromResponse had no usable data.
    if (!response.isObject() || response.object().contains("ocs"_L1)) {
        return std::nullopt;
    }
    const auto actions = response.object().value("sessionAgencyPendingActions"_L1);
    if (actions.isUndefined() || actions.isNull()) {
        return QJsonArray{};
    }
    if (!actions.isArray()) {
        return std::nullopt;
    }
    return actions.toArray();
}

void AssistantController::resetChatActions()
{
    if (_selectedChatConversationId > 0) {
        setPendingActions(std::nullopt);
    } else {
        setPendingActions(QVariantList{});
    }
}

void AssistantController::setPendingActions(std::optional<QVariantList> actions)
{
    if (_pendingActions == actions) {
        return;
    }
    _pendingActions = std::move(actions);
    Q_EMIT pendingActionsChanged();
}

void AssistantController::answerPendingActions(const bool confirm)
{
    if (_selectedChatConversationId <= 0 || _requestInProgress || !selectedTaskTypeIsChat() || !assistantEnabled() || !accountConnected()) {
        return;
    }
    if (pendingActions().isEmpty() || (confirm && !canConfirmPendingActions())) {
        return;
    }
    const auto generation = beginRequest();
    _agencyConfirm = confirm;
    _error.clear();
    Q_EMIT errorChanged();
    setRequestInProgress(true);
    // The server applies a decision to the session's current actions, which another client may have changed.
    _client->checkChatSession(_selectedChatConversationId, generation);
}

QObject *AssistantController::createAttachment(const QVariantMap &attachment, QObject *const owner)
{
    const auto fileId = attachment.value(u"fileId"_s).toLongLong();
    if (!owner || fileId <= 0) {
        return nullptr;
    }
    return new AssistantAttachment(_account, fileId, attachment.value(u"taskId"_s, -1).toLongLong(), owner);
}

QList<QTextFragment> AssistantController::linkFragments(const QTextDocument &document)
{
    auto links = QList<QTextFragment>{};
    for (auto block = document.begin(); block.isValid(); block = block.next()) {
        for (auto it = block.begin(); !it.atEnd(); ++it) {
            if (const auto fragment = it.fragment(); fragment.charFormat().isAnchor()) {
                links.append(fragment);
            }
        }
    }
    return links;
}

QVariantList AssistantController::chatAttachments(const QString &text, const QVariantList &attachments) const
{
    auto result = attachments;
    auto fileRows = QHash<qint64, qsizetype>{};
    for (auto row = qsizetype{0}; row < result.size(); ++row) {
        fileRows.insert(result.at(row).toMap().value(u"fileId"_s).toLongLong(), row);
    }
    const auto base = Utility::concatUrlPath(_account->url(), u"/"_s);
    const auto token = _account->capabilities().globalScaleToken();
    const auto prefix = token.isEmpty() ? u"f"_s : u"(?:f|gf/%1)"_s.arg(QRegularExpression::escape(QString::fromLatin1(QUrl::toPercentEncoding(token))));
    const auto filePath =
        QRegularExpression{u"^%1(?:index\\.php/)?%2/([1-9][0-9]*)/?$"_s.arg(QRegularExpression::escape(base.path(QUrl::FullyEncoded)), prefix)};
    const auto taskPaths = QList<QRegularExpression>{
        QRegularExpression{
            u"^%1ocs/v2\\.php/apps/assistant/api/v1/task/([1-9][0-9]*)/output-file/([1-9][0-9]*)/download/?$"_s.arg(QRegularExpression::escape(base.path()))},
        QRegularExpression{u"^%1ocs/v2\\.php/taskprocessing/tasks/([1-9][0-9]*)/file/([1-9][0-9]*)/?$"_s.arg(QRegularExpression::escape(base.path()))},
    };
    auto document = QTextDocument{};
    document.setMarkdown(text);
    for (const auto &fragment : linkFragments(document)) {
        const auto url = chatLinkUrl(fragment.charFormat().anchorHref());
        if (url.scheme() != base.scheme() || url.port() != base.port()) {
            continue;
        }
        auto fileId = filePath.match(url.path(QUrl::FullyEncoded)).captured(1).toLongLong();
        if (url.host() != base.host() && (fileId <= 0 || url.host() != _account->internalLinkUrl(QByteArray::number(fileId)).host())) {
            continue;
        }
        auto taskId = qint64{-1};
        auto validTaskId = true;
        for (const auto &taskPath : taskPaths) {
            if (const auto taskMatch = taskPath.match(url.path()); taskMatch.hasMatch()) {
                taskId = taskMatch.captured(1).toLongLong(&validTaskId);
                fileId = taskMatch.captured(2).toLongLong();
                break;
            }
        }
        if (fileId <= 0 || !validTaskId) {
            continue;
        }
        const auto row = fileRows.value(fileId, -1);
        if (row < 0) {
            fileRows.insert(fileId, result.size());
            result.append(QVariantMap{{u"fileId"_s, fileId}, {u"taskId"_s, taskId}});
            continue;
        }
        if (auto attachment = result.at(row).toMap(); taskId > 0 && attachment.value(u"taskId"_s, -1).toLongLong() <= 0) {
            attachment.insert(u"taskId"_s, taskId);
            result[row] = attachment;
        }
    }
    return result;
}

QUrl AssistantController::chatLinkUrl(const QString &link) const
{
    if (link.trimmed().isEmpty()) {
        return {};
    }
    const auto base = Utility::concatUrlPath(_account->url(), u"/"_s);
    const auto url = base.resolved(QUrl(link));
    if (!url.isValid() || url.host().isEmpty() || !url.userInfo().isEmpty() || (url.scheme() != "https"_L1 && url.scheme() != "http"_L1)) {
        return {};
    }
    return url;
}

void AssistantController::styleChatLinks(const QQuickTextDocument *const document, const QColor &color) const
{
    if (!document || !document->textDocument() || !color.isValid()) {
        return;
    }
    const auto textDocument = document->textDocument();
    auto links = QList<QTextCursor>{};
    for (const auto &fragment : linkFragments(*textDocument)) {
        if (const auto format = fragment.charFormat(); format.anchorHref().isEmpty() || (format.foreground().color() == color && format.fontUnderline())) {
            continue;
        }
        auto cursor = QTextCursor{textDocument};
        cursor.setPosition(fragment.position());
        cursor.setPosition(fragment.position() + fragment.length(), QTextCursor::KeepAnchor);
        links.append(cursor);
    }
    if (links.isEmpty()) {
        return;
    }
    auto format = QTextCharFormat{};
    format.setForeground(color);
    format.setFontUnderline(true);
    auto edit = QTextCursor{textDocument};
    edit.beginEditBlock();
    for (auto &link : links) {
        link.mergeCharFormat(format);
    }
    edit.endEditBlock();
}

AssistantController::AssistantController(const AccountStatePtr &accountState, QObject *parent)
    : AssistantController(accountState, nullptr, parent)
{
}

AssistantController::AssistantController(const AccountStatePtr &accountState, AssistantClient *client, QObject *parent)
    : QObject(parent)
    , _accountState(accountState)
    , _account(_accountState ? _accountState->account() : AccountPtr{})
    , _client(client)
{
    Q_ASSERT(_accountState);
    Q_ASSERT(_account);

    if (!_client) {
        _client = new AssistantClient(_account, this);
    } else {
        _client->setParent(this);
    }

    _taskType = assistantControllerChatTaskTypeId;

    connect(_accountState.data(), &AccountState::isConnectedChanged, this, &AssistantController::accountConnectedChanged);
    connect(_account.data(), &Account::capabilitiesChanged, this, &AssistantController::assistantEnabledChanged);
    connect(_client, &AssistantClient::taskTypesFetched, this, &AssistantController::slotTaskTypesFetched);
    connect(_client, &AssistantClient::tasksFetched, this, &AssistantController::slotTasksFetched);
    connect(_client, &AssistantClient::taskScheduled, this, &AssistantController::slotTaskScheduled);
    connect(_client, &AssistantClient::taskDeleted, this, &AssistantController::slotTaskDeleted);
    connect(_client, &AssistantClient::chatConversationsFetched, this, &AssistantController::slotChatConversationsFetched);
    connect(_client, &AssistantClient::chatConversationDeleted, this, &AssistantController::slotChatConversationDeleted);
    connect(_client, &AssistantClient::chatMessagesFetched, this, &AssistantController::slotChatMessagesFetched);
    connect(_client, &AssistantClient::chatConversationCreated, this, &AssistantController::slotChatConversationCreated);
    connect(_client, &AssistantClient::chatMessageCreated, this, &AssistantController::slotChatMessageCreated);
    connect(_client, &AssistantClient::chatSessionGenerationStarted, this, &AssistantController::slotChatSessionGenerationStarted);
    connect(_client, &AssistantClient::chatGenerationChecked, this, &AssistantController::slotChatGenerationChecked);
    connect(_client, &AssistantClient::chatSessionChecked, this, &AssistantController::slotChatSessionChecked);

    _taskPollTimer.setInterval(2s);
    _taskPollTimer.setSingleShot(false);
    connect(&_taskPollTimer, &QTimer::timeout, this, &AssistantController::pollTasks);

    _chatPollTimer.setInterval(4s);
    _chatPollTimer.setSingleShot(false);
    connect(&_chatPollTimer, &QTimer::timeout, this, &AssistantController::pollChatGeneration);
}

QAbstractItemModel *AssistantController::taskTypes()
{
    return &_taskTypes;
}

QAbstractItemModel *AssistantController::tasks()
{
    return &_tasks;
}

QAbstractItemModel *AssistantController::chatConversations()
{
    return &_chatConversations;
}

QAbstractItemModel *AssistantController::messages()
{
    return &_messages;
}

QString AssistantController::question() const
{
    return _question;
}

QString AssistantController::response() const
{
    return _response;
}

QString AssistantController::error() const
{
    return _error;
}

bool AssistantController::requestInProgress() const
{
    return _requestInProgress;
}

bool AssistantController::assistantEnabled() const
{
    return _account->capabilities().ncAssistantEnabled();
}

bool AssistantController::accountConnected() const
{
    return _accountState->isConnected();
}

QString AssistantController::selectedTaskTypeId() const
{
    return _taskType;
}

QString AssistantController::selectedTaskTypeName() const
{
    return _taskTypeName;
}

QString AssistantController::selectedTaskTypeDescription() const
{
    return _taskTypeDescription;
}

bool AssistantController::selectedTaskTypeIsChat() const
{
    return _taskType == assistantControllerChatTaskTypeId;
}

qint64 AssistantController::selectedChatConversationId() const
{
    return _selectedChatConversationId;
}

QString AssistantController::selectedChatConversationTitle() const
{
    return _selectedChatConversationTitle;
}

bool AssistantController::thinking() const
{
    return _thinking;
}

bool AssistantController::showRetryResponseGeneration() const
{
    return _showRetryResponseGeneration;
}

void AssistantController::loadData()
{
    resetChatActions();
    if (!_account->capabilities().ncAssistantEnabled()) {
        _error = tr("Assistant is not available for this account.");
        Q_EMIT errorChanged();
        return;
    }

    _error.clear();
    Q_EMIT errorChanged();
    setRequestInProgress(true);
    _client->fetchTaskTypes(beginRequest());
}

void AssistantController::selectTaskType(const QString &taskTypeId)
{
    const auto requestGeneration = beginRequest();
    resetChatActions();
    if (_taskType == taskTypeId) {
        if (selectedTaskTypeIsChat()) {
            loadChatConversations(requestGeneration);
        } else {
            refreshTasks(requestGeneration);
        }
        return;
    }

    _taskType = taskTypeId;
    updateSelectedTypeMetadata();
    _response.clear();
    _error.clear();
    Q_EMIT responseChanged();
    Q_EMIT errorChanged();

    if (selectedTaskTypeIsChat()) {
        _tasks.clear();
        loadChatConversations(requestGeneration);
        return;
    }

    _messages.clear();
    refreshTasks(requestGeneration);
}

void AssistantController::refreshTasks()
{
    refreshTasks(beginRequest());
}

void AssistantController::deleteTask(qint64 taskId)
{
    if (taskId <= 0) {
        return;
    }
    setRequestInProgress(true);
    _client->deleteTask(taskId, beginRequest());
}

void AssistantController::retryTask(qint64 taskId)
{
    const auto input = _tasks.inputForTask(taskId);
    if (!input.trimmed().isEmpty()) {
        scheduleSelectedTask(input, beginRequest());
    }
}

void AssistantController::selectChatConversation(qint64 conversationId)
{
    const auto requestGeneration = beginRequest();
    _error.clear();
    Q_EMIT errorChanged();
    _selectedChatConversationId = conversationId;
    _chatConversations.select(conversationId);
    _selectedChatConversationTitle = _chatConversations.titleForConversation(conversationId);
    Q_EMIT selectedChatConversationChanged();

    _messages.clear();
    resetChatActions();
    setShowRetryResponseGeneration(false);
    _chatMessageTaskId = -1;
    _chatPollAttempts = 0;
    _chatPollTimer.stop();
    setThinking(false);

    if (conversationId > 0) {
        loadChatMessages(conversationId, requestGeneration);
    }
}

void AssistantController::deleteChatConversation(const qint64 conversationId)
{
    if (conversationId <= 0 || !_chatConversations.contains(conversationId) || _requestInProgress || !selectedTaskTypeIsChat() || !assistantEnabled()
        || !accountConnected()) {
        return;
    }
    const auto requestGeneration = resetRequestState();
    _error.clear();
    Q_EMIT errorChanged();
    setRequestInProgress(true);
    _client->deleteChatConversation(conversationId, requestGeneration);
}

void AssistantController::startNewChat()
{
    beginRequest();
    _selectedChatConversationId = -1;
    _selectedChatConversationTitle.clear();
    _chatConversations.select(-1);
    _messages.clear();
    setPendingActions(QVariantList{});
    _response.clear();
    _error.clear();
    _chatMessageTaskId = -1;
    _chatPollAttempts = 0;
    _chatPollTimer.stop();
    setRequestInProgress(false);
    setThinking(false);
    setShowRetryResponseGeneration(false);
    Q_EMIT selectedChatConversationChanged();
    Q_EMIT responseChanged();
    Q_EMIT errorChanged();
}

void AssistantController::retryResponseGeneration()
{
    if (_selectedChatConversationId > 0 && !chatSubmissionBlocked() && !_requestInProgress) {
        startChatGeneration(_selectedChatConversationId, beginRequest());
    }
}

void AssistantController::submitQuestion(const QString &question)
{
    const auto trimmedQuestion = question.trimmed();
    if (trimmedQuestion.isEmpty() || (selectedTaskTypeIsChat() && chatSubmissionBlocked())) {
        return;
    }
    if (!_account->capabilities().ncAssistantEnabled()) {
        _error = tr("Assistant is not available for this account.");
        Q_EMIT errorChanged();
        return;
    }
    if (_requestInProgress) {
        _error = tr("Assistant is already processing a request.");
        Q_EMIT errorChanged();
        return;
    }

    _question = trimmedQuestion;
    _error.clear();
    _response.clear();
    Q_EMIT questionChanged();
    Q_EMIT errorChanged();
    Q_EMIT responseChanged();

    const auto requestGeneration = beginRequest();
    if (_taskType.isEmpty()) {
        _pendingQuestion = trimmedQuestion;
        setRequestInProgress(true);
        _client->fetchTaskTypes(requestGeneration);
        return;
    }
    if (selectedTaskTypeIsChat()) {
        submitChatMessage(trimmedQuestion, requestGeneration);
        return;
    }
    scheduleSelectedTask(trimmedQuestion, requestGeneration);
}

void AssistantController::clear()
{
    beginRequest();
    _taskPollTimer.stop();
    _chatPollTimer.stop();
    _taskId = -1;
    _chatMessageTaskId = -1;
    _chatPollAttempts = 0;
    _pendingChatMessage.clear();
    _pendingQuestion.clear();
    _selectedChatConversationId = -1;
    _selectedChatConversationTitle.clear();
    _chatConversations.select(-1);
    _question.clear();
    _response.clear();
    _error.clear();
    _messages.clear();
    setPendingActions(QVariantList{});
    setRequestInProgress(false);
    setThinking(false);
    setShowRetryResponseGeneration(false);
    Q_EMIT questionChanged();
    Q_EMIT responseChanged();
    Q_EMIT errorChanged();
    Q_EMIT selectedChatConversationChanged();
}

quint64 AssistantController::beginRequest()
{
    const auto generation = resetRequestState();
    setShowRetryResponseGeneration(false);
    return generation;
}

quint64 AssistantController::resetRequestState()
{
    ++_requestGeneration;
    _agencyConfirm.reset();
    _actionDecisionInFlight = false;
    _client->cancelRequests();
    _taskPollTimer.stop();
    _chatPollTimer.stop();
    _taskId = -1;
    _chatMessageTaskId = -1;
    _taskPollAttempts = 0;
    _chatPollAttempts = 0;
    _pendingQuestion.clear();
    _pendingChatMessage.clear();
    setThinking(false);
    return _requestGeneration;
}

void AssistantController::refreshTasks(quint64 requestGeneration)
{
    if (_taskType.isEmpty() || selectedTaskTypeIsChat()) {
        return;
    }

    setRequestInProgress(true);
    _client->fetchTasks(_taskType, requestGeneration);
}

void AssistantController::pollTasks()
{
    if (_taskType.isEmpty()) {
        _taskPollTimer.stop();
        return;
    }
    if (_taskPollAttempts >= _maxTaskPollAttempts) {
        beginRequest();
        setRequestInProgress(false);
        if (_response.isEmpty()) {
            _response = tr("No response yet. Please try again later.");
            Q_EMIT responseChanged();
        }
        return;
    }

    ++_taskPollAttempts;
    _client->fetchTasks(_taskType, _requestGeneration);
}

void AssistantController::pollChatGeneration()
{
    if (_chatMessageTaskId <= 0 || _selectedChatConversationId <= 0) {
        _chatPollTimer.stop();
        return;
    }
    if (_chatPollAttempts >= _maxChatPollAttempts) {
        const auto decisionInFlight = _actionDecisionInFlight;
        beginRequest();
        setRequestInProgress(false);
        setShowRetryResponseGeneration(!decisionInFlight && _messages.lastMessageIsHuman());
        _error = decisionInFlight ? tr("The action result is not available yet. Reload the conversation to check its status.")
                                  : tr("No response yet. Please try again later.");
        Q_EMIT errorChanged();
        return;
    }

    ++_chatPollAttempts;
    _client->checkChatGeneration(_chatMessageTaskId, _selectedChatConversationId, _requestGeneration);
}

void AssistantController::slotTaskTypesFetched(quint64 requestGeneration, const QJsonDocument &json, int statusCode)
{
    if (requestGeneration != _requestGeneration) {
        return;
    }
    if (!statusSuccess(statusCode)) {
        requestFailed(QStringLiteral("taskTypes"), statusCode);
        return;
    }

    _taskTypes.replaceFromResponse(json);
    if (_taskTypes.rowCount() == 0) {
        _taskType.clear();
        updateSelectedTypeMetadata();
        _tasks.clear();
        _chatConversations.clear();
        _messages.clear();
        setPendingActions(QVariantList{});
        _selectedChatConversationId = -1;
        _selectedChatConversationTitle.clear();
        Q_EMIT selectedChatConversationChanged();
        _error = tr("No supported assistant task types were returned.");
        Q_EMIT errorChanged();
        setRequestInProgress(false);
        return;
    }

    if (!_taskTypes.contains(_taskType)) {
        _taskType = _taskTypes.firstTypeId();
    }
    updateSelectedTypeMetadata();

    if (!_pendingQuestion.isEmpty()) {
        const auto pendingQuestion = std::exchange(_pendingQuestion, {});
        if (selectedTaskTypeIsChat()) {
            submitChatMessage(pendingQuestion, requestGeneration);
        } else {
            scheduleSelectedTask(pendingQuestion, requestGeneration);
        }
        return;
    }

    if (selectedTaskTypeIsChat()) {
        loadChatConversations(requestGeneration);
    } else {
        refreshTasks(requestGeneration);
    }
}

void AssistantController::slotTasksFetched(quint64 requestGeneration, const QJsonDocument &json, int statusCode)
{
    if (requestGeneration != _requestGeneration) {
        return;
    }
    if (!statusSuccess(statusCode)) {
        requestFailed(QStringLiteral("tasks"), statusCode);
        return;
    }

    _tasks.replaceFromResponse(json, _taskType);

    if (_taskId > 0) {
        const auto runningState = _tasks.runningState(_taskId);
        const auto keepPolling = !runningState.has_value() || runningState.value();
        if (runningState.has_value() && !runningState.value()) {
            _taskId = -1;
        }

        if (keepPolling) {
            if (!_taskPollTimer.isActive()) {
                _taskPollAttempts = 0;
                _taskPollTimer.start();
            }
            return;
        }
    }

    _taskPollTimer.stop();
    _response.clear();
    Q_EMIT responseChanged();
    setRequestInProgress(false);
}

void AssistantController::slotTaskScheduled(quint64 requestGeneration, const QJsonDocument &json, int statusCode)
{
    if (requestGeneration != _requestGeneration) {
        return;
    }
    if (!statusSuccess(statusCode)) {
        requestFailed(QStringLiteral("schedule"), statusCode);
        return;
    }

    _taskId = taskIdFromSchedule(json);
    if (_taskId <= 0) {
        requestFailed(QStringLiteral("schedule"), statusCode);
        return;
    }
    _response = tr("Assistant task scheduled.");
    Q_EMIT responseChanged();
    _taskPollAttempts = 0;
    _client->fetchTasks(_taskType, requestGeneration);
}

void AssistantController::slotTaskDeleted(quint64 requestGeneration, int statusCode)
{
    if (requestGeneration != _requestGeneration) {
        return;
    }
    if (!statusSuccess(statusCode)) {
        requestFailed(QStringLiteral("deleteTask"), statusCode);
        return;
    }
    refreshTasks(requestGeneration);
}

void AssistantController::slotChatConversationsFetched(quint64 requestGeneration, const QJsonDocument &json, int statusCode)
{
    if (requestGeneration != _requestGeneration) {
        return;
    }
    const auto response = chatDataFromResponse(json);
    if (chatReplyStatus(response, statusCode) != ChatReplyStatus::Success) {
        requestFailed(QStringLiteral("chatConversations"), statusCode);
        return;
    }
    _chatConversations.replaceFromResponse(response, _selectedChatConversationId);
    if (_selectedChatConversationId > 0 && !_chatConversations.contains(_selectedChatConversationId)) {
        _selectedChatConversationId = -1;
        _selectedChatConversationTitle.clear();
        _messages.clear();
        setPendingActions(QVariantList{});
        setShowRetryResponseGeneration(false);
        Q_EMIT selectedChatConversationChanged();
    }
    if (_selectedChatConversationId > 0) {
        loadChatMessages(_selectedChatConversationId, requestGeneration);
        return;
    }
    setRequestInProgress(false);
}

void AssistantController::slotChatConversationDeleted(const quint64 requestGeneration,
                                                      const qint64 conversationId,
                                                      const QJsonDocument &json,
                                                      const int statusCode)
{
    if (requestGeneration != _requestGeneration) {
        return;
    }
    if (json.isNull() || chatReplyStatus(json, statusCode) != ChatReplyStatus::Success) {
        requestFailed(u"deleteChatConversation"_s, statusCode);
        return;
    }

    _chatConversations.remove(conversationId);
    if (_selectedChatConversationId == conversationId) {
        startNewChat();
    } else {
        setRequestInProgress(false);
    }
}

void AssistantController::slotChatMessagesFetched(quint64 requestGeneration, const QJsonDocument &json, int statusCode)
{
    if (requestGeneration != _requestGeneration) {
        return;
    }
    const auto response = chatDataFromResponse(json);
    if (chatReplyStatus(response, statusCode) != ChatReplyStatus::Success) {
        requestFailed(QStringLiteral("chatMessages"), statusCode);
        return;
    }
    _messages.replaceFromResponse(response);
    if (_selectedChatConversationId > 0) {
        _client->checkChatSession(_selectedChatConversationId, requestGeneration);
        return;
    }
    setRequestInProgress(false);
}

void AssistantController::slotChatConversationCreated(quint64 requestGeneration, const QJsonDocument &json, int statusCode)
{
    if (requestGeneration != _requestGeneration) {
        return;
    }
    const auto response = chatDataFromResponse(json);
    if (chatReplyStatus(response, statusCode) != ChatReplyStatus::Success) {
        requestFailed(QStringLiteral("createChatConversation"), statusCode);
        return;
    }

    const auto conversationObject = response.object().value("session"_L1).toObject();
    const auto conversationId = AssistantUtils::jsonInteger(conversationObject.value("id"_L1));
    if (conversationId <= 0) {
        requestFailed(QStringLiteral("createChatConversation"), statusCode);
        return;
    }

    _selectedChatConversationId = conversationId;
    _chatConversations.prepend(conversationObject, conversationId);
    _selectedChatConversationTitle = _chatConversations.titleForConversation(conversationId);
    Q_EMIT selectedChatConversationChanged();

    const auto pendingMessage = std::exchange(_pendingChatMessage, {});
    if (!pendingMessage.isEmpty()) {
        submitChatMessage(pendingMessage, requestGeneration);
    } else {
        setRequestInProgress(false);
    }
}

void AssistantController::slotChatMessageCreated(quint64 requestGeneration, const QJsonDocument &json, int statusCode)
{
    if (requestGeneration != _requestGeneration) {
        return;
    }
    const auto response = chatDataFromResponse(json);
    if (chatReplyStatus(response, statusCode) != ChatReplyStatus::Success) {
        requestFailed(QStringLiteral("createChatMessage"), statusCode);
        return;
    }
    const auto message = response.object();
    if (_agencyConfirm.has_value()) {
        const auto sessionId = AssistantUtils::jsonInteger(message.value("session_id"_L1), AssistantUtils::jsonInteger(message.value("sessionId"_L1)));
        if (sessionId != _selectedChatConversationId || message.value("role"_L1).toString() != "human"_L1
            || AssistantUtils::jsonInteger(message.value("id"_L1)) <= 0) {
            requestFailed(u"createChatMessage"_s, statusCode);
            return;
        }
    }
    _messages.append(message);
    if (_agencyConfirm.has_value()) {
        setPendingActions(std::nullopt);
    }
    startChatGeneration(_selectedChatConversationId, requestGeneration);
}

void AssistantController::slotChatSessionGenerationStarted(quint64 requestGeneration, const QJsonDocument &json, int statusCode)
{
    if (requestGeneration != _requestGeneration) {
        return;
    }
    const auto response = chatDataFromResponse(json);
    if (chatReplyStatus(response, statusCode) != ChatReplyStatus::Success) {
        requestFailed(QStringLiteral("generateChatSession"), statusCode);
        return;
    }

    _chatMessageTaskId = AssistantUtils::jsonInteger(response.object().value("taskId"_L1));
    if (_chatMessageTaskId <= 0) {
        requestFailed(QStringLiteral("generateChatSession"), statusCode);
        return;
    }

    setThinking(true);
    _chatPollAttempts = 0;
    if (!_chatPollTimer.isActive()) {
        _chatPollTimer.start();
    }
}

void AssistantController::slotChatGenerationChecked(quint64 requestGeneration, const QJsonDocument &json, int statusCode)
{
    if (requestGeneration != _requestGeneration) {
        return;
    }
    const auto response = chatDataFromResponse(json);
    const auto replyStatus = chatReplyStatus(response, statusCode);
    if (replyStatus == ChatReplyStatus::Failure) {
        requestFailed(QStringLiteral("checkChatGeneration"), statusCode);
        return;
    }
    if (replyStatus == ChatReplyStatus::Pending) {
        return;
    }

    const auto actions = pendingActionsFromResponse(response);
    if (!actions) {
        setPendingActions(std::nullopt);
        requestFailed(u"checkChatGenerationResponse"_s, statusCode);
        return;
    }
    const auto message = response.object();
    if (message.value("role"_L1).toString() != "assistant"_L1 || !message.value("content"_L1).isString()) {
        const auto decisionInFlight = _actionDecisionInFlight;
        requestFailed(QStringLiteral("checkChatGenerationResponse"), statusCode);
        setShowRetryResponseGeneration(!decisionInFlight && _messages.lastMessageIsHuman());
        return;
    }
    _actionDecisionInFlight = false;
    _messages.append(message);
    setPendingActions(actions->toVariantList());
    _chatMessageTaskId = -1;
    _chatPollTimer.stop();
    setThinking(false);
    setRequestInProgress(false);
}

void AssistantController::slotChatSessionChecked(quint64 requestGeneration, const QJsonDocument &json, int statusCode)
{
    if (requestGeneration != _requestGeneration) {
        return;
    }
    const auto response = chatDataFromResponse(json);
    const auto actions = pendingActionsFromResponse(response);
    if (chatReplyStatus(response, statusCode) != ChatReplyStatus::Success || !actions) {
        setPendingActions(std::nullopt);
        requestFailed(QStringLiteral("checkChatSession"), statusCode);
        return;
    }

    const auto session = response.object();
    const auto sessionTitle = session.value("sessionTitle"_L1).toString();
    if (!sessionTitle.isEmpty() && _selectedChatConversationTitle != sessionTitle) {
        _selectedChatConversationTitle = sessionTitle;
        _chatConversations.updateTitle(_selectedChatConversationId, sessionTitle);
        Q_EMIT selectedChatConversationChanged();
    }

    _chatMessageTaskId = AssistantUtils::jsonInteger(session.value("messageTaskId"_L1), AssistantUtils::jsonInteger(session.value("taskId"_L1)));
    if (_chatMessageTaskId > 0) {
        _actionDecisionInFlight = _agencyConfirm.has_value() || !actions->isEmpty();
        _agencyConfirm.reset();
        if (_actionDecisionInFlight) {
            setPendingActions(std::nullopt);
        } else {
            setPendingActions(QVariantList{});
        }
        setThinking(true);
        setRequestInProgress(true);
        _chatPollAttempts = 0;
        if (!_chatPollTimer.isActive()) {
            _chatPollTimer.start();
        }
        return;
    }

    if (_agencyConfirm.has_value()) {
        if (actions->isEmpty() || *actions != QJsonArray::fromVariantList(pendingActions())) {
            beginRequest();
            setPendingActions(actions->toVariantList());
            _error = actions->isEmpty() ? tr("The requested actions are no longer pending.")
                                        : tr("The requested actions have changed. Review them before deciding.");
            Q_EMIT errorChanged();
            setRequestInProgress(false);
            return;
        }
        _client->createChatMessage(_selectedChatConversationId, u"human"_s, {}, QDateTime::currentSecsSinceEpoch(), false, requestGeneration);
        return;
    }

    setPendingActions(actions->toVariantList());
    setShowRetryResponseGeneration(actions->isEmpty() && _messages.lastMessageIsHuman());
    setRequestInProgress(false);
}

void AssistantController::submitChatMessage(const QString &message, quint64 requestGeneration)
{
    setShowRetryResponseGeneration(false);
    setRequestInProgress(true);
    if (_selectedChatConversationId <= 0) {
        _pendingChatMessage = message;
        _client->createChatConversation(message, QDateTime::currentSecsSinceEpoch(), requestGeneration);
        return;
    }
    _client->createChatMessage(_selectedChatConversationId,
                               QStringLiteral("human"),
                               message,
                               QDateTime::currentSecsSinceEpoch(),
                               _messages.rowCount() == 0,
                               requestGeneration);
}

void AssistantController::scheduleSelectedTask(const QString &input, quint64 requestGeneration)
{
    const auto trimmedInput = input.trimmed();
    if (trimmedInput.isEmpty() || _taskType.isEmpty()) {
        return;
    }

    _question = trimmedInput;
    _response = tr("Scheduling assistant task…");
    _error.clear();
    Q_EMIT questionChanged();
    Q_EMIT responseChanged();
    Q_EMIT errorChanged();
    setRequestInProgress(true);
    _client->scheduleTask(trimmedInput, _taskType, requestGeneration);
}

void AssistantController::setRequestInProgress(bool inProgress)
{
    if (_requestInProgress == inProgress) {
        return;
    }
    _requestInProgress = inProgress;
    Q_EMIT requestInProgressChanged();
}

void AssistantController::setThinking(bool thinking)
{
    if (_thinking == thinking) {
        return;
    }
    _thinking = thinking;
    Q_EMIT thinkingChanged();
}

void AssistantController::setShowRetryResponseGeneration(bool show)
{
    if (_showRetryResponseGeneration == show) {
        return;
    }
    _showRetryResponseGeneration = show;
    Q_EMIT showRetryResponseGenerationChanged();
}

void AssistantController::updateSelectedTypeMetadata()
{
    _taskTypeName = _taskTypes.nameForType(_taskType);
    _taskTypeDescription = _taskTypes.descriptionForType(_taskType);
    Q_EMIT selectedTaskTypeChanged();
}

void AssistantController::loadChatConversations(quint64 requestGeneration)
{
    setRequestInProgress(true);
    _client->fetchChatConversations(requestGeneration);
}

void AssistantController::loadChatMessages(qint64 conversationId, quint64 requestGeneration)
{
    setRequestInProgress(true);
    _client->fetchChatMessages(conversationId, requestGeneration);
}

void AssistantController::startChatGeneration(qint64 conversationId, quint64 requestGeneration)
{
    _error.clear();
    Q_EMIT errorChanged();
    setRequestInProgress(true);
    setThinking(true);
    setShowRetryResponseGeneration(false);
    _actionDecisionInFlight = _agencyConfirm.has_value();
    _client->generateChatSession(conversationId, requestGeneration, std::exchange(_agencyConfirm, std::nullopt));
}

void AssistantController::requestFailed(const QString &context, int statusCode)
{
    const auto decisionInFlight = _actionDecisionInFlight;
    resetRequestState();
    setRequestInProgress(false);
    //: %1 is the HTTP status code returned by the server.
    _error = tr("Assistant request failed (%1).").arg(statusCode);
    if (decisionInFlight) {
        _error = tr("The action result could not be retrieved. Reload the conversation to check its status.");
    }
    Q_EMIT errorChanged();
    qCWarning(lcAssistantController) << "Assistant request error:" << context << statusCode;
}

}
