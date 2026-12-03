/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import AppIntents
import SwiftUI

///
/// Pauses all sync folders, or resumes them if all of them are paused.
///
@available(macOS 14, *)
struct PauseResumeButton: View {
    let allPaused: Bool

    var body: some View {
        Button(intent: SetSyncEnabledIntent(value: allPaused)) {
            if allPaused {
                Label("Resume", systemImage: "play.fill")
            } else {
                Label("Pause", systemImage: "pause.fill")
            }
        }
        .font(.caption)
    }
}
