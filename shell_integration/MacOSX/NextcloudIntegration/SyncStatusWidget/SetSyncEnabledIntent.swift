/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import AppIntents
import SyncStatusWidgetKit

///
/// Asks the desktop client to resume or pause all sync folders.
///
@available(macOS 14, *)
struct SetSyncEnabledIntent: SetValueIntent {
    static let title: LocalizedStringResource = "Sync Files"
    static let description = IntentDescription("Pauses or resumes syncing of all folders.")
    static let isDiscoverable = false

    @Parameter(title: "Sync enabled")
    var value: Bool

    init() {}

    init(value: Bool) {
        self.value = value
    }

    func perform() async throws -> some IntentResult {
        if let appGroupIdentifier = ExtensionConfiguration.appGroupIdentifier {
            let command: SyncCommand = value ? .resume : .pause
            command.post(appGroupIdentifier: appGroupIdentifier)
        }

        return .result()
    }
}
