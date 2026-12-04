/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "syncstatuswidgetcommandobserver.h"

#include <QByteArray>
#include <QElapsedTimer>
#include <QJsonObject>
#include <QObject>
#include <QString>
#include <QTimer>

#include <chrono>
#include <functional>

namespace OCC
{

class AccountState;

namespace Mac
{

/**
 * @brief Publishes the sync status for the macOS sync status widget and Control Center control.
 *
 * The widget extension is sandboxed and only runs while the system renders it, so it cannot ask
 * the client. Instead the client keeps a JSON snapshot in the shared app group container and asks
 * WidgetKit to reload the widgets whenever the snapshot changes. The format is decoded by
 * SyncStatusSnapshot in shell_integration/MacOSX/SyncStatusWidgetKit.
 *
 * WidgetKit limits how often an app in the background may reload widgets, so changes are
 * coalesced and published at most once per minimumInterval, and only if the snapshot differs
 * from the last published one.
 */
class SyncStatusWidgetPublisher : public QObject
{
    Q_OBJECT

public:
    /// Format version understood by the widget extension.
    static constexpr auto snapshotVersion = 1;

    static constexpr std::chrono::milliseconds defaultCoalesceDelay{1000};
    static constexpr std::chrono::milliseconds defaultMinimumInterval{15000};

    using ReloadWidgets = std::function<void()>;

    /**
     * @param snapshotPath file the snapshot is written to
     * @param reloadWidgets called after each successfully published snapshot
     * @param coalesceDelay how long to wait for further changes before publishing
     * @param minimumInterval shortest time between two scheduled publications
     */
    SyncStatusWidgetPublisher(const QString &snapshotPath,
                              ReloadWidgets reloadWidgets,
                              std::chrono::milliseconds coalesceDelay = defaultCoalesceDelay,
                              std::chrono::milliseconds minimumInterval = defaultMinimumInterval,
                              QObject *parent = nullptr);

    /// Builds the snapshot from the current accounts and sync folders.
    [[nodiscard]] static QJsonObject snapshot(bool clientRunning);

    /// Builds the part of the snapshot that describes one account.
    [[nodiscard]] static QJsonObject accountStatus(const AccountState &accountState);

public Q_SLOTS:
    /// Publishes the current status right away, for changes the user is waiting to see.
    void publishNow();

    /// Publishes that the client is no longer running and ignores all later changes.
    void publishClientStopped();

    /// Pauses or resumes all sync folders as requested by a widget or control.
    void applyCommand(OCC::Mac::SyncStatusWidgetCommandObserver::Command command);

private:
    void connectAccount(const AccountState *accountState);
    void schedulePublish();
    void publish(const QJsonObject &snapshot);

    QString _snapshotPath;
    ReloadWidgets _reloadWidgets;
    std::chrono::milliseconds _coalesceDelay;
    std::chrono::milliseconds _minimumInterval;
    QTimer _publishTimer;
    QElapsedTimer _sinceLastPublish;
    QByteArray _lastPublished;
    bool _clientStopped = false;
};

} // namespace Mac

} // namespace OCC
