/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import SwiftUI
import SyncStatusWidgetKit

///
/// One account with its sync state.
///
struct AccountStatusRow: View {
    /// Keeps the account names aligned whatever the width of the state symbol.
    static let symbolWidth: CGFloat = 18
    static let spacing: CGFloat = 6

    let account: AccountSyncStatus

    var body: some View {
        HStack(spacing: Self.spacing) {
            Image(systemName: account.state.symbolName)
                .foregroundStyle(account.state.tint)
                .frame(width: Self.symbolWidth)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 0) {
                Text(account.displayName)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(account.state.title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
