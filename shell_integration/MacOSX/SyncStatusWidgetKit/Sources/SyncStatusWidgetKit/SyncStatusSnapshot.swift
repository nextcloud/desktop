/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import Foundation

///
/// The sync status the desktop client publishes for its widgets and controls.
///
/// The client writes it as JSON into the shared app group container (see
/// `SyncStatusWidgetPublisher` in `src/gui/macOS`). Both sides have to agree on the field names
/// and on ``currentVersion``.
///
public struct SyncStatusSnapshot: Codable, Sendable, Equatable {
    /// Format version this code understands. Snapshots of any other version are ignored.
    public static let currentVersion = 1

    public let version: Int

    /// `false` once the client has quit, so its state may be outdated and commands go unanswered.
    public let clientRunning: Bool

    /// Whether there is at least one sync folder that can be paused and resumed.
    public let canPause: Bool

    /// Whether all sync folders are paused.
    public let allPaused: Bool

    public let accounts: [AccountSyncStatus]

    public init(
        version: Int = currentVersion,
        clientRunning: Bool,
        canPause: Bool,
        allPaused: Bool,
        accounts: [AccountSyncStatus]
    ) {
        self.version = version
        self.clientRunning = clientRunning
        self.canPause = canPause
        self.allPaused = allPaused
        self.accounts = accounts
    }

    ///
    /// Decodes a snapshot written by the client.
    ///
    /// - Returns: `nil` if the data is malformed or of another format version.
    ///
    public static func decode(from data: Data) -> SyncStatusSnapshot? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        guard let snapshot = try? decoder.decode(SyncStatusSnapshot.self, from: data),
              snapshot.version == currentVersion
        else {
            return nil
        }

        return snapshot
    }

    /// The most pressing state of all accounts, or ``SyncState/upToDate`` without accounts.
    public var overallState: SyncState {
        accounts.map(\.state).max { $0.severity < $1.severity } ?? .upToDate
    }

    /// Number of files in the running syncs of all accounts.
    public var pendingFiles: Int {
        accounts.reduce(0) { $0 + $1.pendingFiles }
    }

    /// The most recent completed sync, provided that every account is up to date.
    public var lastSyncTime: Date? {
        guard overallState == .upToDate else {
            return nil
        }

        return accounts.compactMap(\.lastSyncTime).max()
    }

    /// Whether a pause or resume button makes sense: there is something to pause and someone to ask.
    public var canTogglePause: Bool {
        clientRunning && canPause
    }
}
