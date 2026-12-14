//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

extension Item {
    /// How far the modification date of a reimported file may be from the server's, which keeps whole seconds.
    static let reimportedModificationDateTolerance: TimeInterval = 1

    ///
    /// Match an item the system offers again during a reimport to the item at its path, as stored or as the server lists it.
    ///
    /// The system offers every item it finds on disk after it dropped the item identifiers it knew, see `NSFileProviderManager.reimportItems(below:completionHandler:)`. A live row stored at the path is taken without asking the server; otherwise the server item at the path is read and stored, which gives it an item identifier.
    ///
    /// - Returns: The item at the path, as downloaded when the system offers contents for it; a collision with it when it is of another kind, or when the file on disk differs from it in size or modification date; `(nil, nil)` for a file without contents which the server no longer has, so the system removes it; an error when the server could not tell; or `nil` when the server has no item at the path and the item is to be created there.
    ///
    static func matchReimported(
        _ itemTemplate: NSFileProviderItem,
        contents url: URL?,
        remotePath: String,
        isFolder: Bool,
        sourceMetadata: SendableItemMetadata?,
        domain: NSFileProviderDomain?,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        log: any FileProviderLogging
    ) async -> (Item?, Error?)? {
        let logger = FileProviderLogger(category: "Item", log: log)
        var metadata: SendableItemMetadata

        if let stored = dbManager.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: remotePath), !stored.deleted {
            metadata = stored
        } else {
            let read = await Enumerator.readServerUrl(
                remotePath,
                account: account,
                sourceMetadata: sourceMetadata,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                domain: domain,
                enumeratedItemIdentifier: itemTemplate.itemIdentifier,
                depth: .target,
                log: log
            )

            if let error = read.error, error != .success {
                guard error.isNotFoundError else {
                    logger.error("Could not look up a reimported item on the server.", [.url: remotePath, .error: error])
                    return (nil, error.fileProviderError ?? NSFileProviderError(.cannotSynchronize))
                }

                guard isFolder || url != nil else {
                    logger.info("Refusing a reimported file without contents because the server no longer has it.", [.url: remotePath])
                    return (nil, nil)
                }

                logger.info("Creating a reimported item because the server does not have it.", [.url: remotePath])
                return nil
            }

            guard let listed = read.metadatas?.first else {
                logger.error("The server listed no item for a reimported item.", [.url: remotePath])
                return (nil, NSFileProviderError(.cannotSynchronize))
            }

            metadata = listed
        }

        let isSameFile = url.map { hasSameContents(itemTemplate, contents: $0, as: metadata) } ?? true
        let isMatch = metadata.directory == isFolder && isSameFile

        if isMatch, url != nil {
            dbManager.setMaterializationStates([(itemIdentifier: metadata.itemIdentifier, downloaded: true, visitedDirectory: nil)])
            metadata.downloaded = true
        }

        let item = await Item(
            metadata: metadata,
            parentItemIdentifier: itemTemplate.parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: metadata.contentType),
            remoteSupportsTrash: remoteInterface.supportsTrash(account: account),
            log: log
        )

        guard isMatch else {
            logger.info("A reimported item differs from the item at its path.", [.item: metadata.itemIdentifier, .url: remotePath])
            return (nil, NSError.fileProviderErrorForCollision(with: item))
        }

        logger.debug("Matched a reimported item to the item at its path.", [.item: metadata.itemIdentifier, .url: remotePath])
        return (item, nil)
    }

    /// Whether a file on disk has the size and, within ``reimportedModificationDateTolerance``, the modification date of a server item, taking the size from the file before the template and the date from the template before the file.
    private static func hasSameContents(_ itemTemplate: NSFileProviderItem, contents url: URL, as metadata: SendableItemMetadata) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = attributes?[.size] as? Int64 ?? itemTemplate.documentSize??.int64Value
        let date = (itemTemplate.contentModificationDate ?? nil) ?? attributes?[.modificationDate] as? Date

        guard let size, size == metadata.size, let date else {
            return false
        }

        return abs(date.timeIntervalSince(metadata.date)) < reimportedModificationDateTolerance
    }
}
