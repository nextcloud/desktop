/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "guinotificationcontext.h"

#include <QLatin1StringView>
#include <QString>

namespace OCC::Mac::UserNotification
{

inline constexpr auto generalCategory = QLatin1StringView("GENERAL");
inline constexpr auto updateCategory = QLatin1StringView("UPDATE");
inline constexpr auto talkMessageCategory = QLatin1StringView("TALK_MESSAGE");
inline constexpr auto localFileCategory = QLatin1StringView("LOCAL_FILE");
inline constexpr auto webLinkCategory = QLatin1StringView("WEB_LINK");

inline constexpr auto downloadUpdateAction = QLatin1StringView("DOWNLOAD_ACTION");
inline constexpr auto talkReplyAction = QLatin1StringView("TALK_REPLY_ACTION");
inline constexpr auto openFileAction = QLatin1StringView("OPEN_FILE_ACTION");
inline constexpr auto showInFinderAction = QLatin1StringView("SHOW_IN_FINDER_ACTION");
inline constexpr auto openLinkAction = QLatin1StringView("OPEN_LINK_ACTION");

enum class Kind {
    General,
    Update,
    TalkMessage,
};

enum class Image {
    None,
    /// Quick Look thumbnail of GuiNotificationContext::localPath.
    FileThumbnail,
    /// Avatar of GuiNotificationContext::senderUserId from the account's server.
    SenderAvatar,
};

enum class Response {
    None,
    DownloadUpdate,
    ReplyToTalkMessage,
    OpenFile,
    ShowFileInFinder,
    OpenLink,
};

struct Presentation {
    QString categoryIdentifier;
    /// Notification Center stacks notifications with the same thread identifier.
    QString threadIdentifier;
    /// A notification replaces an earlier one with the same request identifier.
    QString requestIdentifier;
};

[[nodiscard]] Presentation presentation(Kind kind, const GuiNotificationContext &context);
[[nodiscard]] Image image(Kind kind, const GuiNotificationContext &context);

/// An empty action identifier means the user clicked the notification itself.
[[nodiscard]] Response response(const QString &categoryIdentifier, const QString &actionIdentifier);

} // namespace OCC::Mac::UserNotification
