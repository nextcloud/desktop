/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import AppIntents
import NextcloudSyncIntentsBridge

/// Returns the overall sync status as text, as the tray shows it.
struct GetSyncStatusIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Sync Status"
    static let description = IntentDescription("Returns the current sync status, for example whether syncing is paused or how many files are left to sync.")

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let status = SyncIntentsBridge.syncStatus()
        return .result(value: status, dialog: "\(status)")
    }
}
