/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "quitrequest_mac.h"

#include <QtEndian>

#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>

#include <libproc.h>

using namespace Qt::StringLiterals;

static_assert(__has_feature(objc_arc), "quitrequest_mac requires ARC.");

namespace
{

QString processDescription(const pid_t pid)
{
    if (pid <= 0) {
        return u"an unknown process"_s;
    }

    char path[PROC_PIDPATHINFO_MAXSIZE] = {};
    if (proc_pidpath(pid, path, sizeof(path)) <= 0) {
        return u"pid %1"_s.arg(pid);
    }
    return u"%1 (pid %2)"_s.arg(QString::fromUtf8(path)).arg(pid);
}

QString quitReasonDescription(NSAppleEventDescriptor *const reason)
{
    if (reason == nil) {
        return u"none given"_s;
    }

    switch (reason.typeCodeValue) {
    case kAEQuitAll:
        return u"QuitAll"_s;
    case kAELogOut:
        return u"LogOut"_s;
    case kAEReallyLogOut:
        return u"ReallyLogOut"_s;
    case kAEShowRestartDialog:
        return u"ShowRestartDialog"_s;
    case kAERestart:
        return u"Restart"_s;
    case kAEShowShutdownDialog:
        return u"ShowShutdownDialog"_s;
    case kAEShutDown:
        return u"ShutDown"_s;
    default:
        break;
    }

    auto fourCharCode = QByteArray(sizeof(OSType), '\0');
    qToBigEndian<OSType>(reason.typeCodeValue, fourCharCode.data());
    return u"'%1'"_s.arg(QString::fromLatin1(fourCharCode));
}

} // namespace

namespace OCC
{
namespace Mac
{

QString quitRequestDescription(NSAppleEventDescriptor *const event)
{
    if (event == nil || event.eventClass != kCoreEventClass || event.eventID != kAEQuitApplication) {
        return u"requested by the application itself"_s;
    }

    const auto senderPid = [event attributeDescriptorForKeyword:keySenderPIDAttr].int32Value;
    auto *reason = [event paramDescriptorForKeyword:kAEQuitReason];
    if (reason == nil) {
        reason = [event attributeDescriptorForKeyword:kAEQuitReason];
    }

    return u"quit Apple event from %1, reason: %2"_s.arg(processDescription(senderPid), quitReasonDescription(reason));
}

QString currentQuitRequestDescription()
{
    return quitRequestDescription([NSAppleEventManager sharedAppleEventManager].currentAppleEvent);
}

} // namespace Mac
} // namespace OCC
