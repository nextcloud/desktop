/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "quitrequest_mac.h"

#include <QtEndian>

#import <Foundation/Foundation.h>
#import <CoreServices/CoreServices.h>

#include <libproc.h>

static_assert(__has_feature(objc_arc), "quitrequest_mac requires ARC.");

namespace {

QString processDescription(const pid_t pid)
{
    if (pid <= 0) {
        return QStringLiteral("an unknown process");
    }

    char path[PROC_PIDPATHINFO_MAXSIZE] = {};
    if (proc_pidpath(pid, path, sizeof(path)) <= 0) {
        return QStringLiteral("pid %1").arg(pid);
    }
    return QStringLiteral("%1 (pid %2)").arg(QString::fromUtf8(path)).arg(pid);
}

QString quitReasonDescription(NSAppleEventDescriptor *const reason)
{
    using namespace Qt::StringLiterals;

    if (reason == nil) {
        return QStringLiteral("none given");
    }

    switch (reason.typeCodeValue) {
    case kAEQuitAll:
        return u"QuitAll"_s;
    case kAELogOut:
        return QStringLiteral("LogOut");
    case kAEReallyLogOut:
        return QStringLiteral("ReallyLogOut");
    case kAEShowRestartDialog:
        return QStringLiteral("ShowRestartDialog");
    case kAERestart:
        return QStringLiteral("Restart");
    case kAEShowShutdownDialog:
        return QStringLiteral("ShowShutdownDialog");
    case kAEShutDown:
        return QStringLiteral("ShutDown");
    default:
        break;
    }

    QByteArray fourCharCode(sizeof(OSType), '\0');
    qToBigEndian<OSType>(reason.typeCodeValue, fourCharCode.data());
    return QStringLiteral("'%1'").arg(QString::fromLatin1(fourCharCode));
}

} // namespace

namespace OCC {
namespace Mac {

QString quitRequestDescription(NSAppleEventDescriptor *const event)
{
    if (event == nil || event.eventClass != kCoreEventClass || event.eventID != kAEQuitApplication) {
        return QStringLiteral("requested by the application itself");
    }

    const auto senderPid = [event attributeDescriptorForKeyword:keySenderPIDAttr].int32Value;
    auto *reason = [event paramDescriptorForKeyword:kAEQuitReason];
    if (reason == nil) {
        reason = [event attributeDescriptorForKeyword:kAEQuitReason];
    }

    return QStringLiteral("quit Apple event from %1, reason: %2").arg(processDescription(senderPid), quitReasonDescription(reason));
}

QString currentQuitRequestDescription()
{
    return quitRequestDescription([NSAppleEventManager sharedAppleEventManager].currentAppleEvent);
}

} // namespace Mac
} // namespace OCC
