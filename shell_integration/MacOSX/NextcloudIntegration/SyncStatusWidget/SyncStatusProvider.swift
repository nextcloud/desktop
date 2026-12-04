/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import Foundation
import WidgetKit

///
/// Reads the sync status the desktop client publishes.
///
/// The client reloads the timeline whenever the status changes. The periodic refresh only catches
/// reloads the system dropped to save power.
///
struct SyncStatusProvider: TimelineProvider {
    static let refreshInterval: TimeInterval = 15 * 60

    func placeholder(in _: Context) -> SyncStatusEntry {
        .placeholder
    }

    func getSnapshot(in context: Context, completion: @escaping (SyncStatusEntry) -> Void) {
        let entry = currentEntry()
        completion(context.isPreview && entry.snapshot == nil ? .placeholder : entry)
    }

    func getTimeline(in _: Context, completion: @escaping (Timeline<SyncStatusEntry>) -> Void) {
        let entry = currentEntry()
        completion(Timeline(entries: [entry], policy: .after(entry.date.addingTimeInterval(Self.refreshInterval))))
    }

    private func currentEntry() -> SyncStatusEntry {
        SyncStatusEntry(date: .now, snapshot: ExtensionConfiguration.snapshotStore?.load())
    }
}
