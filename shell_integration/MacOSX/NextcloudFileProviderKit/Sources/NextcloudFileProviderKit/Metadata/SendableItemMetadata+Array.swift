//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation

extension [SendableItemMetadata] {
    /// Return the exact page used for conversion so its reported revisions match the items handed over.
    func toFileProviderItems(
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        useStoredLocations: Bool = false,
        log: any FileProviderLogging
    ) async throws -> (items: [Item], metadatas: [SendableItemMetadata]) {
        let logger = FileProviderLogger(category: "toFileProviderItems", log: log)
        let remoteSupportsTrash = await remoteInterface.supportsTrash(account: account)
        let allFilters = await Item.getContextMenuItemTypeFilters(account: account, remoteInterface: remoteInterface)

        let (metadatas, parents) = try dbManager.resolveLocations(self, useStoredLocations: useStoredLocations)
        let items = try await metadatas.concurrentChunkedCompactMap { (itemMetadata: SendableItemMetadata) -> Item? in
            guard !itemMetadata.ocId.isEmpty else {
                logger.error("Skipping metadata with empty ocId in enumeration.", [.name: itemMetadata.fileName, .url: itemMetadata.serverUrl])
                return nil
            }

            // Reporting the server's file ID would create a second item for the root macOS tracks as .rootContainer.
            if itemMetadata.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue,
               account.matchesDAVResponsePath(itemMetadata.remotePath(), to: account.davFilesUrl, sourceMetadata: itemMetadata)
            {
                logger.debug("Skipping the files root stored under the server's file ID in enumeration.", [.item: itemMetadata.ocId, .name: itemMetadata.fileName])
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

            guard let parentItemIdentifier = parents[itemMetadata.serverUrl] else {
                logger.error("Could not get valid parentItemIdentifier for item by ocId.", [.item: itemMetadata.ocId, .name: itemMetadata.fileName])
                throw NSFileProviderError(.cannotSynchronize)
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

            return item
        }
        return (items, metadatas)
    }
}
