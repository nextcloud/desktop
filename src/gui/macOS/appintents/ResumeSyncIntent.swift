/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import AppIntents
import NextcloudSyncIntentsBridge

/// Resumes the synchronization of all sync folders.
struct ResumeSyncIntent: AppIntent {
    static let title: LocalizedStringResource = "Resume Syncing"
    static let description = IntentDescription("Resumes the synchronization of all sync folders.")

    @MainActor
    func perform() async throws -> some IntentResult {
        try SyncIntentsBridge.setSyncPaused(false)
        return .result()
    }
}
