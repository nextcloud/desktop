/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/**
 * @brief Entry point of the App Intents in the client's Swift code into OCC::Mac::SyncIntents.
 *
 * Plain Objective-C so that Swift can import it. Main-actor isolated because the sync engine
 * lives on the GUI thread.
 */
NS_SWIFT_UI_ACTOR
NS_SWIFT_NAME(SyncIntentsBridge)
@interface NCSyncIntentsBridge : NSObject

/// Pauses or resumes all sync folders. Fails when there is no sync folder.
+ (BOOL)setSyncPaused:(BOOL)paused error:(NSError **)error;

/// A short, translated description of the overall sync status.
+ (NSString *)syncStatus;

/// Applies the "Pause syncing" setting of the Focus filter.
+ (void)setFocusPausesSync:(BOOL)pausesSync;

@end

NS_ASSUME_NONNULL_END
