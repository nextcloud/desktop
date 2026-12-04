/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import SwiftUI
import WidgetKit

// Controls came with the macOS 26 SDK, whose Swift compiler is 6.2.
#if compiler(>=6.2)
///
/// Control Center and menu bar toggle that pauses and resumes all sync folders.
///
@available(macOS 26, *)
struct SyncControl: ControlWidget {
    static let kind = "SyncControl"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind, provider: SyncEnabledValueProvider()) { isEnabled in
            ControlWidgetToggle("Sync Files", isOn: isEnabled, action: SetSyncEnabledIntent()) { isOn in
                Label(isOn ? "On" : "Paused", systemImage: isOn ? "arrow.triangle.2.circlepath" : "pause.fill")
            }
        }
        .displayName("Sync Files")
        .description("Pauses or resumes syncing of all folders.")
    }
}
#endif
