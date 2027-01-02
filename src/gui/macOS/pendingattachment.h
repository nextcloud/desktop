/*
 * SPDX-FileCopyrightText: 2027 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QObject>
#include <QString>
#include <QTimer>

#include <chrono>
#include <functional>

namespace OCC::Mac::UserNotification
{

/// Completes once when the image is ready or the timeout expires, then deletes itself.
/// On timeout the callback receives an empty path. Late files are discarded.
class PendingAttachment : public QObject
{
    Q_OBJECT

public:
    using Completion = std::function<void(const QString &attachmentPath)>;

    PendingAttachment(std::chrono::milliseconds timeout, Completion completion);

public Q_SLOTS:
    /// Pass an empty path to send the notification without an image.
    void setAttachmentFile(const QString &path);

private:
    QTimer _timeoutTimer;
    Completion _completion;
};

} // namespace OCC::Mac::UserNotification
