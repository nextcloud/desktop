/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import Foundation

///
/// Sync status of one account of the desktop client.
///
public struct AccountSyncStatus: Codable, Sendable, Equatable, Identifiable {
    /// The client's identifier of the account.
    public let id: String

    /// Human-readable account name, for example `alice@cloud.example.com`.
    public let displayName: String

    public let state: SyncState

    /// Number of files in the running sync, or 0 while the client is still discovering changes.
    public let pendingFiles: Int

    /// When the account was last completely synced. Only present while it is up to date.
    public let lastSyncTime: Date?

    public init(id: String, displayName: String, state: SyncState, pendingFiles: Int = 0, lastSyncTime: Date? = nil) {
        self.id = id
        self.displayName = displayName
        self.state = state
        self.pendingFiles = pendingFiles
        self.lastSyncTime = lastSyncTime
    }
}
