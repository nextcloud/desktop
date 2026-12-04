/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import SyncStatusWidgetKit
import WidgetKit

///
/// What the sync status widget shows at a point in time.
///
struct SyncStatusEntry: TimelineEntry {
    let date: Date

    /// The published sync status, or `nil` if the client has not published one yet.
    let snapshot: SyncStatusSnapshot?

    /// Sample content for the widget gallery.
    static let placeholder = SyncStatusEntry(
        date: .now,
        snapshot: SyncStatusSnapshot(
            clientRunning: true,
            canPause: true,
            allPaused: false,
            accounts: [AccountSyncStatus(id: "placeholder", displayName: "", state: .upToDate, lastSyncTime: .now)]
        )
    )
}
