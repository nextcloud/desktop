/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import AppIntents
import NextcloudSyncIntentsBridge

/// Focus filter that pauses syncing while a Focus is on.
///
/// When the Focus ends, the system performs the filter again with the default parameter
/// values, so the default has to be the state outside of the Focus.
struct SyncFocusFilter: SetFocusFilterIntent {
    static let title: LocalizedStringResource = "Set Sync Behavior"
    static let description = IntentDescription("Pauses syncing while the Focus is on.")

    @Parameter(title: "Pause Syncing", default: false)
    var pauseSync: Bool

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: pauseSync ? "Syncing paused" : "Syncing continues")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        SyncIntentsBridge.setFocusPausesSync(pauseSync)
        return .result()
    }
}
