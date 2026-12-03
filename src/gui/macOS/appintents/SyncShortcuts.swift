/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import AppIntents

/// The sync actions that Siri and Spotlight offer without any setup in the Shortcuts app.
struct SyncShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: PauseSyncIntent(), phrases: ["Pause syncing in \(.applicationName)"])
        AppShortcut(intent: ResumeSyncIntent(), phrases: ["Resume syncing in \(.applicationName)"])
        AppShortcut(intent: GetSyncStatusIntent(), phrases: ["Get the sync status of \(.applicationName)"])
    }
}
