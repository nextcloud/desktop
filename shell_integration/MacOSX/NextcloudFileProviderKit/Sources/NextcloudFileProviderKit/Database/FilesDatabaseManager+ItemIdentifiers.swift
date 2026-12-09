//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB

///
/// Identifying server items as the system knows them.
///
/// Metadata converted from a server response carries the server's `ocId` as item identifier. In a domain which mints its own identifiers that is a placeholder: the item is identified by the stored row of its `ocId`, or by a new UUID when no row has it yet. A domain identified by `ocId` uses the placeholder as it is.
///
extension FilesDatabaseManager {
    ///
    /// The listing with every server item identified as the system knows it.
    ///
    /// Runs inside the write which stores the listing, so concurrent listings of a new item cannot mint two identifiers for it. A stored row at the listed location wins over one elsewhere, which is a move, and a live row over a deleted one.
    ///
    func resolvingItemIdentifiers(of listing: [SendableItemMetadata], in db: Database) throws -> [SendableItemMetadata] {
        let unresolved = Set(listing.filter(needsItemIdentifier).map(\.ocId))

        guard !unresolved.isEmpty else {
            return listing
        }

        var storedByOcId: [String: [ItemMetadataRecord]] = [:]

        for chunk in Array(unresolved).chunked(into: Self.inClauseChunkSize) {
            for record in try ItemMetadataRecord.filter(chunk.contains(ItemMetadataRecord.Columns.ocId)).fetchRecords(db, logger: logger) {
                storedByOcId[record.ocId, default: []].append(record)
            }
        }

        var mintedByOcId: [String: String] = [:]

        return listing.map { metadata in
            guard needsItemIdentifier(metadata) else {
                return metadata
            }

            var resolved = metadata
            let stored = storedByOcId[metadata.ocId] ?? []
            let atLocation = stored.first { $0.hasSameLocation(as: metadata) }

            if let match = atLocation ?? stored.first(where: { !$0.deleted }) ?? stored.first {
                resolved.itemIdentifier = match.itemIdentifier
            } else {
                resolved.itemIdentifier = mintedByOcId[metadata.ocId] ?? UUID().uuidString
                mintedByOcId[metadata.ocId] = resolved.itemIdentifier
            }

            return resolved
        }
    }

    /// One server item identified as the system knows it, for an item stored outside a listing write, such as one the extension just created on the server.
    func resolvingItemIdentifier(of metadata: SendableItemMetadata) -> SendableItemMetadata? {
        guard needsItemIdentifier(metadata) else {
            return metadata
        }

        return write("Could not identify a new item.", [.item: metadata.ocId]) { db in
            try resolvingItemIdentifiers(of: [metadata], in: db).first
        } ?? nil
    }

    /// Whether `metadata` still carries the placeholder identifier of a server conversion in a domain which mints its own. The root and trash containers keep their system identifiers, and a lock file of local origin keeps the one the system gave it.
    private func needsItemIdentifier(_ metadata: SendableItemMetadata) -> Bool {
        identifierScheme == .uuid
            && metadata.itemIdentifier == metadata.ocId
            && !metadata.ocId.isEmpty
            && metadata.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue
            && metadata.ocId != NSFileProviderItemIdentifier.trashContainer.rawValue
            && !metadata.isLockFileOfLocalOrigin
    }
}
