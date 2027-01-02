/*
 * SPDX-FileCopyrightText: 2027 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "usernotificationrequest.h"
#include "pendingattachment.h"
#include "usernotificationimage.h"

#include <QDir>
#include <QFile>
#include <QLoggingCategory>

#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <UserNotifications/UserNotifications.h>

Q_LOGGING_CATEGORY(lcMacNotificationRequest, "nextcloud.gui.macnotificationrequest", QtInfoMsg)

namespace OCC::Mac::UserNotification
{

namespace
{

constexpr auto imageTimeout = std::chrono::seconds{2};
constexpr NSTimeInterval notificationDeliveryDelay = 1;
NSString *const attachmentIdentifier = @"image";
constexpr auto attachmentDirectoryName = "notification-attachments";

QString attachmentDirectory()
{
    return QDir::temp().filePath(QString::fromLatin1(attachmentDirectoryName));
}

void scheduleNotificationRequest(UNMutableNotificationContent *content, const QString &requestIdentifier, const QString attachmentPath)
{
    if (!attachmentPath.isEmpty()) {
        NSError *error = nil;
        UNNotificationAttachment *const attachment =
            [UNNotificationAttachment attachmentWithIdentifier:attachmentIdentifier
                                                           URL:[NSURL fileURLWithPath:attachmentPath.toNSString()]
                                                       options:@{UNNotificationAttachmentOptionsTypeHintKey : UTTypePNG.identifier}
                                                         error:&error];
        if (attachment) {
            content.attachments = @[ attachment ];
        } else {
            qCWarning(lcMacNotificationRequest) << "Could not attach picture to notification:" << QString::fromNSString(error.localizedDescription);
            QFile::remove(attachmentPath);
        }
    }

    UNTimeIntervalNotificationTrigger *const trigger = [UNTimeIntervalNotificationTrigger triggerWithTimeInterval:notificationDeliveryDelay repeats:NO];
    UNNotificationRequest *const request = [UNNotificationRequest requestWithIdentifier:requestIdentifier.toNSString() content:content trigger:trigger];

    const auto completion = ^(NSError *error) {
        if (error) {
            qCWarning(lcMacNotificationRequest) << "Could not schedule notification:" << QString::fromNSString(error.localizedDescription);
        }
        // Notification Center keeps its own copy once scheduling completes.
        if (!attachmentPath.isEmpty()) {
            QFile::remove(attachmentPath);
        }
    };
    [UNUserNotificationCenter.currentNotificationCenter addNotificationRequest:request withCompletionHandler:completion];
}

} // namespace

void addRequest(UNMutableNotificationContent *content, const Kind kind, const GuiNotificationContext &context)
{
    const auto identifiers = presentation(kind, context);
    content.categoryIdentifier = identifiers.categoryIdentifier.toNSString();
    content.threadIdentifier = identifiers.threadIdentifier.toNSString();

    const auto schedule = [content, requestIdentifier = identifiers.requestIdentifier](const QString &path) {
        scheduleNotificationRequest(content, requestIdentifier, path);
    };

    switch (image(kind, context)) {
    case Image::FileThumbnail:
        requestFileThumbnail(context.localPath, attachmentDirectory(), new PendingAttachment(imageTimeout, schedule));
        break;
    case Image::SenderAvatar:
        requestSenderAvatar(context.accountId, context.senderUserId, attachmentDirectory(), new PendingAttachment(imageTimeout, schedule));
        break;
    case Image::None:
        schedule({});
        break;
    }
}

} // namespace OCC::Mac::UserNotification
