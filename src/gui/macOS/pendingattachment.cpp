/*
 * SPDX-FileCopyrightText: 2027 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "pendingattachment.h"

#include <QFile>
#include <QLoggingCategory>

#include <utility>

Q_DECLARE_LOGGING_CATEGORY(lcMacUserNotificationImage)

namespace OCC::Mac::UserNotification
{

PendingAttachment::PendingAttachment(const std::chrono::milliseconds timeout, Completion completion)
    : _completion(std::move(completion))
{
    _timeoutTimer.setSingleShot(true);
    connect(&_timeoutTimer, &QTimer::timeout, this, [this] {
        qCInfo(lcMacUserNotificationImage) << "Notification picture not ready in time, showing the notification without it.";
        setAttachmentFile({});
    });
    _timeoutTimer.start(timeout);
}

void PendingAttachment::setAttachmentFile(const QString &path)
{
    if (!_completion) {
        if (!path.isEmpty()) {
            QFile::remove(path);
        }
        return;
    }

    _timeoutTimer.stop();
    const auto completion = std::exchange(_completion, {});
    completion(path);
    deleteLater();
}

} // namespace OCC::Mac::UserNotification
