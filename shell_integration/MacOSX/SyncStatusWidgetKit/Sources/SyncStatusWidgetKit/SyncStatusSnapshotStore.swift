/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import Foundation

///
/// Reads the ``SyncStatusSnapshot`` the desktop client keeps in the shared app group container.
///
public struct SyncStatusSnapshotStore: Sendable {
    /// File name of the snapshot inside the app group container. The client uses the same name.
    public static let fileName = "SyncStatusWidget.json"

    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    ///
    /// Locates the snapshot in the container of the given app group.
    ///
    /// - Returns: `nil` if the process has no access to the app group container.
    ///
    public init?(appGroupIdentifier: String) {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) else {
            return nil
        }

        self.init(fileURL: container.appendingPathComponent(Self.fileName))
    }

    /// The current snapshot, or `nil` if the client has not written a readable one yet.
    public func load() -> SyncStatusSnapshot? {
        guard let data = try? Data(contentsOf: fileURL) else {
            return nil
        }

        return SyncStatusSnapshot.decode(from: data)
    }
}
