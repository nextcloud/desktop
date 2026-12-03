/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "macOS/quitrequest_mac.h"

#include <QtTest>

#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>

#include <unistd.h>

static_assert(__has_feature(objc_arc), "MacQuitRequest tests require ARC.");

// Records the quit request description while AppKit would be handling the quit Apple event.
@interface QuitAppleEventRecorder : NSObject
@property (nonatomic) QString recordedDescription;
@property (nonatomic) int handledCount;
- (void)handleQuitEvent:(NSAppleEventDescriptor *)event withReplyEvent:(NSAppleEventDescriptor *)replyEvent;
@end

@implementation QuitAppleEventRecorder
- (void)handleQuitEvent:(NSAppleEventDescriptor *)event withReplyEvent:(NSAppleEventDescriptor *)replyEvent
{
    Q_UNUSED(event)
    Q_UNUSED(replyEvent)
    ++self.handledCount;
    self.recordedDescription = OCC::Mac::currentQuitRequestDescription();
}
@end

namespace
{

NSAppleEventDescriptor *quitAppleEventToSelf()
{
    return [NSAppleEventDescriptor appleEventWithEventClass:kCoreEventClass
                                                    eventID:kAEQuitApplication
                                           targetDescriptor:[NSAppleEventDescriptor currentProcessDescriptor]
                                                   returnID:kAutoGenerateReturnID
                                              transactionID:kAnyTransactionID];
}

QString ownProcessDescription()
{
    const auto executable = QFileInfo(QCoreApplication::applicationFilePath()).canonicalFilePath();
    return QStringLiteral("%1 (pid %2)").arg(executable).arg(getpid());
}

constexpr OSType noQuitReason = 0;
constexpr OSType unknownQuitReason = 'abcd';
constexpr NSTimeInterval sendTimeoutSeconds = 5;

} // namespace

class TestMacQuitRequest : public QObject
{
    Q_OBJECT

    QuitAppleEventRecorder *recorder = nil;

private Q_SLOTS:
    void init()
    {
        recorder = [QuitAppleEventRecorder new];
        [[NSAppleEventManager sharedAppleEventManager] setEventHandler:recorder
                                                           andSelector:@selector(handleQuitEvent:withReplyEvent:)
                                                         forEventClass:kCoreEventClass
                                                            andEventID:kAEQuitApplication];
    }

    void cleanup()
    {
        [[NSAppleEventManager sharedAppleEventManager] removeEventHandlerForEventClass:kCoreEventClass andEventID:kAEQuitApplication];
        recorder = nil;
    }

    void testQuitWithoutAppleEventIsAttributedToTheApplication()
    {
        QCOMPARE(OCC::Mac::currentQuitRequestDescription(), QStringLiteral("requested by the application itself"));
        QCOMPARE(OCC::Mac::quitRequestDescription(nil), QStringLiteral("requested by the application itself"));
    }

    void testOtherAppleEventIsAttributedToTheApplication()
    {
        const auto reopenEvent = [NSAppleEventDescriptor appleEventWithEventClass:kCoreEventClass
                                                                          eventID:kAEReopenApplication
                                                                 targetDescriptor:[NSAppleEventDescriptor currentProcessDescriptor]
                                                                         returnID:kAutoGenerateReturnID
                                                                    transactionID:kAnyTransactionID];
        QCOMPARE(OCC::Mac::quitRequestDescription(reopenEvent), QStringLiteral("requested by the application itself"));
    }

    void testQuitAppleEventWithoutSenderIsAttributedToAnUnknownProcess()
    {
        QCOMPARE(OCC::Mac::quitRequestDescription(quitAppleEventToSelf()), QStringLiteral("quit Apple event from an unknown process, reason: none given"));
    }

    void testReceivedQuitAppleEventNamesSenderAndReason_data()
    {
        QTest::addColumn<OSType>("reason");
        QTest::addColumn<QString>("expectedReason");

        QTest::newRow("no reason") << noQuitReason << QStringLiteral("none given");
        QTest::newRow("log out") << OSType{kAELogOut} << QStringLiteral("LogOut");
        QTest::newRow("really log out") << OSType{kAEReallyLogOut} << QStringLiteral("ReallyLogOut");
        QTest::newRow("show restart dialog") << OSType{kAEShowRestartDialog} << QStringLiteral("ShowRestartDialog");
        QTest::newRow("restart") << OSType{kAERestart} << QStringLiteral("Restart");
        QTest::newRow("show shutdown dialog") << OSType{kAEShowShutdownDialog} << QStringLiteral("ShowShutdownDialog");
        QTest::newRow("shut down") << OSType{kAEShutDown} << QStringLiteral("ShutDown");
        QTest::newRow("unknown reason") << unknownQuitReason << QStringLiteral("'abcd'");
    }

    void testReceivedQuitAppleEventNamesSenderAndReason()
    {
        QFETCH(OSType, reason);
        QFETCH(QString, expectedReason);

        const auto event = quitAppleEventToSelf();
        if (reason != noQuitReason) {
            [event setAttributeDescriptor:[NSAppleEventDescriptor descriptorWithTypeCode:reason] forKeyword:kAEQuitReason];
        }

        // Apple events sent to the current process are dispatched synchronously to its handler.
        NSError *error = nil;
        [event sendEventWithOptions:NSAppleEventSendNoReply timeout:sendTimeoutSeconds error:&error];
        QVERIFY2(error == nil, qPrintable(QString::fromNSString(error.localizedDescription)));

        QCOMPARE(recorder.handledCount, 1);
        QCOMPARE(recorder.recordedDescription, QStringLiteral("quit Apple event from %1, reason: %2").arg(ownProcessDescription(), expectedReason));
    }
};

QTEST_GUILESS_MAIN(TestMacQuitRequest)
#include "testmacquitrequest.moc"
