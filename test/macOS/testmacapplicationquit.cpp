/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "cocoainitializer.h"

#include <QApplication>
#include <QDialog>
#include <QTimer>
#include <QtTest>

#include <chrono>
#include <cstdlib>

#import <AppKit/AppKit.h>
#import <CoreServices/CoreServices.h>

using namespace std::chrono_literals;

static_assert(__has_feature(objc_arc), "MacApplicationQuit tests require ARC.");

class TestMacApplicationQuit : public QObject
{
    Q_OBJECT

    // Logging out and shutting down send the same event.
    static void sendQuitAppleEventToSelf()
    {
        constexpr NSTimeInterval sendTimeoutSeconds = 5;
        const auto event = [NSAppleEventDescriptor appleEventWithEventClass:kCoreEventClass
                                                                    eventID:kAEQuitApplication
                                                           targetDescriptor:[NSAppleEventDescriptor currentProcessDescriptor]
                                                                   returnID:kAutoGenerateReturnID
                                                              transactionID:kAnyTransactionID];
        [event sendEventWithOptions:NSAppleEventSendNoReply timeout:sendTimeoutSeconds error:nil];
    }

    static bool isModalWindowOrSheetOpen()
    {
        for (NSWindow *const window in NSApp.windows) {
            if (window.attachedSheet) {
                return true;
            }
        }
        return NSApp.modalWindow != nil;
    }

private Q_SLOTS:
    void testQuitWhileDialogIsOpen_data()
    {
        QTest::addColumn<Qt::WindowModality>("modality");
        QTest::newRow("application-modal window") << Qt::ApplicationModal;
        QTest::newRow("sheet") << Qt::WindowModal;
    }

    void testQuitWhileDialogIsOpen()
    {
        QFETCH(Qt::WindowModality, modality);

        QWidget window;
        window.show();
        QDialog dialog{&window};
        dialog.setWindowModality(modality);
        QTimer::singleShot(0, &dialog, &QDialog::show);

        auto isQuitRequested = false;
        QTimer quitTimer;
        quitTimer.callOnTimeout([&isQuitRequested] {
            if (isModalWindowOrSheetOpen()) {
                isQuitRequested = true;
                sendQuitAppleEventToSelf();
            }
        });
        quitTimer.start(100ms);
        QTimer::singleShot(10s, &dialog, [] {
            QCoreApplication::exit(EXIT_FAILURE);
        });

        QCOMPARE(QCoreApplication::exec(), EXIT_SUCCESS);
        QVERIFY(isQuitRequested);
    }
};

int main(int argc, char **argv)
{
    return OCC::Mac::CocoaInitializer::run([&argc, argv] {
        QApplication application{argc, argv};
        TestMacApplicationQuit test;
        return QTest::qExec(&test, argc, argv);
    });
}

#include "testmacapplicationquit.moc"
