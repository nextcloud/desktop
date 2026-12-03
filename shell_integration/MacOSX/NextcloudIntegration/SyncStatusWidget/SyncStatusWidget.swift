/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import SwiftUI
import WidgetKit

///
/// Shows whether the desktop client's accounts are up to date, syncing, paused or failing.
///
struct SyncStatusWidget: Widget {
    static let kind = "SyncStatusWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: SyncStatusProvider()) { entry in
            SyncStatusWidgetView(entry: entry)
        }
        .configurationDisplayName("Sync Status")
        .description("Shows the sync status of your accounts.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
