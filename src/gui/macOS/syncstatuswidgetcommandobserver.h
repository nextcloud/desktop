/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QObject>
#include <QString>

#include <memory>

namespace OCC::Mac
{

/**
 * @brief Receives the pause and resume requests of the sync status widget and control.
 *
 * The widget extension posts them as Darwin notifications, see SyncCommand in
 * shell_integration/MacOSX/SyncStatusWidgetKit.
 */
class SyncStatusWidgetCommandObserver : public QObject
{
    Q_OBJECT

public:
    enum class Command {
        Pause,
        Resume,
    };
    Q_ENUM(Command)

    explicit SyncStatusWidgetCommandObserver(QObject *parent = nullptr);
    ~SyncStatusWidgetCommandObserver() override;

    /// Darwin notification name of @p command, prefixed with the app group.
    [[nodiscard]] static QString notificationName(Command command);

Q_SIGNALS:
    void commandReceived(OCC::Mac::SyncStatusWidgetCommandObserver::Command command);

private:
    void observe(Command command);

    struct Private;
    std::unique_ptr<Private> _d;
};

} // namespace OCC::Mac
