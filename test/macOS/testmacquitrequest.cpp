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
        using namespace Qt::StringLiterals;

        QTest::addColumn<OSType>("parameterReason");
        QTest::addColumn<OSType>("attributeReason");
        QTest::addColumn<QString>("expectedReason");

        QTest::newRow("no reason") << noQuitReason << noQuitReason << u"none given"_s;
        QTest::newRow("log out attribute") << noQuitReason << OSType{kAELogOut} << u"LogOut"_s;
        QTest::newRow("really log out attribute") << noQuitReason << OSType{kAEReallyLogOut} << u"ReallyLogOut"_s;
        QTest::newRow("show restart dialog attribute") << noQuitReason << OSType{kAEShowRestartDialog} << u"ShowRestartDialog"_s;
        QTest::newRow("restart attribute") << noQuitReason << OSType{kAERestart} << u"Restart"_s;
        QTest::newRow("show shutdown dialog attribute") << noQuitReason << OSType{kAEShowShutdownDialog} << u"ShowShutdownDialog"_s;
        QTest::newRow("shut down attribute") << noQuitReason << OSType{kAEShutDown} << u"ShutDown"_s;
        QTest::newRow("unknown reason attribute") << noQuitReason << unknownQuitReason << u"'abcd'"_s;
        QTest::newRow("really log out parameter") << OSType{kAEReallyLogOut} << noQuitReason << u"ReallyLogOut"_s;
        QTest::newRow("quit all parameter") << OSType{kAEQuitAll} << noQuitReason << u"QuitAll"_s;
        QTest::newRow("parameter takes precedence") << OSType{kAEReallyLogOut} << OSType{kAEShutDown} << u"ReallyLogOut"_s;
    }

    void testReceivedQuitAppleEventNamesSenderAndReason()
    {
        QFETCH(OSType, parameterReason);
        QFETCH(OSType, attributeReason);
        QFETCH(QString, expectedReason);

        const auto event = quitAppleEventToSelf();
        if (parameterReason != noQuitReason) {
            [event setParamDescriptor:[NSAppleEventDescriptor descriptorWithEnumCode:parameterReason] forKeyword:kAEQuitReason];
        }
        if (attributeReason != noQuitReason) {
            [event setAttributeDescriptor:[NSAppleEventDescriptor descriptorWithTypeCode:attributeReason] forKeyword:kAEQuitReason];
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
