//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

extension [SendableItemMetadata] {
    /// Resolve parents locally. A directory at a deferred child's path is insufficient until its listing confirms the child.
    func toFileProviderItems(
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        listedChildIds: Set<String> = [],
        log: any FileProviderLogging
    ) async throws -> (items: [Item], deferred: [String]) {
        let pending = isEmpty ? [:] : try dbManager.pendingParentReconciliations()
        let logger = FileProviderLogger(category: "toFileProviderItems", log: log)
        let remoteSupportsTrash = await remoteInterface.supportsTrash(account: account)
        let allFilters = await Item.getContextMenuItemTypeFilters(account: account, remoteInterface: remoteInterface)

        let candidates = try await indices.concurrentChunkedCompactMap { index -> (index: Int, item: Item?)? in
            let itemMetadata = self[index]
            guard !itemMetadata.ocId.isEmpty else {
                logger.error("Skipping metadata with empty ocId in enumeration.", [.name: itemMetadata.fileName, .url: itemMetadata.serverUrl])
                return nil
            }

            guard !itemMetadata.e2eEncrypted else {
                logger.info("Skipping encrypted metadata in enumeration.", [.item: itemMetadata.ocId, .name: itemMetadata.fileName])
                return nil
            }

            guard !isLockFileName(itemMetadata.fileName) else {
                logger.info("Skipping remote lock file item metadata in enumeration.", [.item: itemMetadata.ocId, .name: itemMetadata.fileName])
                return nil
            }

            // The parked folder above the row is or will be reported deleted, and the row is enumerated again once a listing has placed it.
            guard !itemMetadata.isAtHoldingPath else {
                logger.debug("Skipping metadata below a parked folder in enumeration.", [.item: itemMetadata.ocId, .name: itemMetadata.fileName])
                return nil
            }

            let needsListing = pending[itemMetadata.ocId] != nil && !listedChildIds.contains(itemMetadata.ocId)
            guard !needsListing, let parentItemIdentifier = dbManager.parentItemIdentifierFromMetadata(itemMetadata) else {
                logger.debug("Deferring an item until its parent has been reconciled.", [.item: itemMetadata.ocId])
                return (index, nil)
            }

            let displayFileActions = Item.typeHasApplicableContextMenuItems(filters: allFilters, candidate: itemMetadata.contentType)

            let item = Item(
                metadata: itemMetadata,
                parentItemIdentifier: parentItemIdentifier,
                account: account,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                displayFileActions: displayFileActions,
                remoteSupportsTrash: remoteSupportsTrash,
                log: log
            )

            logger.debug("Will enumerate item.", [.item: itemMetadata.ocId, .name: itemMetadata.fileName])

            return (index, item)
        }

        let missing = candidates.compactMap { $0.item == nil ? self[$0.index] : nil }
        var items = candidates.compactMap(\.item)
        guard !missing.isEmpty || !pending.isEmpty else { return (items, []) }

        // A child can resolve its immediate parent even when that folder itself is deferred.
        let directories = Set((Array(pending.values) + missing).filter(\.directory).map { $0.remotePath() })
        var deferred = missing.map(\.ocId)
        items.removeAll { item in
            guard directories.contains(where: { item.metadata.isDescendant(of: $0) }) else { return false }
            deferred.append(item.metadata.ocId)
            return true
        }
        return (items, deferred)
    }
}
