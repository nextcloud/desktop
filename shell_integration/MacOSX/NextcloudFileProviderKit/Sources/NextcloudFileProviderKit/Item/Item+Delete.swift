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
        let ocId = itemIdentifier.rawValue
        guard dbManager.beginItemModification(ocId: ocId) else {
            return metadata.isPendingConflictCopy ? NSFileProviderError(.cannotSynchronize) : CocoaError(.fileWriteUnknown)
        }
        defer { dbManager.endItemModification(ocId: ocId) }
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

        let ocId = itemIdentifier.rawValue
        guard let current = dbManager.itemMetadata(ocId: ocId) else {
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
            logger.info("Not deleting an item whose folder waits to be placed again by a listing.", [.item: ocId, .name: filename])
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
            isExcludedFromSync = try dbManager.excludedFromSyncMarkerExists(ocId: ocId)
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

            guard dbManager.removeExcludedFromSyncMarker(ocId: ocId) else {
                return NSFileProviderError(.cannotSynchronize)
            }

            deletionCompleted = true
            return nil
        }

        guard !isExcluded else {
            logger.info("File is in the ignore list. Will delete from local database with no remote effect.", [.item: itemIdentifier, .name: filename])
            deletionCompleted = true
            dbManager.deleteItemMetadata(ocId: ocId)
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
                        [.item: ocId, .name: filename]
                    )
                    guard handleMetadataDeletion() else {
                        return NSFileProviderError(.cannotSynchronize)
                    }
                    deletionCompleted = true
                    return nil
                case .unresolved:
                    logger.info(
                        "Could not resolve the trashbin item's server name from a fresh listing; falling back to the stored path.",
                        [.item: ocId, .url: serverFileNameUrl]
                    )
            }
        }

        func finishMissingDeletion() -> Error? {
            logger.info("The server reports the item is already gone.", [.item: ocId, .url: serverFileNameUrl])
            guard handleMetadataDeletion() else {
                return NSFileProviderError(.cannotSynchronize)
            }
            deletionCompleted = true
            return nil
        }

        // Trash purges use the trash listing to resolve server-assigned names.
        // For Files deletes, make sure the cached path still identifies the same item.
        let verifiesPendingEdit = current.requiresSourceVerificationForMutation
        let canTreatMissingItemAsSuccess = !isTrashbinPurge || usedAuthoritativeTrashbinPath
        var headers: [String: String]?
        if !isTrashbinPurge || verifiesPendingEdit {
            let source = await verifySourceETag(at: serverFileNameUrl, isDirectory: current.directory, taskHandler: registerTask)
            guard !Task.isCancelled, !source.error.isCancelledError else { return CocoaError(.userCancelled) }
            if source.error.isNotFoundError {
                if current.status == Status.uploadError.rawValue, !trashing, !isTrashbinPurge, !current.directory {
                    return discardLocalEdit()
                }
                if !verifiesPendingEdit, canTreatMissingItemAsSuccess {
                    return finishMissingDeletion()
                }
            }
            guard let etag = source.etag else {
                signalUploadReconciliation(for: domain)
                if !verifiesPendingEdit, source.error != .staleRemoteRead,
                   let error = source.error.fileProviderError(handlingNoSuchItemErrorUsingItemIdentifier: itemIdentifier)
                {
                    return error
                }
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
            if (headers != nil && error.isPreconditionFailedError) || (verifiesPendingEdit && error.isNotFoundError) {
                signalUploadReconciliation(for: domain)
                return CocoaError(.fileWriteUnknown)
            }
            if error.isNotFoundError, canTreatMissingItemAsSuccess {
                return finishMissingDeletion()
            }
            logger.error("Could not delete item.", [.item: ocId, .url: serverFileNameUrl, .error: error])
            return error.fileProviderError(handlingNoSuchItemErrorUsingItemIdentifier: itemIdentifier)
        }

        logger.info("Successfully deleted item.", [.item: ocId, .url: serverFileNameUrl])
        deletionCompleted = true

        guard trashing else {
            handleMetadataDeletion()
            return nil
        }

        return handleMetadataTrashModification()
    }

    internal func chunkUploadItemIdentifiersToDiscard(dbManager: FilesDatabaseManager) -> [String] {
        guard metadata.directory else {
            return [metadata.ocId]
        }

        // Keep chunks for in-progress or failed uploads that recursive metadata deletion
        // deliberately preserves.
        return dbManager.descendantFileOcIds(
            underRemotePath: metadata.remotePath(),
            account: metadata.account,
            statusBelow: .inUpload
        )
    }

    @discardableResult
    private func handleMetadataDeletion() -> Bool {
        let ocId = metadata.ocId

        if metadata.directory {
            return dbManager.deleteDirectoryAndSubdirectoriesMetadata(ocId: ocId) != nil
        }

        return dbManager.deleteItemMetadata(ocId: ocId)
    }

    /// NOTE: the trashing metadata modification procedure here is rough. You SHOULD run a rescan of
    /// the trash in order to ensure you are getting a correct picture of the item's current remote
    /// state! This is important particularly for receiving the correct trash bin filename in case of
    /// there being a previous item in the trash with the same name, prompting the server to rename
    /// the newly-trashed target item
    private func handleMetadataTrashModification() -> Error? {
        let ocId = metadata.ocId

        if metadata.directory {
            _ = dbManager.renameDirectoryAndPropagateToChildren(
                ocId: ocId,
                newServerUrl: account.trashUrl,
                newFileName: filename
            )
        } else {
            dbManager.renameItemMetadata(ocId: ocId, newServerUrl: account.trashUrl, newFileName: filename)
        }

        guard var metadata = dbManager.itemMetadata(ocId: ocId) else {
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
