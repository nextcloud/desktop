/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "guinotificationcontext.h"

#include <QLatin1StringView>
#include <QString>

#include <chrono>

/**
 * @brief How desktop notifications are presented by the macOS User Notifications framework.
 *
 * Maps a notification to the category, thread and request identifiers of a
 * UNNotificationRequest, to the picture it shows, and a click on a notification or
 * one of its actions to what the client does. Free of Objective-C so that the
 * mapping can be unit-tested.
 */
namespace OCC::Mac::UserNotification
{

inline constexpr auto generalCategory = QLatin1StringView("GENERAL");
inline constexpr auto updateCategory = QLatin1StringView("UPDATE");
inline constexpr auto talkMessageCategory = QLatin1StringView("TALK_MESSAGE");
/// A notification about an existing local file or folder.
inline constexpr auto localFileCategory = QLatin1StringView("LOCAL_FILE");
/// A notification about a web page, such as a server notification with a link.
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

struct Presentation {
    QString categoryIdentifier;
    /// Notification Center stacks notifications with the same thread identifier.
    QString threadIdentifier;
    /// A notification replaces an earlier one with the same request identifier.
    QString requestIdentifier;
};

/**
 * Notifications of one account and source share a thread ("<account>/<source>").
 * A context with an item ID gets a request identifier of its own, so it stacks with
 * the other notifications of its thread; without one it replaces the previous
 * notification of the same kind in that thread. General notifications about a local
 * file or a web page get a category that offers actions on it.
 */
[[nodiscard]] Presentation presentation(Kind kind, const GuiNotificationContext &context);

/// The picture a notification shows as its attachment.
enum class Image {
    None,
    /// Quick Look thumbnail of GuiNotificationContext::localPath.
    FileThumbnail,
    /// Avatar of GuiNotificationContext::senderUserId from the account's server.
    SenderAvatar,
};

/// How long a notification waits for its picture before it is shown without one.
inline constexpr std::chrono::milliseconds imageTimeout{2000};

/**
 * Notifications about a local file show its thumbnail; other general notifications
 * and Talk messages from a user of the account's server show that user's avatar.
 * Update notifications and notifications without either show no picture.
 */
[[nodiscard]] Image image(Kind kind, const GuiNotificationContext &context);

enum class Response {
    None,
    DownloadUpdate,
    ReplyToTalkMessage,
    OpenFile,
    ShowFileInFinder,
    OpenLink,
};

/**
 * What to do when the user responds to a notification of categoryIdentifier.
 * actionIdentifier is empty when the user clicked the notification itself.
 */
[[nodiscard]] Response response(const QString &categoryIdentifier, const QString &actionIdentifier);

} // namespace OCC::Mac::UserNotification
