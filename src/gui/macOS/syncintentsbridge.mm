/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#import "syncintentsbridge.h"

#include "syncintents.h"

static NSErrorDomain const syncIntentsErrorDomain = @"com.nextcloud.desktopclient.SyncIntents";
static const NSInteger noSyncFolderErrorCode = 1;

@implementation NCSyncIntentsBridge

+ (BOOL)setSyncPaused:(BOOL)paused error:(NSError **)error
{
    QString errorMessage;
    if (OCC::Mac::SyncIntents::setSyncPaused(paused, &errorMessage)) {
        return YES;
    }

    if (error) {
        *error = [NSError errorWithDomain:syncIntentsErrorDomain
                                     code:noSyncFolderErrorCode
                                 userInfo:@{NSLocalizedDescriptionKey: errorMessage.toNSString()}];
    }
    return NO;
}

+ (NSString *)syncStatus
{
    return OCC::Mac::SyncIntents::syncStatus().toNSString();
}

+ (void)setFocusPausesSync:(BOOL)pausesSync
{
    OCC::Mac::SyncIntents::setFocusPausesSync(pausesSync);
}

@end
