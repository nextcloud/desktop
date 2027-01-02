/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QMetaType>
#include <QString>
#include <QUrl>

namespace OCC
{

/**
 * @brief Describes what a desktop notification refers to.
 *
 * Native notification centres use it to group related notifications and to
 * offer actions on the file or page the notification is about. Every member is
 * optional; an empty context describes a notification without a known origin.
 *
 * @ingroup libsync
 */
struct GuiNotificationContext {
    /// Account::id() of the account the notification belongs to.
    QString accountId{};
    /// Origin within the account: a server app ID such as "spreed", or a client source such as "sync".
    QString source{};
    /// Identifies the notification within its source; a newer notification with the same ID replaces the older one.
    QString itemId{};
    /// Absolute path of an existing local file or folder the notification is about.
    QString localPath{};
    /// Web page the notification is about.
    QUrl link{};
    /// User ID, on the account's server, of the person the notification comes from or is about.
    QString senderUserId{};
};

}

Q_DECLARE_METATYPE(OCC::GuiNotificationContext)
