/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "accountstate.h"
#include "assistantconversationmodel.h"
#include "assistantmessagemodel.h"
#include "assistanttaskmodel.h"
#include "assistanttasktypemodel.h"

#include <QAbstractItemModel>
#include <QColor>
#include <QJsonArray>
#include <QJsonDocument>
#include <QObject>
#include <QQuickTextDocument>
#include <QTextFragment>
#include <QTimer>
#include <QUrl>
#include <QVariantMap>

#include <optional>

namespace OCC
{

class AssistantClient;

/** @brief Owns the Assistant state and workflows exposed to QML for one account. */
class AssistantController final : public QObject
{
    Q_OBJECT
    Q_PROPERTY(QAbstractItemModel *taskTypes READ taskTypes CONSTANT)
    Q_PROPERTY(QAbstractItemModel *tasks READ tasks CONSTANT)
    Q_PROPERTY(QAbstractItemModel *chatConversations READ chatConversations CONSTANT)
    Q_PROPERTY(QAbstractItemModel *messages READ messages CONSTANT)
    Q_PROPERTY(QVariantList pendingActions READ pendingActions NOTIFY pendingActionsChanged)
    Q_PROPERTY(bool chatSubmissionBlocked READ chatSubmissionBlocked NOTIFY pendingActionsChanged)
    Q_PROPERTY(bool canConfirmPendingActions READ canConfirmPendingActions NOTIFY pendingActionsChanged)
    Q_PROPERTY(QString question READ question NOTIFY questionChanged)
    Q_PROPERTY(QString response READ response NOTIFY responseChanged)
    Q_PROPERTY(QString error READ error NOTIFY errorChanged)
    Q_PROPERTY(bool requestInProgress READ requestInProgress NOTIFY requestInProgressChanged)
    Q_PROPERTY(bool assistantEnabled READ assistantEnabled NOTIFY assistantEnabledChanged)
    Q_PROPERTY(bool accountConnected READ accountConnected NOTIFY accountConnectedChanged)
    Q_PROPERTY(QString selectedTaskTypeId READ selectedTaskTypeId NOTIFY selectedTaskTypeChanged)
    Q_PROPERTY(QString selectedTaskTypeName READ selectedTaskTypeName NOTIFY selectedTaskTypeChanged)
    Q_PROPERTY(QString selectedTaskTypeDescription READ selectedTaskTypeDescription NOTIFY selectedTaskTypeChanged)
    Q_PROPERTY(bool selectedTaskTypeIsChat READ selectedTaskTypeIsChat NOTIFY selectedTaskTypeChanged)
    Q_PROPERTY(qint64 selectedChatConversationId READ selectedChatConversationId NOTIFY selectedChatConversationChanged)
    Q_PROPERTY(QString selectedChatConversationTitle READ selectedChatConversationTitle NOTIFY selectedChatConversationChanged)
    Q_PROPERTY(bool thinking READ thinking NOTIFY thinkingChanged)
    Q_PROPERTY(bool showRetryResponseGeneration READ showRetryResponseGeneration NOTIFY showRetryResponseGenerationChanged)

public:
    /** @brief Creates a controller for the given account. */
    explicit AssistantController(const AccountStatePtr &accountState, QObject *parent = nullptr);
    /** @brief Creates a controller and takes ownership of an injected client. */
    AssistantController(const AccountStatePtr &accountState, AssistantClient *client, QObject *parent);

