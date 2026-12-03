/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

///
/// Sync state of an account as written by the desktop client.
///
/// The raw values are the strings the client writes into the snapshot.
///
public enum SyncState: String, Codable, Sendable, CaseIterable {
    case upToDate
    case paused
    case syncing
    case offline
    case error

    ///
    /// How much the state needs the user's attention, used to summarise several accounts by their
    /// most pressing state.
    ///
    var severity: Int {
        switch self {
        case .upToDate: 0
        case .paused: 1
        case .syncing: 2
        case .offline: 3
        case .error: 4
        }
    }
}
