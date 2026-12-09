//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

public extension Item {
    /// > Note: The trashing parameter does not affect whether the server will trash this or not.
    /// That's out of our hands. Instead, this is used internally to properly handle the metadata
    /// update automatically when we conduct a move of an item to the trash.
    func delete(
        trashing: Bool = false,
        options: NSFileProviderDeleteItemOptions = [.recursive],
        domain: NSFileProviderDomain? = nil,
        ignoredFiles: IgnoredFilesMatcher? = nil,
        dbManager: FilesDatabaseManager
    ) async -> Error? {
        let rawItemIdentifier = itemIdentifier.rawValue
        guard dbManager.beginItemModification(itemIdentifier: rawItemIdentifier) else {
            return metadata.isPendingConflictCopy ? NSFileProviderError(.cannotSynchronize) : CocoaError(.fileWriteUnknown)
        }
        defer { dbManager.endItemModification(itemIdentifier: rawItemIdentifier) }
        return await deleteWhileModifying(
            trashing: trashing,
            options: options,
            domain: domain,
            ignoredFiles: ignoredFiles,
            dbManager: dbManager
        )
    }

    /// Delete an item after the caller has reserved it with `beginItemModification`.
    /// A move to the trash already owns that reservation through `modify()`.
    /// For a standalone delete, call `delete()` to acquire and release it.
    internal func deleteWhileModifying(
        trashing: Bool,
        options: NSFileProviderDeleteItemOptions = [.recursive],
        domain: NSFileProviderDomain?,
        ignoredFiles: IgnoredFilesMatcher? = nil,
        dbManager: FilesDatabaseManager
    ) async -> Error? {
        // `childItemCount` is nil both for a file and for a directory nobody has enumerated, so
        // a directory whose contents are unknown must not be treated as empty here.
        let isEmptyDirOrIsFile = !metadata.directory || childItemCount == 0

        guard trashing || isEmptyDirOrIsFile || options.contains(.recursive) else {
            return NSFileProviderError(.directoryNotEmpty)
        }

        let chunkUploadOwnerIdentifiersToDiscard = chunkUploadItemIdentifiersToDiscard(dbManager: dbManager)
        var deletionCompleted = false
        defer {
            if deletionCompleted {
                discardChunkUploads(
                    forItemIdentifiers: chunkUploadOwnerIdentifiersToDiscard,
                    usingRemoteInterface: remoteInterface,
                    dbManager: dbManager,
                    logger: logger
                )
            }
        }

        let rawItemIdentifier = itemIdentifier.rawValue
        guard let current = dbManager.itemMetadata(NSFileProviderItemIdentifier(rawItemIdentifier)) else {
            return NSFileProviderError(.cannotSynchronize)
        }
        if current.deleted, !current.isAtHoldingPath {
            return nil
        }
        let registerTask: @Sendable (URLSessionTask) -> Void = { task in
            if let domain {
                NSFileProviderManager(for: domain)?.register(
                    task,
                    forItemWithIdentifier: self.itemIdentifier,
                    completionHandler: { _ in }
                )
            }
        }
        func discardLocalEdit() -> Error? {
            do {
                try dbManager.discardPendingUploadWhileModifying(current)
                deletionCompleted = true
                signalUploadReconciliation(for: domain)
                return nil
            } catch {
                return error
            }
        }

        if current.isPendingConflictCopy || current.status == Status.uploadAwaitingReconciliation.rawValue {
            guard !trashing else { return CocoaError(.fileWriteUnknown) }
            if !current.isPendingConflictCopy {
                guard !current.directory,
                      !current.isAtHoldingPath,
                      current.hasSameLocation(as: metadata)
                else { return CocoaError(.fileWriteUnknown) }

                let source = await NetworkOperationCancellation(log: logger.log).run(progress: Progress()) { [self] cancellation in
                    await readSourceFile(at: current.remotePath(), cancellation: cancellation, taskHandler: registerTask)
                }
                guard !Task.isCancelled, !source.error.isCancelledError else { return CocoaError(.userCancelled) }
                guard source.error.isNotFoundError else { return CocoaError(.fileWriteUnknown) }
            }

            return discardLocalEdit()
        }
        guard current.hasSameLocation(as: metadata) else { return CocoaError(.fileWriteUnknown) }

        let relativePath = account.filesRootRelativePath(for: metadata.remotePath())
        let isExcluded = relativePath.map { ignoredFiles?.isExcluded($0) ?? false } ?? false

        let refusalAtHoldingPath = { [self] () -> Error in
            logger.info("Not deleting an item whose folder waits to be placed again by a listing.", [.item: rawItemIdentifier, .name: filename])
            return NSFileProviderError(.cannotSynchronize)
        }

        guard metadata.isLockFileOfLocalOrigin == false else {
            guard !metadata.isAtHoldingPath else {
                return refusalAtHoldingPath()
            }

            return await deleteLockFile(domain: domain, dbManager: dbManager)
        }

        let isExcludedFromSync: Bool

        do {
            isExcludedFromSync = try dbManager.excludedFromSyncMarkerExists(itemIdentifier: itemIdentifier.rawValue)
        } catch {
            // Without the marker it is unknown whether this deletion must stay local, so it is not forwarded to the server.
            logger.error("Could not look up whether the item is excluded from sync. Not deleting.", [.item: itemIdentifier, .name: filename, .error: error])
            return NSFileProviderError(.cannotSynchronize)
        }

        if isExcludedFromSync {
            logger.info("Item deletion follows an exclusion from sync. Will delete from local database with no remote effect.", [.item: itemIdentifier, .name: filename])

            guard handleMetadataDeletion() else {
                return NSFileProviderError(.cannotSynchronize)
            }

            guard dbManager.removeExcludedFromSyncMarker(itemIdentifier: itemIdentifier.rawValue) else {
                return NSFileProviderError(.cannotSynchronize)
            }

            deletionCompleted = true
            return nil
        }

        guard !isExcluded else {
            logger.info("File is in the ignore list. Will delete from local database with no remote effect.", [.item: itemIdentifier, .name: filename])
            deletionCompleted = true
            dbManager.deleteItemMetadata(itemIdentifier: rawItemIdentifier)
            return nil
        }

        guard !metadata.isAtHoldingPath else {
            return refusalAtHoldingPath()
        }

        var serverFileNameUrl = metadata.remotePath()

        guard serverFileNameUrl != "" else {
            return NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier)
        }

