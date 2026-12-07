//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import GRDB

/// Row of one entry inside a bundle as this client last wrote or downloaded it.
///
/// The rows live apart from item metadata because enumeration replaces that metadata with fresh server values, which would hide a change made on both sides.
///
/// The bundle itself has a row with an empty `path`. Its `etag` is the content version last reported to the system, empty while a create has not completed. Its `size` is 1 while the entries come from a download which the local bundle has not yet shown to hold. Its `modificationDate` names a pending conflict copy, 0 when there is none.
struct BundleSyncBaseRecord: Codable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "bundleSyncBase"

    /// The identifier of the bundle's root folder.
    var ocId: String

    /// The NFC path of the entry relative to the bundle, empty for the bundle itself.
    var path: String

    /// The server etag of the entry, empty for folders.
    var etag: String

    var directory: Bool

    /// The size of the local file when this client wrote or downloaded it.
    var size: Int64

    /// The modification date of the local file when this client wrote or downloaded it, in seconds since 1970.
    var modificationDate: Double
}
