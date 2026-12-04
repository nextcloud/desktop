/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import SwiftUI
import SyncStatusWidgetKit

extension SyncState {
    var title: LocalizedStringKey {
        switch self {
        case .upToDate: "Up to date"
        case .paused: "Paused"
        case .syncing: "Syncing"
        case .offline: "Offline"
        case .error: "Sync error"
        }
    }

    var symbolName: String {
        switch self {
        case .upToDate: "checkmark.circle.fill"
        case .paused: "pause.circle.fill"
        case .syncing: "arrow.triangle.2.circlepath.circle.fill"
        case .offline: "icloud.slash.fill"
        case .error: "exclamationmark.triangle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .upToDate: .green
        case .paused: .orange
        case .syncing: .blue
        case .offline: .secondary
        case .error: .red
        }
    }
}
