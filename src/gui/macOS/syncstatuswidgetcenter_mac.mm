/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "syncstatuswidgetcenter.h"

#include "findersyncbrokeridentity.h"

#import <Foundation/Foundation.h>

#ifdef BUILD_MACOS_WIDGETS
// Implemented in syncstatuswidgetcenter.swift, because WidgetKit has no Objective-C interface.
extern "C" void ncReloadSyncStatusWidgets(void);
#endif

namespace OCC::Mac::SyncStatusWidgetCenter
{

QString snapshotPath()
{
    NSString *const appGroupIdentifier = FinderSyncBrokerIdentity::appGroupIdentifier().toNSString();
    NSURL *const container = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:appGroupIdentifier];
    if (container == nil) {
        return {};
    }

    return QString::fromNSString([container URLByAppendingPathComponent:@"SyncStatusWidget.json"].path);
}

void reloadWidgets()
{
#ifdef BUILD_MACOS_WIDGETS
    ncReloadSyncStatusWidgets();
#endif
}

} // namespace OCC::Mac::SyncStatusWidgetCenter