    /** @brief Returns the available task-type model. */
    [[nodiscard]] QAbstractItemModel *taskTypes();
    /** @brief Returns the task model for the selected type. */
    [[nodiscard]] QAbstractItemModel *tasks();
    /** @brief Returns the chat-conversation model. */
    [[nodiscard]] QAbstractItemModel *chatConversations();
    /** @brief Returns the selected conversation's message model. */
    [[nodiscard]] QAbstractItemModel *messages();
    /** @brief Returns the most recently submitted input. */
    [[nodiscard]] QString question() const;
    /** @brief Returns transient request status text. */
    [[nodiscard]] QString response() const;
    /** @brief Returns the last user-visible request error. */
    [[nodiscard]] QString error() const;
    /** @brief Returns whether an Assistant request is active. */
    [[nodiscard]] bool requestInProgress() const;
    /** @brief Returns whether the account advertises Assistant support. */
    [[nodiscard]] bool assistantEnabled() const;
    /** @brief Returns whether the account is connected. */
    [[nodiscard]] bool accountConnected() const;
    /** @brief Returns the selected task type identifier. */
    [[nodiscard]] QString selectedTaskTypeId() const;
    /** @brief Returns the selected task type name. */
    [[nodiscard]] QString selectedTaskTypeName() const;
    /** @brief Returns the selected task type description. */
    [[nodiscard]] QString selectedTaskTypeDescription() const;
    /** @brief Returns whether the selected type uses the chat workflow. */
    [[nodiscard]] bool selectedTaskTypeIsChat() const;
    /** @brief Returns the selected chat conversation identifier. */
    [[nodiscard]] qint64 selectedChatConversationId() const;
    /** @brief Returns the selected chat conversation title. */
    [[nodiscard]] QString selectedChatConversationTitle() const;
    /** @brief Returns whether a chat response is being generated. */
    [[nodiscard]] bool thinking() const;
    /** @brief Returns whether retrying chat response generation is available. */
    [[nodiscard]] bool showRetryResponseGeneration() const;

    /// Returns the selected conversation's actions awaiting a decision.
    [[nodiscard]] QVariantList pendingActions() const;
    [[nodiscard]] bool chatSubmissionBlocked() const;
    [[nodiscard]] bool canConfirmPendingActions() const;
    Q_INVOKABLE [[nodiscard]] bool hasActionDetails(const QVariant &value) const;

