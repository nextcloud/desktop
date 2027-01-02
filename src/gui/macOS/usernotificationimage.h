/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QImage>
#include <QString>

namespace OCC::Mac::UserNotification
{

class PendingAttachment;

/// Returns the path to a temporary PNG in the given directory, or an empty string on failure.
[[nodiscard]] QString writeAttachmentImage(const QImage &image, const QString &directory);

/// Requests a Quick Look thumbnail without falling back to a generic file icon.
void requestFileThumbnail(const QString &localPath, QString directory, PendingAttachment *pending);

/// Fetches a circular avatar from the account's server. Deleting pending cancels the request.
void requestSenderAvatar(const QString &accountId, const QString &userId, const QString &directory, PendingAttachment *pending);

} // namespace OCC::Mac::UserNotification
