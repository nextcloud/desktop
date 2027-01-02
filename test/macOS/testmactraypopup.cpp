/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "systray.h"

#include <QStandardPaths>
#include <QtTest>

#import <AppKit/AppKit.h>

using namespace OCC;

class TestMacTrayPopup : public QObject
{
    Q_OBJECT

    static NSWindow *popup()
    {
        for (NSWindow *const window in NSApp.windows) {
            if (window.visible && window.level == NSPopUpMenuWindowLevel) {
                return window;
            }
        }
        return nil;
    }

public:
    static void initMain()
    {
        // Otherwise Qt makes the test the active application when the event loop starts.
        qputenv("QT_MAC_DISABLE_FOREGROUND_APPLICATION_TRANSFORM", "1");
    }

private Q_SLOTS:
    void initTestCase()
    {
        QStandardPaths::setTestModeEnabled(true);
    }

    void init()
    {
        QVERIFY(showMacOSTrayPopup({}));
    }

    void cleanup()
    {
        hideMacOSTrayPopup();
    }

    void testPopupTakesInputWithoutActivatingTheClient()
    {
        QVERIFY(popup().keyWindow);

        // An activation takes effect with a delay.
        QTest::qWait(500);
        QVERIFY(!NSRunningApplication.currentApplication.active);
    }

    void testEscapeKeyClosesThePopup()
    {
        const auto window = popup();
        QVERIFY(window);
        NSString *const escape = @"\x1b";

        [NSApp sendEvent:[NSEvent keyEventWithType:NSEventTypeKeyDown
                                                location:NSZeroPoint
                                           modifierFlags:0
                                               timestamp:NSProcessInfo.processInfo.systemUptime
                                            windowNumber:window.windowNumber
                                                 context:nil
                                              characters:escape
                             charactersIgnoringModifiers:escape
                                               isARepeat:NO
                                                 keyCode:53]];

        QVERIFY(!window.visible);
    }
};

QTEST_MAIN(TestMacTrayPopup)
#include "testmactraypopup.moc"
