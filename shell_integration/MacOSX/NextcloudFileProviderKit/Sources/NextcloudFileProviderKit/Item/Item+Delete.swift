//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

public extension Item {
    private func deletionCancelled(progress: Progress, error: NKError? = nil) -> Bool {
        Task.isCancelled || progress.isCancelled || error?.isCancelledError == true
    }

    /// > Note: The trashing parameter does not affect whether the server will trash this or not.
    /// That's out of our hands. Instead, this is used internally to properly handle the metadata
    /// update automatically when we conduct a move of an item to the trash.
    func delete(
        trashing: Bool = false,
        options: NSFileProviderDeleteItemOptions = [.recursive],
        domain: NSFileProviderDomain? = nil,
        progress: Progress = Progress(),
        ignoredFiles: IgnoredFilesMatcher? = nil,
        dbManager: FilesDatabaseManager,
        changeNotifier: (any ChangeNotificationInterface)? = nil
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
            progress: progress,
            ignoredFiles: ignoredFiles,
            dbManager: dbManager,
            changeNotifier: changeNotifier
        )
    }

    /// Delete an item after the caller has reserved it with `beginItemModification`.
    /// A move to the trash already owns that reservation through `modify()`.
    /// For a standalone delete, call `delete()` to acquire and release it.
    internal func deleteWhileModifying(
        trashing: Bool,
        options: NSFileProviderDeleteItemOptions = [.recursive],
        domain: NSFileProviderDomain?,
        progress: Progress = Progress(),
        ignoredFiles: IgnoredFilesMatcher? = nil,
        dbManager: FilesDatabaseManager,
        changeNotifier: (any ChangeNotificationInterface)? = nil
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

        if current.isPendingConflictCopy || current.requiresUploadListing {
            guard !trashing else { return CocoaError(.fileWriteUnknown) }
            if !current.isPendingConflictCopy {
                guard !current.directory,
                      !current.isAtHoldingPath,
                      current.hasSameLocation(as: metadata)
                else { return CocoaError(.fileWriteUnknown) }

                let source = await NetworkOperationCancellation(log: logger.log).run(progress: progress) { [self] cancellation in
                    await readSourceFile(at: current.remotePath(), cancellation: cancellation, taskHandler: registerTask)
                }
                guard !deletionCancelled(progress: progress, error: source.error) else { return CocoaError(.userCancelled) }
                guard source.error.isNotFoundError else { return CocoaError(.fileWriteUnknown) }
            }

            return discardLocalEdit()
        }
        guard current.hasSameLocation(as: metadata) else { return CocoaError(.fileWriteUnknown) }

        let relativePath = account.filesRootRelativePath(for: metadata.remotePath(), sourceMetadata: metadata)
        let isExcluded = relativePath.map { ignoredFiles?.isExcluded($0) ?? false } ?? false

        let refusalAtHoldingPath = { [self] () -> Error in
            logger.info("Not deleting an item whose folder waits to be placed again by a listing.", [.item: ocId, .name: filename])
            return NSFileProviderError(.cannotSynchronize)
        }

        guard metadata.isLockFileOfLocalOrigin == false else {
            guard !metadata.isAtHoldingPath else {
                return refusalAtHoldingPath()
            }

            return await deleteLockFile(domain: domain, dbManager: dbManager, changeNotifier: changeNotifier)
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
            return await deleteLockFile(domain: domain, dbManager: dbManager, changeNotifier: changeNotifier)
        }

        func finishMissingDeletion() -> Error? {
            logger.info("The item was not found at the delete path.", [.item: ocId, .url: serverFileNameUrl])
            guard handleMetadataDeletion() else {
                return NSFileProviderError(.cannotSynchronize)
            }
            deletionCompleted = true
            return nil
        }

        // Trash entries may have a server-assigned name after a filename collision. Resolve the
        // current name before permanently deleting the item.
        let isTrashbinPurge = !trashing && serverFileNameUrl.utf8.starts(with: (account.trashUrl + "/").utf8)
        guard hasValidDeletionSource(relativePath: relativePath, isTrashbinPurge: isTrashbinPurge) else {
            signalUploadReconciliation(for: domain)
            return CocoaError(.fileWriteUnknown)
        }
        if isTrashbinPurge {
            let resolution = await resolveTrashbinItemRemotePath(taskHandler: registerTask)
            guard !deletionCancelled(progress: progress) else { return CocoaError(.userCancelled) }
            switch resolution {
                case let .resolved(resolvedUrl):
                    serverFileNameUrl = resolvedUrl
                case .alreadyGone:
                    return finishMissingDeletion()
                case let .unresolved(error):
                    if error.isNotFoundError || error == .invalidData || error == .xmlError {
                        return CocoaError(.fileReadUnknown, userInfo: [NSUnderlyingErrorKey: error])
                    }
                    return error.fileProviderError(handlingNoSuchItemErrorUsingItemIdentifier: itemIdentifier)
            }
        }

        let error: NKError
        do {
            error = try await deleteDAVItem(
                at: serverFileNameUrl,
                isTrashbinPurge: isTrashbinPurge,
                pendingEdit: current.requiresSourceVerificationForMutation,
                domain: domain,
                progress: progress,
                taskHandler: registerTask
            )
        } catch {
            return error
        }

        if error.isNotFoundError {
            if current.status == Status.uploadError.rawValue || current.awaitsUploadVerification,
               !trashing,
               !isTrashbinPurge,
               !current.directory
            {
                return discardLocalEdit()
            }
            if current.requiresSourceVerificationForMutation {
                signalUploadReconciliation(for: domain)
                return CocoaError(.fileWriteUnknown)
            }
            return finishMissingDeletion()
        }
        guard error == .success else {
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

    /// Throw on a failed source check or conflict so an excluded rename can roll back its marker.
    /// A missing source at lookup is left to the caller's pending-edit policy.
    internal func deleteDAVItem(
        at path: String,
        isTrashbinPurge: Bool,
        pendingEdit: Bool,
        domain: NSFileProviderDomain?,
        progress: Progress,
        taskHandler: @escaping @Sendable (URLSessionTask) -> Void
    ) async throws -> NKError {
        var headers: [String: String]?
        // The fresh trash listing already verified the entry using its trash identifiers.
        if !isTrashbinPurge {
            let source = await verifySourceETag(
                at: path,
                isDirectory: metadata.directory,
                progress: progress,
                taskHandler: taskHandler
            )
            guard !deletionCancelled(progress: progress, error: source.error) else {
                throw CocoaError(.userCancelled)
            }
            if source.error.isNotFoundError {
                return source.error
            }
            guard source.error == .success else {
                signalUploadReconciliation(for: domain)
                if !pendingEdit,
                   source.error != .staleRemoteRead,
                   !source.error.isPreconditionFailedError,
                   let error = source.error.fileProviderError(handlingNoSuchItemErrorUsingItemIdentifier: itemIdentifier)
                {
                    throw error
                }
                throw CocoaError(.fileWriteUnknown)
            }
            headers = source.etag.map { ["If-Match": "\"\($0)\""] }
        }
        guard !deletionCancelled(progress: progress) else { throw CocoaError(.userCancelled) }
        let (_, _, error) = await remoteInterface.delete(
            remotePath: path,
            account: account,
            options: .init(customHeader: headers),
            taskHandler: taskHandler
        )
        if error.isCancelledError {
            throw CocoaError(.userCancelled)
        }
        let lostPendingEditSource = pendingEdit && error.isNotFoundError
        if lostPendingEditSource || error.isPreconditionFailedError {
            signalUploadReconciliation(for: domain)
            throw CocoaError(.fileWriteUnknown)
        }
        return error
    }

    internal func hasValidDeletionSource(relativePath: String?, isTrashbinPurge: Bool) -> Bool {
        guard metadata.account.utf8.elementsEqual(account.ncKitAccount.utf8),
              metadata.urlBase.utf8.elementsEqual(account.serverUrl.utf8),
              metadata.userId.utf8.elementsEqual(account.id.utf8)
        else { return false }
        if isTrashbinPurge {
            return true
        }
        guard let relativePath, !relativePath.isEmpty else { return false }
        return !relativePath.split(separator: "/").contains("..")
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
        /// The server did not return a usable trash listing.
        case unresolved(NKError)
    }

    /// Look up the item's current entry in the remote trash and return the correct DELETE URL.
    ///
    /// The database may hold a "rough" plain trashbin filename (see ``handleMetadataTrashModification()``),
    /// but the server can append a deletion timestamp. Match each identifier against its
    /// corresponding field in the fresh listing before using the server-assigned name.
    private func resolveTrashbinItemRemotePath(
        taskHandler: @escaping @Sendable (URLSessionTask) -> Void
    ) async -> TrashbinItemRemotePathResolution {
        let (listedAccount, items, _, error) = await remoteInterface.listingTrashAsync(
            filename: nil,
            showHiddenFiles: true,
            account: account.ncKitAccount,
            options: .init(customHeader: ["Cache-Control": "no-cache"]),
            taskHandler: taskHandler
        )

        guard error == .success else {
            return .unresolved(error)
        }

        let trashRoots = account.davResponseForms(of: account.trashUrl + "/")
        guard listedAccount.utf8.elementsEqual(account.ncKitAccount.utf8),
              let items,
              items.allSatisfy({ item in
                  let hasID = !item.ocId.isEmpty || !item.fileId.isEmpty
                  return hasID && trashRoots.contains { $0.utf8.elementsEqual(item.filePath.utf8) }
              })
        else { return .unresolved(.invalidData) }

        let matches = items.filter { item in
            if !item.ocId.isEmpty, item.ocId == metadata.ocId {
                return true
            }
            guard !metadata.fileId.isEmpty else { return false }
            return item.fileId == metadata.fileId
        }

        guard let match = matches.first else { return .alreadyGone }
        let hasNumericID = !match.ocId.isEmpty && match.ocId.allSatisfy(\.isNumber)
        let conflictingIDs = hasNumericID && !match.fileId.isEmpty && match.ocId != match.fileId
        let differentFileID = !metadata.fileId.isEmpty && !match.fileId.isEmpty && match.fileId != metadata.fileId
        guard matches.count == 1,
              !conflictingIDs,
              !differentFileID,
              match.directory == metadata.directory,
              items.filter({ $0.fileName == match.fileName }).count == 1,
              !match.fileName.isEmpty,
              !match.fileName.contains("/"),
              match.fileName != ".",
              match.fileName != ".."
        else { return .unresolved(.invalidData) }
        return .resolved(account.trashUrl + "/" + match.fileName)
    }
}
