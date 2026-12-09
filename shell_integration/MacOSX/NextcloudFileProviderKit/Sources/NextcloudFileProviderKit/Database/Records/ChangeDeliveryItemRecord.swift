//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB

/// One durably stored item of a multi-batch File Provider change enumeration.
struct ChangeDeliveryItemRecord: Codable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "changeDeliveryItem"

    typealias Columns = CodingKeys

    enum CodingKeys: String, CodingKey, ColumnExpression {
        case deleted
        case metadataData
        case revision
        case sequence
        case sessionId
    }

    var sessionId: String
    var sequence: Int
    var metadataData: Data
    var deleted: Bool
    /// For a deletion, the revision of the item's row when the session was stored; acknowledging the deletion removes the row only at that revision. `nil` for an update, or when there was no row.
    var revision: Int64?

    static func storedMetadata(_ metadata: SendableItemMetadata, domainAccount: Account? = nil) -> SendableItemMetadata {
        let record = ItemMetadataRecord(metadata, domainAccount: domainAccount)
        var stored = record.metadata
        stored.serverUrl = record.storedServerUrl
        stored.path = record.storedPath
        return stored
    }

    static func restoreMetadata(_ stored: SendableItemMetadata) -> SendableItemMetadata {
        let paths = PersistedItemPaths(serverUrl: stored.urlBase, userId: stored.userId)
        var metadata = stored
        metadata.serverUrl = paths.parentURL(for: stored.serverUrl)
        metadata.path = paths.path(for: stored.path)
        return metadata
    }

    static func migrateMetadata(_ data: Data) throws -> Data? {
        guard let original = try? JSONDecoder().decode(SendableItemMetadata.self, from: data) else { return nil }
        let stored = storedMetadata(original)
        guard stored != original else { return nil }
        return try JSONEncoder().encode(stored)
    }
}
