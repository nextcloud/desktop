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
    /// Runs inside the write which stores the listing, so concurrent listings of a new item cannot mint two identifiers for it. An item mounted at several paths has a row for each, so each listed location takes the row of its own: the stored row at that location; else a row elsewhere, which then moves, a live one before a deleted one; else a new UUID. No two listed locations take the same row, and a row elsewhere is not taken while it is still listed at its own location.
    ///
    /// - Parameters:
    ///   - keptElsewhere: Item identifiers of rows the server still lists at their stored location, outside this listing.
    ///   - listedWithoutStoredRow: The `ocId`s of listed items which had no live row when their stored locations were checked. A live row elsewhere of such an item was written since by a listing of another location, so it is not taken.
    ///   - takesRowsElsewhere: Whether a listed location without a row of its own may take a row elsewhere at all.
    ///
    func resolvingItemIdentifiers(
        of listing: [SendableItemMetadata],
        keptElsewhere: Set<String> = [],
        listedWithoutStoredRow: Set<String> = [],
        takesRowsElsewhere: Bool = true,
        in db: Database
    ) throws -> [SendableItemMetadata] {
        let unresolved = Set(listing.filter(needsItemIdentifier).map(\.ocId))

        guard !unresolved.isEmpty else {
            return listing
        }

        var storedByOcId: [String: [ItemMetadataRecord]] = [:]

        for chunk in Array(unresolved).chunked(into: Self.inClauseChunkSize) {
            let records = try ItemMetadataRecord
                .filter(chunk.contains(ItemMetadataRecord.Columns.ocId))
                .order(ItemMetadataRecord.Columns.deleted)
                .fetchRecords(db, logger: logger)

            for record in records {
                storedByOcId[record.ocId, default: []].append(record)
            }
        }

        let listedByOcId = Dictionary(grouping: listing.filter { unresolved.contains($0.ocId) }, by: \.ocId)
        var claimed = Set<String>()
        var resolvedByOcId: [String: [SendableItemMetadata]] = [:]

        return listing.map { metadata in
            guard needsItemIdentifier(metadata) else {
                return metadata
            }

            var resolved = metadata

            if let sameLocation = resolvedByOcId[metadata.ocId]?.first(where: { $0.hasSameLocation(as: metadata) }) {
                resolved.itemIdentifier = sameLocation.itemIdentifier
                return resolved
            }

            let unclaimed = storedByOcId[metadata.ocId, default: []].filter { !claimed.contains($0.itemIdentifier) }
            let match = unclaimed.first { $0.hasSameLocation(as: metadata) } ?? unclaimed.first { stored in
                takesRowsElsewhere
                    && !keptElsewhere.contains(stored.itemIdentifier)
                    && !(listedWithoutStoredRow.contains(stored.ocId) && !stored.deleted)
                    && listedByOcId[stored.ocId]?.contains { stored.hasSameLocation(as: $0) } != true
            }

            resolved.itemIdentifier = match?.itemIdentifier ?? UUID().uuidString
            claimed.insert(resolved.itemIdentifier)
            resolvedByOcId[metadata.ocId, default: []].append(resolved)
            return resolved
        }
    }

    /// One server item identified as the system knows it, for an item stored outside a listing write, such as one the extension just created on the server. Only a row at its location is reused, because a row elsewhere belongs to another mount of the same server item.
    func resolvingItemIdentifier(of metadata: SendableItemMetadata) -> SendableItemMetadata? {
        guard needsItemIdentifier(metadata) else {
            return metadata
        }

        return write("Could not identify a new item.", [.item: metadata.ocId]) { db in
            try resolvingItemIdentifiers(of: [metadata], takesRowsElsewhere: false, in: db).first
        } ?? nil
    }

    ///
    /// The item identifier the system knows for the server item `ocId`, for a caller which knows the item only from the server.
    ///
    /// - Parameter remotePath: The path of the item relative to the account's files root. It picks the mount of an item mounted at several paths.
    /// - Returns: The identifier of the live row of `ocId` at `remotePath`, else of another live row of `ocId`, else `nil`.
    ///
    public func itemIdentifier(ocId: String, remotePath: String) -> String? {
        let remoteUrl = account.davFilesUrl + "/" + remotePath

        return read("Could not look up the item identifier of a server item.", [.item: ocId, .url: remoteUrl]) { db in
            if let atPath = try itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: remoteUrl, in: db), atPath.ocId == ocId, !atPath.deleted {
                return atPath.itemIdentifier
            }

            guard let live = try itemMetadata(ocId: ocId, in: db), !live.deleted else {
                return nil
            }

            return live.itemIdentifier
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
