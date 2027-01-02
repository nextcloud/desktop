/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "gui/systray.h"
#include "macOS/usernotificationrequest.h"

#import <UserNotifications/UserNotifications.h>

#include <QtTest>

using namespace Qt::StringLiterals;
namespace UserNotification = OCC::Mac::UserNotification;

class TestMacNotificationCenter : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void attachesFilePreviewToNotification()
    {
        QTemporaryDir directory;
        const auto path = directory.filePath(u"report.png"_s);
        constexpr auto imageSize = 64;
        auto image = QImage(imageSize, imageSize, QImage::Format_RGB32);
        image.fill(Qt::blue);
        QVERIFY(image.save(path));

        const auto context = OCC::GuiNotificationContext{
            .accountId = u"alice"_s,
            .source = u"sync"_s,
            .itemId = path,
            .localPath = path,
        };
        UNMutableNotificationContent *const content = [UNMutableNotificationContent new];
        UserNotification::addRequest(content, UserNotification::Kind::General, context);

        QCOMPARE(QString::fromNSString(content.categoryIdentifier), UserNotification::localFileCategory);
        QCOMPARE(QString::fromNSString(content.threadIdentifier), u"alice/sync"_s);
        QTRY_COMPARE(content.attachments.count, 1u);
        QCOMPARE(QString::fromNSString(content.attachments.firstObject.type), u"public.png"_s);
    }

    void notificationCenterKeepsDelegateAcrossAutoreleasePool()
    {
        __weak id<UNUserNotificationCenterDelegate> delegate = nil;
        @autoreleasepool {
            OCC::setUserNotificationCenterDelegate();
            delegate = UNUserNotificationCenter.currentNotificationCenter.delegate;
        }
        @autoreleasepool {
            QVERIFY(delegate);
            QVERIFY(delegate == UNUserNotificationCenter.currentNotificationCenter.delegate);
            OCC::setUserNotificationCenterDelegate();
            QVERIFY(delegate == UNUserNotificationCenter.currentNotificationCenter.delegate);
        }
    }
};

QTEST_MAIN(TestMacNotificationCenter)

#include "testmacnotificationcenter.moc"
