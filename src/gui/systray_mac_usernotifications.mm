/*
 * SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include <QCoreApplication>
#include <QDir>
#include <QFile>
#include <QImage>
#include <QLoggingCategory>
#include <QPointer>
#include <QString>
#include <QUrl>

#import <Cocoa/Cocoa.h>
#import <QuickLookThumbnailing/QuickLookThumbnailing.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <UserNotifications/UserNotifications.h>

#include "account.h"
#include "accountstate.h"
#include "accountmanager.h"
#include "config.h"
#include "guiutility.h"
#include "openfilemanager.h"
#include "systray.h"
#include "activity/talkreply.h"
#include "macOS/usernotificationimage.h"
#include "macOS/usernotificationpresentation.h"

static_assert(__has_feature(objc_arc), "systray_mac_usernotifications requires ARC.");

Q_LOGGING_CATEGORY(lcMacSystrayUserNotifications, "nextcloud.gui.macsystrayusernotifications")

/************************* Private utility functions *************************/

namespace {

namespace UserNotification = OCC::Mac::UserNotification;

NSString * const localPathUserInfoKey = @"localPath";
NSString * const linkUserInfoKey = @"link";
constexpr auto talkAppId = QLatin1StringView("spreed");
constexpr NSTimeInterval notificationDeliveryDelay = 1;
NSString * const attachmentIdentifier = @"image";
constexpr auto attachmentDirectoryName = "notification-attachments";
/// Edge length, in points, of the file thumbnail shown in a notification.
constexpr CGFloat fileThumbnailSize = 320;
constexpr size_t thumbnailBitsPerComponent = 8;

NSString *toNSString(const QLatin1StringView identifier)
{
    return QString(identifier).toNSString();
}

QString attachmentDirectory()
{
    return QDir::temp().filePath(QString::fromLatin1(attachmentDirectoryName));
}

void scheduleNotificationRequest(UNMutableNotificationContent *content, const QString &requestIdentifier, const QString &attachmentPath)
{
    if (!attachmentPath.isEmpty()) {
        NSError *error = nil;
        UNNotificationAttachment * const attachment = [UNNotificationAttachment attachmentWithIdentifier:attachmentIdentifier
                                                                                                     URL:[NSURL fileURLWithPath:attachmentPath.toNSString()]
                                                                                                 options:@{UNNotificationAttachmentOptionsTypeHintKey: UTTypePNG.identifier}
                                                                                                   error:&error];
        if (attachment) {
            content.attachments = @[attachment];
        } else {
            qCWarning(lcMacSystrayUserNotifications) << "Could not attach picture to notification:" << QString::fromNSString(error.localizedDescription);
            QFile::remove(attachmentPath);
        }
    }

    UNTimeIntervalNotificationTrigger * const trigger = [UNTimeIntervalNotificationTrigger triggerWithTimeInterval:notificationDeliveryDelay repeats:NO];
    UNNotificationRequest * const request = [UNNotificationRequest requestWithIdentifier:requestIdentifier.toNSString()
                                                                                 content:content
                                                                                 trigger:trigger];

    // Blocks capture references by reference, so the block needs its own copy of the path.
    const QString scheduledAttachmentPath = attachmentPath;
    [UNUserNotificationCenter.currentNotificationCenter addNotificationRequest:request withCompletionHandler:^(NSError * _Nullable error) {
        if (error) {
            qCWarning(lcMacSystrayUserNotifications) << "Could not schedule notification:" << QString::fromNSString(error.localizedDescription);
        }
        // A scheduled notification keeps its own copy of the attachment.
        if (!scheduledAttachmentPath.isEmpty()) {
            QFile::remove(scheduledAttachmentPath);
        }
    }];
}

QImage imageFromCGImage(const CGImageRef cgImage)
{
    QImage image(static_cast<int>(CGImageGetWidth(cgImage)), static_cast<int>(CGImageGetHeight(cgImage)), QImage::Format_ARGB32_Premultiplied);
    image.fill(Qt::transparent);

    const CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    const CGContextRef context = CGBitmapContextCreate(image.bits(),
                                                       image.width(),
                                                       image.height(),
                                                       thumbnailBitsPerComponent,
                                                       image.bytesPerLine(),
                                                       colorSpace,
                                                       kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Host);
    CGColorSpaceRelease(colorSpace);
    if (!context) {
        return {};
    }
    CGContextDrawImage(context, CGRectMake(0, 0, image.width(), image.height()), cgImage);
    CGContextRelease(context);
    return image;
}

/// Hands a Quick Look thumbnail of localPath to pending; file types Quick Look only has an icon for get none.
void requestFileThumbnail(const QString &localPath, UserNotification::PendingAttachment *pending)
{
    QLThumbnailGenerationRequest * const request =
        [[QLThumbnailGenerationRequest alloc] initWithFileAtURL:[NSURL fileURLWithPath:localPath.toNSString()]
                                                           size:CGSizeMake(fileThumbnailSize, fileThumbnailSize)
                                                          scale:NSScreen.mainScreen ? NSScreen.mainScreen.backingScaleFactor : 1
                                            representationTypes:QLThumbnailGenerationRequestRepresentationTypeThumbnail];

    const QPointer<UserNotification::PendingAttachment> pendingPointer(pending);
    const auto directory = attachmentDirectory();
    [QLThumbnailGenerator.sharedGenerator generateBestRepresentationForRequest:request
                                                             completionHandler:^(QLThumbnailRepresentation * _Nullable thumbnail, NSError * _Nullable error) {
        QString attachmentPath;
        if (thumbnail && thumbnail.type == QLThumbnailRepresentationTypeThumbnail) {
            attachmentPath = UserNotification::writeAttachmentImage(imageFromCGImage(thumbnail.CGImage), directory);
        } else if (error) {
            qCDebug(lcMacSystrayUserNotifications) << "No thumbnail for notification:" << QString::fromNSString(error.localizedDescription);
        }

        QMetaObject::invokeMethod(qApp, [pendingPointer, attachmentPath] {
            if (pendingPointer) {
                pendingPointer->setAttachmentFile(attachmentPath);
            } else if (!attachmentPath.isEmpty()) {
                QFile::remove(attachmentPath);
            }
        });
    }];
}

/// Schedules the notification once its picture is ready, or without it after UserNotification::imageTimeout.
void addNotificationRequest(UNMutableNotificationContent *content,
                            const UserNotification::Kind kind,
                            const OCC::GuiNotificationContext &context)
{
    const auto presentation = UserNotification::presentation(kind, context);
    content.categoryIdentifier = presentation.categoryIdentifier.toNSString();
    content.threadIdentifier = presentation.threadIdentifier.toNSString();

    const auto image = UserNotification::image(kind, context);
    if (image == UserNotification::Image::None) {
        scheduleNotificationRequest(content, presentation.requestIdentifier, {});
        return;
    }

    const auto requestIdentifier = presentation.requestIdentifier;
    const auto pending = new UserNotification::PendingAttachment(UserNotification::imageTimeout, [content, requestIdentifier](const QString &attachmentPath) {
        scheduleNotificationRequest(content, requestIdentifier, attachmentPath);
    });

    switch (image) {
    case UserNotification::Image::FileThumbnail:
        requestFileThumbnail(context.localPath, pending);
        break;
    case UserNotification::Image::SenderAvatar:
        UserNotification::requestSenderAvatar(context.accountId, context.senderUserId, attachmentDirectory(), pending);
        break;
    case UserNotification::Image::None:
        break;
    }
}

void sendTalkReply(UNNotificationResponse *response, UNNotificationContent* content)
{
    if (!response || !content) {
        qCWarning(lcMacSystrayUserNotifications) << "Invalid notification response or content."
                                                 << "Can't send talk reply.";
        return;
    }

    UNTextInputNotificationResponse * const textInputResponse = (UNTextInputNotificationResponse*)response;

    if (!textInputResponse) {
        qCWarning(lcMacSystrayUserNotifications) << "Notification response was not a text input response."
                                                 << "Can't send talk reply.";
        return;
    }

    NSString * const reply = textInputResponse.userText;
    NSString * const token = [content.userInfo objectForKey:@"token"];
    NSString * const account = [content.userInfo objectForKey:@"account"];
    NSString * const replyTo = [content.userInfo objectForKey:@"replyTo"];

    const auto qReply = QString::fromNSString(reply);
    const auto qReplyTo = QString::fromNSString(replyTo);
    const auto qToken = QString::fromNSString(token);
    const auto qAccount = QString::fromNSString(account);

    const auto accountState = OCC::AccountManager::instance()->accountFromUserId(qAccount);

    if (!accountState) {
        qCWarning(lcMacSystrayUserNotifications) << "Could not find account matching" << qAccount
                                                 << "Can't send talk reply.";
        return;
    }

    qCDebug(lcMacSystrayUserNotifications) << "Sending talk reply from macOS notification."
                                           << "Reply is:" << qReply
                                           << "Replying to:" << qReplyTo
                                           << "Token:" << qToken
                                           << "Account:" << qAccount;

    // OCC::TalkReply deletes itself once it's done, fire and forget
    const auto talkReply = new OCC::TalkReply(accountState.data(), OCC::Systray::instance());
    talkReply->sendReplyMessage(qToken, qReply, qReplyTo);
}

} // anonymous namespace