        guard metadata.classFile != "lock", !isLockFileName(metadata.fileName) else {
            return await deleteLockFile(domain: domain, dbManager: dbManager)
        }

        // Trash entries may have a server-assigned name after a filename collision. Resolve the
        // current name before permanently deleting the item.
        let isTrashbinPurge = !trashing && metadata.serverUrl.hasPrefix(account.trashUrl)
        var usedAuthoritativeTrashbinPath = false
        if isTrashbinPurge {
            switch await resolveTrashbinItemRemotePath(domain: domain) {
                case let .resolved(resolvedUrl):
                    serverFileNameUrl = resolvedUrl
                    usedAuthoritativeTrashbinPath = true
                case .alreadyGone:
                    logger.info(
                        "Trashbin item no longer present in a fresh trash listing; treating permanent delete as already complete.",
                        [.item: rawItemIdentifier, .name: filename]
                    )
                    guard handleMetadataDeletion() else {
                        return NSFileProviderError(.cannotSynchronize)
                    }
                    deletionCompleted = true
                    return nil
                case .unresolved:
                    logger.info(
                        "Could not resolve the trashbin item's server name from a fresh listing; falling back to the stored path.",
                        [.item: rawItemIdentifier, .url: serverFileNameUrl]
                    )
            }
        }

        var headers: [String: String]?
        let isFailedEdit = current.status == Status.uploadError.rawValue
        let requiresVerification = current.requiresSourceVerificationForMutation
        if requiresVerification {
            let source = await verifySourceETag(at: serverFileNameUrl, taskHandler: registerTask)
            guard !Task.isCancelled, !source.error.isCancelledError else { return CocoaError(.userCancelled) }
            if isFailedEdit,
               !trashing,
               !isTrashbinPurge,
               !current.directory,
               source.error.isNotFoundError
            {
                return discardLocalEdit()
            }
            guard let etag = source.etag else {
                signalUploadReconciliation(for: domain)
                return CocoaError(.fileWriteUnknown)
            }
            headers = ["If-Match": "\"\(etag)\""]
        }
        let (_, _, error) = await remoteInterface.delete(
            remotePath: serverFileNameUrl,
            account: account,
            options: .init(customHeader: headers),
            taskHandler: registerTask
        )

        guard error == .success else {
            if requiresVerification, error.isNotFoundError || error.isPreconditionFailedError {
                signalUploadReconciliation(for: domain)
                return CocoaError(.fileWriteUnknown)
            }
            // Treat 404s as success unless a trash purge used an unresolved fallback path.
            // That path may be stale when the server renamed a colliding trash entry.
            let canTreatMissingItemAsSuccess = !isTrashbinPurge || usedAuthoritativeTrashbinPath
            if error.isNotFoundError, canTreatMissingItemAsSuccess {
                logger.info(
                    "Delete returned 404; treating the item as already gone.",
                    [.item: rawItemIdentifier, .url: serverFileNameUrl]
                )
                guard handleMetadataDeletion() else {
                    return NSFileProviderError(.cannotSynchronize)
                }
                deletionCompleted = true
                return nil
            }
            logger.error("Could not delete item.", [.item: rawItemIdentifier, .url: serverFileNameUrl, .error: error])
            return error.fileProviderError(handlingNoSuchItemErrorUsingItemIdentifier: itemIdentifier)
        }

