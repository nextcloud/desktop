/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QImage>
#include <QObject>
#include <QString>
#include <QTimer>

#include <chrono>
#include <functional>

/**
 * @brief Pictures for macOS notifications.
 *
 * The User Notifications framework only accepts pictures as files, which it moves
 * into its own store once a notification is scheduled.
 */
namespace OCC::Mac::UserNotification
{

/// Edge length, in pixels, of a sender avatar requested from the server.
inline constexpr auto senderAvatarSize = 512;

/**
 * Writes image as a PNG file with a unique name into directory, which is created if needed.
 * Returns the path of the file, or an empty string if the image is null or could not be written.
 */
[[nodiscard]] QString writeAttachmentImage(const QImage &image, const QString &directory);

/**
 * @brief Waits for the attachment file of a notification for at most a timeout.
 *
 * Calls the completion once, with the path handed to setAttachmentFile(), or with an
 * empty path when the timeout expires first, and deletes itself afterwards. A file
 * handed over after that is removed, as nothing would use it.
 */
class PendingAttachment : public QObject
{
    Q_OBJECT

public:
    using Completion = std::function<void(const QString &attachmentPath)>;

    PendingAttachment(std::chrono::milliseconds timeout, Completion completion);

public Q_SLOTS:
    /// An empty path means that no picture could be made; the completion runs at once.
    void setAttachmentFile(const QString &path);

private:
    QTimer _timeoutTimer;
    Completion _completion;
};

/// Requests a Quick Look thumbnail without falling back to a generic file icon.
void requestFileThumbnail(const QString &localPath, QString directory, PendingAttachment *pending);

/**
 * Fetches the avatar of userId from the server of the account with accountId and hands
 * it to pending as a circular PNG written into directory, or an empty path if there is
 * no such account or the server has no avatar. The request is aborted when pending is
 * deleted.
 */
void requestSenderAvatar(const QString &accountId, const QString &userId, const QString &directory, PendingAttachment *pending);

} // namespace OCC::Mac::UserNotification
