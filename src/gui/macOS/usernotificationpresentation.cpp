/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "usernotificationpresentation.h"

#include <QStringList>

namespace OCC::Mac::UserNotification
{

namespace
{

constexpr auto identifierSeparator = QLatin1Char('/');

QString joinNonEmpty(const QStringList &parts)
{
    QStringList nonEmptyParts;
    for (const auto &part : parts) {
        if (!part.isEmpty()) {
            nonEmptyParts.append(part);
        }
    }
    return nonEmptyParts.join(identifierSeparator);
}

QString generalCategoryFor(const GuiNotificationContext &context)
{
    if (!context.localPath.isEmpty()) {
        return localFileCategory;
    }
    if (context.link.isValid()) {
        return webLinkCategory;
    }
    return generalCategory;
}

QString requestIdentifierPrefixFor(const Kind kind)
{
    switch (kind) {
    case Kind::Update:
        return QStringLiteral("NCUpdateNotification");
    case Kind::TalkMessage:
        return QStringLiteral("NCTalkMessageNotification");
    case Kind::General:
        break;
    }
    return QStringLiteral("NCUserNotification");
}

} // anonymous namespace

Presentation presentation(const Kind kind, const GuiNotificationContext &context)
{
    Presentation result;

    switch (kind) {
    case Kind::Update:
        result.categoryIdentifier = updateCategory;
        break;
    case Kind::TalkMessage:
        result.categoryIdentifier = talkMessageCategory;
        break;
    case Kind::General:
        result.categoryIdentifier = generalCategoryFor(context);
        break;
    }

    result.threadIdentifier = joinNonEmpty({context.accountId, context.source});

    const auto requestIdentifierPrefix = requestIdentifierPrefixFor(kind);
    result.requestIdentifier =
        context.itemId.isEmpty() ? requestIdentifierPrefix : joinNonEmpty({requestIdentifierPrefix, result.threadIdentifier, context.itemId});

    return result;
}

Image image(const Kind kind, const GuiNotificationContext &context)
{
    const auto hasSenderAvatar = !context.accountId.isEmpty() && !context.senderUserId.isEmpty();

    switch (kind) {
    case Kind::Update:
        return Image::None;
    case Kind::TalkMessage:
        return hasSenderAvatar ? Image::SenderAvatar : Image::None;
    case Kind::General:
        break;
    }

    if (!context.localPath.isEmpty()) {
        return Image::FileThumbnail;
    }
    return hasSenderAvatar ? Image::SenderAvatar : Image::None;
}

Response response(const QString &categoryIdentifier, const QString &actionIdentifier)
{
    const auto isDefaultAction = actionIdentifier.isEmpty();

    if (categoryIdentifier == updateCategory) {
        if (isDefaultAction || actionIdentifier == downloadUpdateAction) {
            return Response::DownloadUpdate;
        }
    } else if (categoryIdentifier == talkMessageCategory) {
        if (actionIdentifier == talkReplyAction) {
            return Response::ReplyToTalkMessage;
        }
    } else if (categoryIdentifier == localFileCategory) {
        if (actionIdentifier == openFileAction) {
            return Response::OpenFile;
        }
        if (isDefaultAction || actionIdentifier == showInFinderAction) {
            return Response::ShowFileInFinder;
        }
    } else if (categoryIdentifier == webLinkCategory) {
        if (isDefaultAction || actionIdentifier == openLinkAction) {
            return Response::OpenLink;
        }
    }

    return Response::None;
}

} // namespace OCC::Mac::UserNotification
