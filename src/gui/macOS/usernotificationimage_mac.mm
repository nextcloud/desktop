/*
 * SPDX-FileCopyrightText: 2027 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "pendingattachment.h"
#include "usernotificationimage.h"

#include <QCoreApplication>
#include <QFile>
#include <QLoggingCategory>
#include <QPointer>

#import <Cocoa/Cocoa.h>
#import <QuickLookThumbnailing/QuickLookThumbnailing.h>

Q_LOGGING_CATEGORY(lcMacNotificationThumbnail, "nextcloud.gui.macnotificationthumbnail", QtInfoMsg)

namespace OCC::Mac::UserNotification
{

namespace
{

/// Edge length, in points, of the file thumbnail shown in a notification.
constexpr CGFloat fileThumbnailSize = 320;
constexpr size_t thumbnailBitsPerComponent = 8;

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

} // namespace

void requestFileThumbnail(const QString &localPath, const QString directory, PendingAttachment *pending)
{
    QLThumbnailGenerationRequest *const request =
        [[QLThumbnailGenerationRequest alloc] initWithFileAtURL:[NSURL fileURLWithPath:localPath.toNSString()]
                                                           size:CGSizeMake(fileThumbnailSize, fileThumbnailSize)
                                                          scale:NSScreen.mainScreen ? NSScreen.mainScreen.backingScaleFactor : 1
                                            representationTypes:QLThumbnailGenerationRequestRepresentationTypeThumbnail];

    const QPointer<PendingAttachment> pendingPointer(pending);
    const auto completion = ^(QLThumbnailRepresentation *thumbnail, NSError *error) {
        QString attachmentPath;
        if (thumbnail && thumbnail.type == QLThumbnailRepresentationTypeThumbnail) {
            attachmentPath = writeAttachmentImage(imageFromCGImage(thumbnail.CGImage), directory);
        } else if (error) {
            qCDebug(lcMacNotificationThumbnail) << "No thumbnail for notification:" << QString::fromNSString(error.localizedDescription);
        }

        QMetaObject::invokeMethod(qApp, [pendingPointer, attachmentPath] {
            if (pendingPointer) {
                pendingPointer->setAttachmentFile(attachmentPath);
            } else if (!attachmentPath.isEmpty()) {
                QFile::remove(attachmentPath);
            }
        });
    };
    [QLThumbnailGenerator.sharedGenerator generateBestRepresentationForRequest:request completionHandler:completion];
}

} // namespace OCC::Mac::UserNotification