/**************************** Objective-C classes ****************************/

@interface NotificationCenterDelegate : NSObject
@end
@implementation NotificationCenterDelegate

// Always show, even if app is active at the moment.
- (void)userNotificationCenter:(UNUserNotificationCenter *)center
    willPresentNotification:(UNNotification *)notification
    withCompletionHandler:(void (^)(UNNotificationPresentationOptions options))completionHandler
{
#if __MAC_OS_X_VERSION_MIN_REQUIRED >= MAC_OS_X_VERSION_11_0
        completionHandler(UNNotificationPresentationOptionSound + UNNotificationPresentationOptionBanner);
#else
        completionHandler(UNNotificationPresentationOptionSound + UNNotificationPresentationOptionAlert);
#endif
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
didReceiveNotificationResponse:(UNNotificationResponse *)response
         withCompletionHandler:(void (^)(void))completionHandler
{
    qCDebug(lcMacSystrayUserNotifications) << "Received notification with category identifier:"
                                           << response.notification.request.content.categoryIdentifier
                                           << "and action identifier"
                                           << response.actionIdentifier;

    UNNotificationContent * const content = response.notification.request.content;
    const auto actionIdentifier = [response.actionIdentifier isEqualToString:UNNotificationDefaultActionIdentifier]
        ? QString()
        : QString::fromNSString(response.actionIdentifier);
    const auto localPath = QString::fromNSString([content.userInfo objectForKey:localPathUserInfoKey]);

    switch (UserNotification::response(QString::fromNSString(content.categoryIdentifier), actionIdentifier)) {
    case UserNotification::Response::DownloadUpdate:
        qCDebug(lcMacSystrayUserNotifications) << "Opening update download url in browser.";
        [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:[content.userInfo objectForKey:@"webUrl"]]];
        break;
    case UserNotification::Response::ReplyToTalkMessage:
        sendTalkReply(response, content);
        break;
    case UserNotification::Response::OpenFile:
        qCDebug(lcMacSystrayUserNotifications) << "Opening file from notification:" << localPath;
        [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:localPath.toNSString()]];
        break;
    case UserNotification::Response::ShowFileInFinder:
        qCDebug(lcMacSystrayUserNotifications) << "Showing file from notification in Finder:" << localPath;
        OCC::showInFileManager(localPath);
        break;
    case UserNotification::Response::OpenLink:
        OCC::Utility::openBrowser(QUrl(QString::fromNSString([content.userInfo objectForKey:linkUserInfoKey])));
        break;
    case UserNotification::Response::None:
        break;
    }

    completionHandler();
}
@end

