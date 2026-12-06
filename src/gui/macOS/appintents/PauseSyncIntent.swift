/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import AppIntents
import NextcloudSyncIntentsBridge

/// Pauses the synchronization of all sync folders.
struct PauseSyncIntent: AppIntent {
    static let title: LocalizedStringResource = "Pause Syncing"
    static let description = IntentDescription("Pauses the synchronization of all sync folders.")

    @MainActor
    func perform() async throws -> some IntentResult {
        try SyncIntentsBridge.setSyncPaused(true)
        return .result()
    }
}
