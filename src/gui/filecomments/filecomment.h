/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QDateTime>
#include <QList>
#include <QString>

namespace OCC
{

/// One comment on a file, as returned by the comments DAV endpoint.
struct FileComment {
    /// A user, group or other entity mentioned in the message.
    struct Mention {
        QString type;
        QString id;
        QString displayName;
    };

    QString id;
    QString verb;
    QString actorType;
    QString actorId;
    QString actorDisplayName;
    QString message;
    /// The creation time exactly as sent by the server, used as read marker.
    QString rawCreationDateTime;
    QDateTime creationDateTime;
    bool isUnread = false;
    QList<Mention> mentions;

    /// Whether the comment mentions the user with the given user ID.
    [[nodiscard]] bool mentionsUser(const QString &userId) const;

    /// The message with "@id" mentions replaced by "@display name".
    [[nodiscard]] QString displayMessage() const;
};

}