/********************* Methods accessible to C++ Systray *********************/

namespace OCC {

// TODO: Get this to actually check for permissions
bool canOsXSendUserNotification()
{
    UNUserNotificationCenter * const center = UNUserNotificationCenter.currentNotificationCenter;
    return center != nil;
}

void registerNotificationCategories(const QString &localisedDownloadString,
                                    const QString &localisedOpenFileString,
                                    const QString &localisedShowInFinderString,
                                    const QString &localisedOpenLinkString)
{
    UNNotificationCategory * const generalCategory = [UNNotificationCategory
        categoryWithIdentifier:toNSString(UserNotification::generalCategory)
        actions:@[]
        intentIdentifiers:@[]
        options:UNNotificationCategoryOptionCustomDismissAction];

    // Create the custom actions for update notifications.
    UNNotificationAction * const downloadAction = [UNNotificationAction
        actionWithIdentifier:toNSString(UserNotification::downloadUpdateAction)
        title:localisedDownloadString.toNSString()
        options:UNNotificationActionOptionNone];

    // Create the category with the custom actions.
    UNNotificationCategory * const updateCategory = [UNNotificationCategory
        categoryWithIdentifier:toNSString(UserNotification::updateCategory)
        actions:@[downloadAction]
        intentIdentifiers:@[]
        options:UNNotificationCategoryOptionNone];

    // Create the custom action for talk notifications
    UNTextInputNotificationAction * const talkReplyAction = [UNTextInputNotificationAction
        actionWithIdentifier:toNSString(UserNotification::talkReplyAction)
        title:QObject::tr("Reply").toNSString()
        options:UNNotificationActionOptionNone
        textInputButtonTitle:QObject::tr("Reply").toNSString()
        textInputPlaceholder:QObject::tr("Send a Nextcloud Talk reply").toNSString()];

    UNNotificationCategory * const talkReplyCategory = [UNNotificationCategory
        categoryWithIdentifier:toNSString(UserNotification::talkMessageCategory)
        actions:@[talkReplyAction]
        intentIdentifiers:@[]
        options:UNNotificationCategoryOptionNone];

    UNNotificationAction * const openFileAction = [UNNotificationAction
        actionWithIdentifier:toNSString(UserNotification::openFileAction)
        title:localisedOpenFileString.toNSString()
        options:UNNotificationActionOptionNone];

    UNNotificationAction * const showInFinderAction = [UNNotificationAction
        actionWithIdentifier:toNSString(UserNotification::showInFinderAction)
        title:localisedShowInFinderString.toNSString()
        options:UNNotificationActionOptionNone];

    UNNotificationCategory * const localFileCategory = [UNNotificationCategory
        categoryWithIdentifier:toNSString(UserNotification::localFileCategory)
        actions:@[openFileAction, showInFinderAction]
        intentIdentifiers:@[]
        options:UNNotificationCategoryOptionNone];

    UNNotificationAction * const openLinkAction = [UNNotificationAction
        actionWithIdentifier:toNSString(UserNotification::openLinkAction)
        title:localisedOpenLinkString.toNSString()
        options:UNNotificationActionOptionNone];

    UNNotificationCategory * const webLinkCategory = [UNNotificationCategory
        categoryWithIdentifier:toNSString(UserNotification::webLinkCategory)
        actions:@[openLinkAction]
        intentIdentifiers:@[]
        options:UNNotificationCategoryOptionNone];

    [UNUserNotificationCenter.currentNotificationCenter setNotificationCategories:[NSSet setWithObjects:generalCategory, updateCategory, talkReplyCategory, localFileCategory, webLinkCategory, nil]];
}

void checkNotificationAuth(MacNotificationAuthorizationOptions additionalAuthOption)
{
    UNUserNotificationCenter * const center = UNUserNotificationCenter.currentNotificationCenter;
    UNAuthorizationOptions authOptions = UNAuthorizationOptionAlert + UNAuthorizationOptionSound;

    if(additionalAuthOption == MacNotificationAuthorizationOptions::Provisional) {
        authOptions += UNAuthorizationOptionProvisional;
    }

    [center requestAuthorizationWithOptions:(authOptions) completionHandler:^(BOOL granted, NSError * _Nullable error) {
        // Enable or disable features based on authorization.
        if (granted) {
            qCDebug(lcMacSystrayUserNotifications) << "Authorization for notifications has been granted, can display notifications.";
        } else {
            qCDebug(lcMacSystrayUserNotifications) << "Authorization for notifications not granted.";
            if (error) {
                const auto errorDescription = QString::fromNSString(error.localizedDescription);
                qCWarning(lcMacSystrayUserNotifications) << "Error from notification center: " << errorDescription;
            }
        }
    }];
}

void setUserNotificationCenterDelegate()
{
    UNUserNotificationCenter * const center = UNUserNotificationCenter.currentNotificationCenter;

    static dispatch_once_t once;
    dispatch_once(&once, ^{
        static id delegate = [[NotificationCenterDelegate alloc] init];
        [center setDelegate:delegate];
    });
}

UNMutableNotificationContent* basicNotificationContent(const QString &title, const QString &message)
{
    UNMutableNotificationContent * const content = [[UNMutableNotificationContent alloc] init];
    content.title = title.toNSString();
    content.body = message.toNSString();
    content.sound = [UNNotificationSound defaultSound];

    return content;
}

void sendOsXUserNotification(const QString &title, const QString &message, const GuiNotificationContext &context)
{
    checkNotificationAuth();

    UNMutableNotificationContent * const content = basicNotificationContent(title, message);
    NSMutableDictionary * const userInfo = [NSMutableDictionary dictionary];
    if (!context.localPath.isEmpty()) {
        userInfo[localPathUserInfoKey] = context.localPath.toNSString();
    }
    if (context.link.isValid()) {
        userInfo[linkUserInfoKey] = context.link.toString(QUrl::FullyEncoded).toNSString();
    }
    content.userInfo = userInfo;

    addNotificationRequest(content, UserNotification::Kind::General, context);
}

void sendOsXUpdateNotification(const QString &title, const QString &message, const QUrl &webUrl)
{
    checkNotificationAuth();

    UNMutableNotificationContent * const content = basicNotificationContent(title, message);
    content.userInfo = [NSDictionary dictionaryWithObject:[webUrl.toNSURL() absoluteString] forKey:@"webUrl"];

    addNotificationRequest(content, UserNotification::Kind::Update, {});
}

void sendOsXTalkNotification(const QString &title,
                             const QString &message,
                             const QString &token,
                             const QString &replyTo,
                             const AccountStatePtr accountState,
                             const QString &senderUserId)
{
    checkNotificationAuth();

    if (!accountState || !accountState->account()) {
        sendOsXUserNotification(title, message, {});
        return;
    }

    NSString * const accountNS = accountState->account()->displayName().toNSString();
    NSString * const tokenNS = token.toNSString();
    NSString * const replyToNS = replyTo.toNSString();

    UNMutableNotificationContent * const content = basicNotificationContent(title, message);
    content.userInfo = [NSDictionary dictionaryWithObjects:@[accountNS, tokenNS, replyToNS] forKeys:@[@"account", @"token", @"replyTo"]];

    GuiNotificationContext context;
    context.accountId = accountState->account()->id();
    context.source = talkAppId;
    context.itemId = token + QLatin1Char('/') + replyTo;
    context.senderUserId = senderUserId;
    addNotificationRequest(content, UserNotification::Kind::TalkMessage, context);
}

} // OCC namespace
