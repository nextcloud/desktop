/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import SwiftUI
import SyncStatusWidgetKit

///
/// The overall sync status of all accounts with the pause or resume button.
///
struct SyncStatusSummaryView: View {
    static let spacing: CGFloat = 4

    let snapshot: SyncStatusSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: Self.spacing) {
            Text(ExtensionConfiguration.applicationName)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 0)

            Image(systemName: snapshot.overallState.symbolName)
                .font(.title)
                .foregroundStyle(snapshot.overallState.tint)
                .accessibilityHidden(true)

            Text(snapshot.overallState.title)
                .font(.headline)
                .lineLimit(1)

            detail
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            Spacer(minLength: 0)

            if snapshot.canTogglePause, #available(macOS 14, *) {
                PauseResumeButton(allPaused: snapshot.allPaused)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var detail: some View {
        if !snapshot.clientRunning {
            Text("\(ExtensionConfiguration.applicationName) is not running")
        } else if snapshot.overallState == .syncing, snapshot.pendingFiles > 0 {
            Text("\(snapshot.pendingFiles) files")
        } else if let lastSyncTime = snapshot.lastSyncTime {
            if #available(macOS 15, *) {
                Text("Synced \(Text(.currentDate, format: .reference(to: lastSyncTime, maxFieldCount: 1)))")
            } else {
                Text("Synced \(Text(lastSyncTime, style: .relative)) ago")
            }
        }
    }
}
