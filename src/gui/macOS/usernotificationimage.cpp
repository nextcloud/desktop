/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "usernotificationimage.h"

#include "accountmanager.h"
#include "networkjobs.h"

#include <QDir>
#include <QFile>
#include <QLoggingCategory>
#include <QTemporaryFile>

Q_LOGGING_CATEGORY(lcMacUserNotificationImage, "nextcloud.gui.macusernotificationimage", QtInfoMsg)

namespace OCC::Mac::UserNotification
{

namespace
{

constexpr auto attachmentFileTemplate = "notification-XXXXXX.png";
constexpr auto attachmentImageFormat = "PNG";

} // anonymous namespace

QString writeAttachmentImage(const QImage &image, const QString &directory)
{
    if (image.isNull() || !QDir().mkpath(directory)) {
        return {};
    }

    QTemporaryFile file(QDir(directory).filePath(QString::fromLatin1(attachmentFileTemplate)));
    file.setAutoRemove(false);
    if (!file.open()) {
        qCWarning(lcMacUserNotificationImage) << "Could not create notification attachment in" << directory << file.errorString();
        return {};
    }

    if (!image.save(&file, attachmentImageFormat)) {
        qCWarning(lcMacUserNotificationImage) << "Could not write notification attachment" << file.fileName();
        file.remove();
        return {};
    }

    return file.fileName();
}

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

void requestSenderAvatar(const QString &accountId, const QString &userId, const QString &directory, PendingAttachment *pending)
{
    const auto accounts = AccountManager::instance()->accounts();
    const auto accountIt = std::find_if(accounts.cbegin(), accounts.cend(), [&accountId](const AccountStatePtr &accountState) {
        return accountState->account()->id() == accountId;
    });
    if (accountIt == accounts.cend()) {
        pending->setAttachmentFile({});
        return;
    }

    const auto avatarJob = new AvatarJob((*accountIt)->account(), userId, senderAvatarSize, pending);
    QObject::connect(avatarJob, &AvatarJob::avatarPixmap, pending, [pending, directory](const QImage &avatar) {
        pending->setAttachmentFile(writeAttachmentImage(AvatarJob::makeCircularAvatar(avatar), directory));
    });
    avatarJob->start();
}

} // namespace OCC::Mac::UserNotification
