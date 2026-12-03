/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import SwiftUI
import SyncStatusWidgetKit
import WidgetKit

///
/// Content of the sync status widget in every supported size.
///
struct SyncStatusWidgetView: View {
    /// Accounts that fit next to the summary in the medium size.
    static let maximumListedAccounts = 3
    static let columnSpacing: CGFloat = 12
    static let rowSpacing: CGFloat = 8

    let entry: SyncStatusEntry

    @Environment(\.widgetFamily) private var family

    var body: some View {
        content
            .widgetBackground()
    }

    @ViewBuilder
    private var content: some View {
        if let snapshot = entry.snapshot {
            switch family {
            case .systemMedium:
                HStack(alignment: .top, spacing: Self.columnSpacing) {
                    SyncStatusSummaryView(snapshot: snapshot)
                    VStack(alignment: .leading, spacing: Self.rowSpacing) {
                        ForEach(snapshot.accounts.prefix(Self.maximumListedAccounts)) { account in
                            AccountStatusRow(account: account)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            default:
                SyncStatusSummaryView(snapshot: snapshot)
            }
        } else {
            Text("Open \(ExtensionConfiguration.applicationName) to see the sync status.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private extension View {
    /// Lets the system draw the widget background where it supports doing so.
    @ViewBuilder
    func widgetBackground() -> some View {
        if #available(macOS 14, *) {
            containerBackground(.fill.tertiary, for: .widget)
        } else {
            padding()
        }
    }
}