    /// Creates an attachment loader owned by its QML card.
    Q_INVOKABLE QObject *createAttachment(const QVariantMap &attachment, QObject *owner);
    /// Adds same-account file links in Markdown to the server's attachment list.
    Q_INVOKABLE [[nodiscard]] QVariantList chatAttachments(const QString &text, const QVariantList &attachments) const;
    /// Resolves HTTP links against this account, rejecting other URL schemes.
    Q_INVOKABLE [[nodiscard]] QUrl chatLinkUrl(const QString &link) const;
    /// Colors and underlines chat links without changing their destinations or other formatting.
    Q_INVOKABLE void styleChatLinks(const QQuickTextDocument *document, const QColor &color) const;

public Q_SLOTS:
    /// Accepts or rejects the displayed pending actions.
    void answerPendingActions(bool confirm);
    /** @brief Loads task types and data for the selected type. */
    void loadData();
    /** @brief Selects a task type and loads its data. */
    void selectTaskType(const QString &taskTypeId);
    /** @brief Reloads tasks for the selected non-chat type. */
    void refreshTasks();
    /** @brief Deletes a task and reloads the task list. */
    void deleteTask(qint64 taskId);
    /** @brief Schedules a new task using an existing task's input. */
    void retryTask(qint64 taskId);
    /** @brief Selects a chat conversation and loads its messages. */
    void selectChatConversation(qint64 conversationId);
    /// Deletes a conversation after user confirmation.
    void deleteChatConversation(qint64 conversationId);
    /** @brief Clears the selected conversation for a new chat. */
    void startNewChat();
    /** @brief Restarts response generation for the selected conversation. */
    void retryResponseGeneration();
    /** @brief Submits text to the selected task or chat workflow. */
    void submitQuestion(const QString &question);
    /** @brief Clears transient Assistant and conversation state. */
    void clear();

Q_SIGNALS:
    void pendingActionsChanged();
    void questionChanged();
    void responseChanged();
    void errorChanged();
    void requestInProgressChanged();
    void assistantEnabledChanged();
    void accountConnectedChanged();
    void selectedTaskTypeChanged();
    void selectedChatConversationChanged();
    void thinkingChanged();
    void showRetryResponseGenerationChanged();

private Q_SLOTS:
    void pollTasks();
    void pollChatGeneration();
    void slotTaskTypesFetched(quint64 requestGeneration, const QJsonDocument &json, int statusCode);
    void slotTasksFetched(quint64 requestGeneration, const QJsonDocument &json, int statusCode);
    void slotTaskScheduled(quint64 requestGeneration, const QJsonDocument &json, int statusCode);
    void slotTaskDeleted(quint64 requestGeneration, int statusCode);
    void slotChatConversationsFetched(quint64 requestGeneration, const QJsonDocument &json, int statusCode);
    void slotChatConversationDeleted(quint64 requestGeneration, qint64 conversationId, const QJsonDocument &json, int statusCode);
    void slotChatMessagesFetched(quint64 requestGeneration, const QJsonDocument &json, int statusCode);
    void slotChatConversationCreated(quint64 requestGeneration, const QJsonDocument &json, int statusCode);
    void slotChatMessageCreated(quint64 requestGeneration, const QJsonDocument &json, int statusCode);
    void slotChatSessionGenerationStarted(quint64 requestGeneration, const QJsonDocument &json, int statusCode);
    void slotChatGenerationChecked(quint64 requestGeneration, const QJsonDocument &json, int statusCode);
    void slotChatSessionChecked(quint64 requestGeneration, const QJsonDocument &json, int statusCode);

private:
    [[nodiscard]] static QList<QTextFragment> linkFragments(const QTextDocument &document);
    [[nodiscard]] static std::optional<QJsonArray> pendingActionsFromResponse(const QJsonDocument &response);
    void setPendingActions(std::optional<QVariantList> actions);
    void resetChatActions();
    quint64 beginRequest();
    quint64 resetRequestState();
    void refreshTasks(quint64 requestGeneration);
    void submitChatMessage(const QString &message, quint64 requestGeneration);
    void scheduleSelectedTask(const QString &input, quint64 requestGeneration);
    void setRequestInProgress(bool inProgress);
    void setThinking(bool thinking);
    void setShowRetryResponseGeneration(bool show);
    void updateSelectedTypeMetadata();
    void loadChatConversations(quint64 requestGeneration);
    void loadChatMessages(qint64 conversationId, quint64 requestGeneration);
    void startChatGeneration(qint64 conversationId, quint64 requestGeneration);
    void requestFailed(const QString &context, int statusCode);

    // A missing list means the session must be checked before sending another message.
    std::optional<QVariantList> _pendingActions = QVariantList{};
    std::optional<bool> _agencyConfirm;
    bool _actionDecisionInFlight = false;
    AccountStatePtr _accountState;
    AccountPtr _account;
    AssistantClient *_client = nullptr;
    AssistantTaskTypeModel _taskTypes;
    AssistantTaskModel _tasks;
    AssistantConversationModel _chatConversations;
    AssistantMessageModel _messages;
    QTimer _taskPollTimer;
    QTimer _chatPollTimer;
    quint64 _requestGeneration = 0;
    int _taskPollAttempts = 0;
    int _maxTaskPollAttempts = 60;
    int _chatPollAttempts = 0;
    int _maxChatPollAttempts = 30;
    qint64 _taskId = -1;
    QString _taskType;
    QString _taskTypeName;
    QString _taskTypeDescription;
    QString _question;
    QString _pendingQuestion;
    QString _response;
    QString _error;
    qint64 _selectedChatConversationId = -1;
    QString _selectedChatConversationTitle;
    qint64 _chatMessageTaskId = -1;
    QString _pendingChatMessage;
    bool _requestInProgress = false;
    bool _thinking = false;
    bool _showRetryResponseGeneration = false;

    Q_DISABLE_COPY_MOVE(AssistantController)
};

}