        logger.info("Successfully deleted item.", [.item: rawItemIdentifier, .url: serverFileNameUrl])
        deletionCompleted = true

        guard trashing else {
            handleMetadataDeletion()
            return nil
        }

        return handleMetadataTrashModification()
    }

    internal func chunkUploadItemIdentifiersToDiscard(dbManager: FilesDatabaseManager) -> [String] {
        guard metadata.directory else {
            return [metadata.itemIdentifier]
        }

        // Keep chunks for in-progress or failed uploads that recursive metadata deletion
        // deliberately preserves.
        return dbManager.descendantFileItemIdentifiers(
            underRemotePath: metadata.remotePath(),
            account: metadata.account,
            statusBelow: .inUpload
        )
    }

    @discardableResult
    private func handleMetadataDeletion() -> Bool {
        let rawItemIdentifier = metadata.itemIdentifier

        if metadata.directory {
            return dbManager.deleteDirectoryAndSubdirectoriesMetadata(itemIdentifier: rawItemIdentifier) != nil
        }

        return dbManager.deleteItemMetadata(itemIdentifier: rawItemIdentifier)
    }

    /// NOTE: the trashing metadata modification procedure here is rough. You SHOULD run a rescan of
    /// the trash in order to ensure you are getting a correct picture of the item's current remote
    /// state! This is important particularly for receiving the correct trash bin filename in case of
    /// there being a previous item in the trash with the same name, prompting the server to rename
    /// the newly-trashed target item
    private func handleMetadataTrashModification() -> Error? {
        let rawItemIdentifier = metadata.itemIdentifier

        if metadata.directory {
            _ = dbManager.renameDirectoryAndPropagateToChildren(
                itemIdentifier: rawItemIdentifier,
                newServerUrl: account.trashUrl,
                newFileName: filename
            )
        } else {
            dbManager.renameItemMetadata(itemIdentifier: rawItemIdentifier, newServerUrl: account.trashUrl, newFileName: filename)
        }

        guard var metadata = dbManager.itemMetadata(NSFileProviderItemIdentifier(rawItemIdentifier)) else {
            logger.error("Could not find item metadata! Cannot finish trashing procedure!", [.item: itemIdentifier, .name: filename])
            return NSFileProviderError(.cannotSynchronize)
        }

        metadata.trashbinFileName = filename
        metadata.trashbinDeletionTime = Date()
        metadata.trashbinOriginalLocation = String(self.metadata.serverUrl + "/" + filename).replacingOccurrences(of: account.davFilesUrl + "/", with: "")
        dbManager.addItemMetadata(metadata)

        return nil
    }

    /// Outcome of resolving the true server path for a trashbin item about to be permanently deleted.
    enum TrashbinItemRemotePathResolution: Sendable {
        /// The item was found in the remote trash; the associated URL is the correct DELETE target
        /// (including any server-assigned ".d<deletion-timestamp>" suffix).
        case resolved(String)
        /// The item is no longer present in the remote trash — already permanently removed.
        case alreadyGone
        /// The trash listing itself failed (e.g. transient error); the caller should fall back.
        case unresolved
    }

    /// Look up the item's current entry in the remote trash and return the correct DELETE URL.
    ///
    /// The database may hold a "rough" plain trashbin filename (see ``handleMetadataTrashModification()``),
    /// but the server names collided trash entries `"<name>.d<deletion-timestamp>"`. Matching the fresh
    /// listing by `ocId`/`fileId` (the server sometimes returns the `fileId` as the trash `ocId`, mirroring
    /// ``Item/trash(_:account:dbManager:domain:log:)``) yields the real on-server name.
    private func resolveTrashbinItemRemotePath(
        domain: NSFileProviderDomain?
    ) async -> TrashbinItemRemotePathResolution {
        let (_, items, _, error) = await remoteInterface.listingTrashAsync(
            filename: nil,
            showHiddenFiles: true,
            account: account.ncKitAccount,
            options: .init(),
            taskHandler: { task in
                if let domain {
                    NSFileProviderManager(for: domain)?.register(
                        task,
                        forItemWithIdentifier: self.itemIdentifier,
                        completionHandler: { _ in }
                    )
                }
            }
        )

        guard error == .success else {
            return .unresolved
        }

        guard let match = items?.first(where: {
            $0.ocId == metadata.ocId || $0.fileId == metadata.fileId
        }) else {
            return .alreadyGone
        }

        return .resolved(account.trashUrl + "/" + match.fileName)
    }
}
