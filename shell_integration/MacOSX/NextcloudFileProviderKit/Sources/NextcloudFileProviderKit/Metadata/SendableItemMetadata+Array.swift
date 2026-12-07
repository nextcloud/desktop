//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

extension [SendableItemMetadata] {
    ///
    /// Concurrently compact chunks of an array of ``SendableItemMetadata`` to an array of ``Item``.
    ///
    /// - Parameter isInsidePackage: The test from ``FilesDatabaseManager/insidePackageTest()`` a caller already decided with, otherwise a new one.
    func toFileProviderItems(account: Account, remoteInterface: RemoteInterface, dbManager: FilesDatabaseManager, isInsidePackage: (@Sendable (SendableItemMetadata) -> Bool)? = nil, log: any FileProviderLogging) async throws -> [Item] {
        let logger = FileProviderLogger(category: "toFileProviderItems", log: log)
        let remoteSupportsTrash = await remoteInterface.supportsTrash(account: account)
        let allFilters = await Item.getContextMenuItemTypeFilters(account: account, remoteInterface: remoteInterface)
        let isInsidePackage = isInsidePackage ?? dbManager.insidePackageTest()

        return try await concurrentChunkedCompactMap { (itemMetadata: SendableItemMetadata) -> Item? in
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

            // The package is the item; a change inside it reaches the system as a change of the package.
            guard !isInsidePackage(itemMetadata) else {
                logger.debug("Skipping metadata inside a package in enumeration.", [.item: itemMetadata.ocId, .name: itemMetadata.fileName])
                return nil
            }

            guard let parentItemIdentifier = dbManager.parentItemIdentifierFromMetadata(itemMetadata) else {
                logger.error("Could not get valid parentItemIdentifier for item by ocId.", [.item: itemMetadata.ocId, .name: itemMetadata.fileName])
                throw FilesDatabaseManager.parentMetadataNotFoundError(for: itemMetadata)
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
    }
}
