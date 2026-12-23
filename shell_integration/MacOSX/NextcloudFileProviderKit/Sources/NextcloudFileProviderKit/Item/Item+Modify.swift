//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC
import NextcloudKit
import os

public extension Item {
    private typealias UploadContents = (digest: String, size: Int64)

    private enum UploadVerification {
        /// A nil digest permits a conditional retry without accepting the edit.
        case version(etag: String, digest: String?)
        case relocated
        case unavailable
    }

    private enum RemoteDeletionResult {
        case success
        case retryableFailure(Error)
        case permanentFailure
    }

    private func deleteRemoteItem(
        progress: Progress,
        domain: NSFileProviderDomain?,
        dbManager: FilesDatabaseManager
    ) async -> RemoteDeletionResult {
        let remotePath = metadata.remotePath()
        let chunkUploadOwnerIdentifiersToDiscard = chunkUploadItemIdentifiersToDiscard(dbManager: dbManager)
        let registerTask: @Sendable (URLSessionTask) -> Void = { task in
            if let domain {
                NSFileProviderManager(for: domain)?.register(
                    task,
                    forItemWithIdentifier: self.itemIdentifier,
                    completionHandler: { _ in }
                )
            }
        }
        let relativePath = account.filesRootRelativePath(for: remotePath, sourceMetadata: metadata)
        guard let current = dbManager.itemMetadata(ocId: metadata.ocId),
              !current.deleted,
              current.hasSameLocation(as: metadata),
              hasValidDeletionSource(relativePath: relativePath, isTrashbinPurge: false)
        else {
            signalUploadReconciliation(for: domain)
            return .retryableFailure(CocoaError(.fileWriteUnknown))
        }
        let error: NKError
        do {
            error = try await deleteDAVItem(
                at: remotePath,
                isTrashbinPurge: false,
                pendingEdit: current.requiresSourceVerificationForMutation,
                domain: domain,
                progress: progress,
                taskHandler: registerTask
            )
        } catch {
            return .retryableFailure(error)
        }
        if current.requiresSourceVerificationForMutation, error.isNotFoundError {
            signalUploadReconciliation(for: domain)
            return .retryableFailure(CocoaError(.fileWriteUnknown))
        }
        guard error == .success || error.isNotFoundError else {
            logger.error("Could not delete the remote item for an excluded destination.", [.item: itemIdentifier, .url: remotePath, .error: error])

            if error == .urlError || error.isCouldntConnectError {
                return .retryableFailure(NSFileProviderError(.serverUnreachable))
            }

            if error.isUnauthenticatedError || error.isUnauthorizedError {
                return .retryableFailure(NSFileProviderError(.notAuthenticated))
            }

            // Server-side permission and policy failures are not made recoverable by retrying.
            // Keep the exclusion marker so the provider's follow-up delete remains local-only.
            return .permanentFailure
        }

        logger.info("Deleted the remote item for an excluded destination.", [.item: itemIdentifier, .url: remotePath])
        discardChunkUploads(
            forItemIdentifiers: chunkUploadOwnerIdentifiersToDiscard,
            usingRemoteInterface: remoteInterface,
            dbManager: dbManager,
            logger: logger
        )
        return .success
    }

    /// Move or rename the item without overwriting the destination. Verify the source before moving a file with an unresolved local edit.
    ///
    /// - Parameters:
    ///   - newFileName: Name at the destination.
    ///   - newParentItemIdentifier: File Provider identifier of the destination parent.
    ///   - newParentItemRemotePath: Server path of the destination parent.
    ///   - verifiedSourceETag: Strong ETag from an earlier verification of the source, if available.
    ///   - contentOptions: File Provider options for a content edit requested with the move.
    ///   - domain: Domain used to register tasks and signal reconciliation, if available.
    ///   - progress: Progress whose cancellation is checked during source verification and move recovery.
    ///   - dbManager: Metadata database that records the move.
    /// - Returns: The resulting item on success or an error if the move could not be completed.
    func move(
        newFileName: String,
        newParentItemIdentifier: NSFileProviderItemIdentifier,
        newParentItemRemotePath: String,
        verifiedSourceETag: String? = nil,
        contentOptions: NSFileProviderModifyItemOptions? = nil,
        domain: NSFileProviderDomain? = nil,
        progress: Progress,
        dbManager: FilesDatabaseManager
    ) async -> (Item?, Error?) {
        let ocId = itemIdentifier.rawValue
        guard dbManager.beginItemModification(ocId: ocId) else {
            return (nil, Self.uploadVerificationRetryError(progress: progress))
        }
        defer { dbManager.endItemModification(ocId: ocId) }
        return await moveWhileModifying(
            newFileName: newFileName,
            newParentItemIdentifier: newParentItemIdentifier,
            newParentItemRemotePath: newParentItemRemotePath,
            verifiedSourceETag: verifiedSourceETag,
            contentOptions: contentOptions,
            domain: domain,
            progress: progress,
            dbManager: dbManager
        )
    }

    /// The caller must already hold the item reservation from `beginItemModification`.
    /// This lets `modify()` keep the reservation across the move and any following content upload.
    private func moveWhileModifying(
        newFileName: String,
        newParentItemIdentifier: NSFileProviderItemIdentifier,
        newParentItemRemotePath: String,
        verifiedSourceETag: String? = nil,
        contentOptions: NSFileProviderModifyItemOptions? = nil,
        domain: NSFileProviderDomain? = nil,
        progress: Progress,
        dbManager: FilesDatabaseManager
    ) async -> (Item?, Error?) {
        let ocId = itemIdentifier.rawValue
        guard let current = dbManager.itemMetadata(ocId: ocId),
              !current.deleted,
              current.hasSameLocation(as: metadata),
              !current.isPendingConflictCopy,
              !current.requiresUploadListing
        else { return (nil, CocoaError(.fileWriteUnknown)) }
        if contentOptions != nil, current.awaitsUploadVerification, verifiedSourceETag == nil {
            return (nil, Self.uploadVerificationRetryError(progress: progress))
        }
        let oldRemotePath = metadata.serverUrl + "/" + filename
        let newRemotePath = newParentItemRemotePath + "/" + newFileName
        let registerTask: @Sendable (URLSessionTask) -> Void = { task in
            if let domain {
                NSFileProviderManager(for: domain)?.register(
                    task,
                    forItemWithIdentifier: self.itemIdentifier,
                    completionHandler: { _ in }
                )
            }
        }
        var sourceETag = etagForConditionalWrite(verifiedSourceETag)
        if sourceETag == nil, current.requiresSourceVerificationForMutation {
            sourceETag = await verifySourceETag(at: oldRemotePath, progress: progress, taskHandler: registerTask).etag
            guard sourceETag != nil else {
                signalUploadReconciliation(for: domain)
                return (nil, Self.uploadVerificationRetryError(progress: progress))
            }
        }
        if let contentOptions,
           metadata.uploadRecovery?.conflictNeedsRefresh != nil,
           sourceETag != etagForConditionalWrite(metadata.etag)
        {
            return (nil, uploadConflictError(domain: domain, nativeFailOnConflict: Self.usesNativeConflictHandling(contentOptions)))
        }
        let (_, _, moveError) = await remoteInterface.move(
            remotePathSource: oldRemotePath,
            remotePathDestination: newRemotePath,
            overwrite: false,
            account: account,
            options: .init(customHeader: sourceETag.map { ["If-Match": "\"\($0)\""] }),
            taskHandler: registerTask
        )

        let newMetadata: SendableItemMetadata
        if moveError.isPreconditionFailedError {
            logger.info(
                "Checking the move after the server reported a precondition failure.",
                [.item: itemIdentifier, .url: newRemotePath, .error: moveError]
            )
            let recovery = await NetworkOperationCancellation(log: logger.log).run(progress: progress) { cancellation -> Result<SendableItemMetadata, Error> in
                do {
                    return try await .success(self.recoverMove(
                        from: oldRemotePath,
                        to: newRemotePath,
                        newFileName: newFileName,
                        newParentItemRemotePath: newParentItemRemotePath,
                        registerTask: registerTask,
                        cancellation: cancellation,
                        dbManager: dbManager
                    ))
                } catch {
                    return .failure(error)
                }
            }

            switch recovery {
                case let .success(recoveredMetadata):
                    logger.info("Reconciled the completed move.", [.item: itemIdentifier, .url: newRemotePath])
                    newMetadata = recoveredMetadata
                case let .failure(error):
                    if sourceETag != nil {
                        signalUploadReconciliation(for: domain)
                        if (error as? NSFileProviderError)?.code == .cannotSynchronize {
                            return (nil, Self.uploadVerificationRetryError(progress: progress))
                        }
                    }
                    return (nil, error)
            }
        } else {
            guard moveError == .success else {
                if sourceETag != nil, moveError.isNotFoundError {
                    signalUploadReconciliation(for: domain)
                    return (nil, Self.uploadVerificationRetryError(progress: progress))
                }
                logger.error(
                    "Could not move the item.",
                    [.item: itemIdentifier, .url: newRemotePath, .error: moveError]
                )
                return await (nil, moveError.fileProviderError(
                    handlingCollisionAgainstItemInRemotePath: newRemotePath,
                    dbManager: dbManager,
                    remoteInterface: remoteInterface,
                    log: logger.log
                ))
            }

            if contentType.conforms(to: .directory) {
                _ = dbManager.renameDirectoryAndPropagateToChildren(
                    ocId: ocId,
                    newServerUrl: newParentItemRemotePath,
                    newFileName: newFileName
                )
            } else {
                dbManager.renameItemMetadata(
                    ocId: ocId,
                    newServerUrl: newParentItemRemotePath,
                    newFileName: newFileName
                )
            }

            guard let storedMetadata = dbManager.itemMetadata(ocId: ocId) else {
                logger.error("Could not acquire the moved item's metadata.", [.item: itemIdentifier])
                return (
                    nil,
                    NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier)
                )
            }
            newMetadata = storedMetadata
        }

        signalUploadReconciliation(for: domain)
        let displayFileActions = await Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: newMetadata.contentType)

        let modifiedItem = await Item(
            metadata: newMetadata,
            parentItemIdentifier: newParentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: remoteInterface.supportsTrash(account: account),
            log: logger.log
        )
        return (modifiedItem, nil)
    }

    /// Check that the path still identifies this item before writing to it.
    ///
    /// - Parameters:
    ///   - path: Server path to verify.
    ///   - isDirectory: Whether the item is a directory. SabreDAV only honors If-Match on files.
    ///   - progress: Progress whose cancellation stops the lookup.
    ///   - taskHandler: Callback for the lookup's network task.
    /// - Returns: Success with a strong ETag for a file or no ETag for a directory. A lookup error or stale read prevents the write.
    internal func verifySourceETag(
        at path: String,
        isDirectory: Bool = false,
        progress: Progress = Progress(),
        taskHandler: @escaping @Sendable (URLSessionTask) -> Void
    ) async -> (etag: String?, error: NKError) {
        await NetworkOperationCancellation(log: logger.log).run(progress: progress) { [self] cancellation in
            let source = await readSourceFile(at: path, cancellation: cancellation, taskHandler: taskHandler)
            guard source.error == .success else { return (nil, source.error) }
            guard let file = source.file,
                  file.ocId.utf8.elementsEqual(itemIdentifier.rawValue.utf8),
                  file.directory == isDirectory
            else { return (nil, .staleRemoteRead) }
            if isDirectory {
                return (nil, .success)
            }
            guard let etag = etagForConditionalWrite(file.etag) else { return (nil, .staleRemoteRead) }
            return (etag, .success)
        }
    }

    /// Request fresh DAV metadata for one path. Accept a server-normalized path only when it matches the account and requested path.
    ///
    /// - Parameters:
    ///   - path: Server path of the entry to read.
    ///   - cancellation: Cancellation scope that owns the lookup.
    ///   - taskHandler: Callback for the lookup's network task.
    /// - Returns: The matching DAV entry, the raw properties for upload recovery, and the request result.
    internal func readSourceFile(
        at path: String,
        cancellation: NetworkOperationCancellation,
        taskHandler: @escaping @Sendable (URLSessionTask) -> Void
    ) async -> (file: NKFile?, responseBody: Data?, error: NKError) {
        let (_, files, response, error) = await remoteInterface.enumerate(
            remotePath: path,
            depth: .target,
            showHiddenFiles: true,
            includeHiddenFiles: [],
            requestBody: nil,
            account: account,
            options: .init(customHeader: ["Cache-Control": "no-cache"]),
            taskHandler: { task in
                cancellation.register(task: task)
                taskHandler(task)
            }
        )
        guard !cancellation.isCancelled else { return (nil, nil, .cancelled) }
        guard error == .success,
              files.count == 1,
              let file = files.first,
              !file.ocId.isEmpty
        else { return (nil, nil, error) }
        if !file.fullUrlMatches(path) {
            let metadata = file.toItemMetadata()
            let forms = account.davResponseForms(of: path, sourceMetadata: metadata)
            guard forms.contains(metadata.remotePath()) else { return (nil, nil, error) }
        }
        return (file, response?.data, .success)
    }

    /// Whether nothing is at the item's path on the server and a search finds no file with its file ID in the account.
    private func serverFileIsGone(progress: Progress) async -> Bool {
        await NetworkOperationCancellation(log: logger.log).run(progress: progress) { [self] cancellation in
            let source = await readSourceFile(at: metadata.remotePath(), cancellation: cancellation, taskHandler: { _ in })
            guard source.error.isNotFoundError else { return false }
            return await searchConfirmsDeletion(cancellation: cancellation)
        }
    }

    private func searchConfirmsDeletion(cancellation: NetworkOperationCancellation) async -> Bool {
        guard let fileId = await serverFileId(cancellation: cancellation) else { return false }
        let (_, file, responseData, error) = await remoteInterface.getFileFromFileIdAsync(
            fileId: fileId,
            link: nil,
            account: account.ncKitAccount,
            options: .init(),
            taskHandler: { cancellation.register(task: $0) }
        )
        guard !cancellation.isCancelled, error == .success, responseData?.response?.statusCode == 207 else {
            logger.info("Could not search the server for the file of a pending edit.", [.item: itemIdentifier, .error: error])
            return false
        }
        guard file == nil else { return false }
        // NextcloudKit reads a success reply which is no multistatus, such as a proxy's page or a truncated body, as a search without results.
        guard Self.isEmptyMultistatus(responseData?.data) else {
            logger.error("Could not read the reply to the search for the file of a pending edit.", [.item: itemIdentifier])
            return false
        }
        return true
    }

    /// A search only confirms deletion when the multistatus is empty.
    private static func isEmptyMultistatus(_ body: Data?) -> Bool {
        let dav = "DAV:"
        guard let body,
              let root = try? XMLDocument(data: body, options: [.nodeLoadExternalEntitiesNever]).rootElement(),
              root.localName == "multistatus",
              root.uri == dav
        else { return false }
        return (root.children ?? []).allSatisfy { child in
            if child.kind == .comment { return true }
            return child.kind == .text && child.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
        }
    }

    /// The item's file ID on the server.
    /// A file created on this Mac has none stored until a listing refreshes it. Its item ID is the zero-padded file ID followed by the server's instance ID, which can begin with digits, so the parent folder's IDs tell where the file ID ends.
    private func serverFileId(cancellation: NetworkOperationCancellation) async -> String? {
        guard metadata.fileId.isEmpty else { return metadata.fileId }
        guard let parent = await readSourceFile(at: metadata.serverUrl, cancellation: cancellation, taskHandler: { _ in }).file,
              let parentFileId = Int(parent.fileId)
        else { return nil }
        let paddedParentFileId = String(format: "%08ld", parentFileId)
        guard parent.ocId.hasPrefix(paddedParentFileId) else { return nil }
        let instanceId = parent.ocId.dropFirst(paddedParentFileId.count)
        guard !instanceId.isEmpty,
              metadata.ocId.hasSuffix(instanceId),
              let fileId = Int(metadata.ocId.dropLast(instanceId.count))
        else { return nil }
        return String(fileId)
    }

    private func recoverMove(
        from sourcePath: String,
        to destinationPath: String,
        newFileName: String,
        newParentItemRemotePath: String,
        registerTask: @Sendable @escaping (URLSessionTask) -> Void,
        cancellation: NetworkOperationCancellation,
        dbManager: FilesDatabaseManager
    ) async throws -> SendableItemMetadata {
        func identifier(at remotePath: String) async throws -> String? {
            try cancellation.checkCancellation()
            let (_, files, _, error) = await remoteInterface.enumerate(
                remotePath: remotePath,
                depth: .target,
                showHiddenFiles: true,
                includeHiddenFiles: [],
                requestBody: nil,
                account: account,
                options: .init(),
                taskHandler: { task in
                    cancellation.register(task: task)
                    registerTask(task)
                }
            )
            try cancellation.checkCancellation()
            if error.isCancelledError {
                throw CocoaError(.userCancelled)
            }
            if error.isNotFoundError {
                return nil
            }
            guard error == .success else {
                logger.error("Could not look up the move path.", [.item: itemIdentifier, .url: remotePath, .error: error])
                // A failed PROPFIND provides no evidence of a filename collision.
                if let lookupError = error.fileProviderError, [.serverUnreachable, .notAuthenticated].contains(lookupError.code) {
                    throw lookupError
                }
                throw NSFileProviderError(.cannotSynchronize)
            }
            guard files.count == 1,
                  let file = files.first,
                  file.fullUrlMatches(remotePath)
            else {
                logger.error("The move path lookup did not return exactly the requested item.", [.item: itemIdentifier, .url: remotePath])
                throw NSFileProviderError(.cannotSynchronize)
            }

            let ocId = file.ocId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ocId.isEmpty else {
                logger.error("The move path lookup returned an empty item identifier.", [.item: itemIdentifier, .url: remotePath])
                throw NSFileProviderError(.cannotSynchronize)
            }
            return ocId
        }

        guard let destinationId = try await identifier(at: destinationPath) else {
            logger.error("The move destination was missing during recovery.", [.item: itemIdentifier, .url: destinationPath])
            throw NSFileProviderError(.cannotSynchronize)
        }
        let sourceId = try await identifier(at: sourcePath)
        let ocId = itemIdentifier.rawValue

        if sourceId == ocId, destinationId != ocId {
            logger.info("Confirmed the move destination is occupied by another item.", [.item: itemIdentifier, .url: destinationPath])
            throw NSFileProviderError(.filenameCollision)
        }
        // A shared item can have the same identifier at both locations.
        guard destinationId == ocId, sourceId != ocId else {
            logger.error("The server paths did not confirm a completed move.", [.item: itemIdentifier, .url: destinationPath])
            throw NSFileProviderError(.cannotSynchronize)
        }

        do {
            return try await dbManager.reconcileCompletedMove(
                ocId: ocId,
                sourcePath: sourcePath,
                newServerUrl: newParentItemRemotePath,
                newFileName: newFileName,
                isCancelled: { cancellation.isCancelled }
            )
        } catch is CancellationError {
            throw CocoaError(.userCancelled)
        } catch {
            logger.error("Could not reconcile the completed move.", [.item: itemIdentifier, .url: destinationPath, .error: error])
            throw NSFileProviderError(.cannotSynchronize)
        }
    }

    /// File Provider retries this error while the accepted upload still awaits verification.
    private static func uploadVerificationRetryError(progress: Progress) -> CocoaError {
        CocoaError(progress.isCancelled || Task.isCancelled ? .userCancelled : .fileWriteUnknown)
    }

    /// Ask File Provider to enumerate working-set changes so a later retry can use fresh metadata.
    internal func signalUploadReconciliation(for domain: NSFileProviderDomain?) {
        if let domain, let manager = NSFileProviderManager(for: domain) {
            Task {
                try? await manager.signalEnumerator(for: .workingSet)
            }
        }
    }

    private static func uploadDigest(at url: URL, isCancelled: () -> Bool) throws -> UploadContents {
        let (digest, size) = try CreateUploadChecksum.digest(forFileAt: url) {
            if isCancelled() {
                throw CancellationError()
            }
        }
        return (digest.base64EncodedString(), size)
    }

    private static func uploadDestination(_ item: NSFileProviderItem) -> String {
        "\(item.parentItemIdentifier.rawValue)\0\(item.filename)"
    }

    /// Verify the base before a new MOVE or PUT. Only an ordinary edit can become a version conflict.
    private func verifiedUploadVersion(
        for pending: SendableItemMetadata,
        at remotePath: String,
        local: UploadContents,
        modificationDate: Date?,
        options: NSFileProviderModifyItemOptions,
        progress: Progress,
        domain: NSFileProviderDomain?,
        dbManager: FilesDatabaseManager,
        taskHandler: @escaping @Sendable (URLSessionTask) -> Void
    ) async throws -> (etag: String, digest: String?) {
        let recovery = pending.uploadRecovery
        let copy = recovery?.conflictCopyReceipt
        let expectedOcId = copy?.ocId ?? pending.ocId
        let result = await NetworkOperationCancellation(log: logger.log).run(progress: progress) { [self] cancellation -> UploadVerification in
            guard !cancellation.isCancelled else { return .unavailable }
            let source = await readSourceFile(at: remotePath, cancellation: cancellation, taskHandler: taskHandler)
            if source.error.isNotFoundError {
                // Only an uncertain write has a base ETag. A confirmed upload may have been deleted afterwards.
                if recovery?.editReceipt?.baseETag != nil, await searchConfirmsDeletion(cancellation: cancellation) {
                    _ = dbManager.keepPendingUploadAsNewFileWhileModifying(pending)
                }
                return .relocated
            }
            guard let file = source.file else { return .unavailable }
            guard !file.directory, file.ocId == expectedOcId else { return .relocated }
            guard let etag = etagForConditionalWrite(file.etag) else { return .unavailable }
            let edit = recovery?.editReceipt
            let unchangedBase = edit?.baseETag?.utf8.elementsEqual(etag.utf8) == true
            if let edit, let listed = CreateUploadChecksum.listed(metadata: file.toItemMetadata(), responseBody: source.responseBody) {
                if listed.checksums.isEmpty {
                    // An unchanged base may already have the unsent edit's size and timestamp.
                    if !unchangedBase,
                       edit.digest == local.digest,
                       listed.matchesMetadata(size: local.size, modifiedAt: modificationDate, savedDate: pending.date)
                    {
                        return .version(etag: etag, digest: local.digest)
                    }
                } else if edit.digest != local.digest, listed.contains(digest: edit.digest) {
                    return .version(etag: etag, digest: nil)
                } else if file.size == local.size, listed.contains(digest: local.digest) {
                    return .version(etag: etag, digest: local.digest)
                }
            }
            // A missing completion record can hide a successful write of identical bytes.
            if unchangedBase, !pending.isUpload || file.size != local.size {
                return .version(etag: etag, digest: nil)
            }

            let temporaryFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temporaryFile) }
            let ifMatch = "\"\(etag)\""
            let (_, response, downloadError) = await remoteInterface.downloadAsync(
                serverUrlFileName: remotePath,
                fileNameLocalPath: temporaryFile.path,
                account: account.ncKitAccount,
                options: .init(customHeader: ["If-Match": ifMatch, "Cache-Control": "no-cache"]),
                requestHandler: { cancellation.register(request: $0) },
                taskHandler: { task in
                    cancellation.register(task: task)
                    taskHandler(task)
                },
                progressHandler: { _ in }
            )
            // Compression can change the ETag header, so a complete 200 answer to If-Match alone confirms the version.
            let completeDownloadStatus = 200
            guard !cancellation.isCancelled,
                  downloadError == .success,
                  let httpResponse = response?.response,
                  httpResponse.statusCode == completeDownloadStatus,
                  httpResponse.value(forHTTPHeaderField: "Content-Range") == nil
            else { return .unavailable }

            do {
                let contents = try Self.uploadDigest(at: temporaryFile, isCancelled: { cancellation.isCancelled })
                guard contents.size == file.size else { return .unavailable }
                let needsRetry = unchangedBase && contents.digest != local.digest
                return .version(etag: etag, digest: needsRetry ? nil : contents.digest)
            } catch {
                logger.error("Could not compare uploaded contents.", [.error: error, .item: expectedOcId])
            }
            return .unavailable
        }
        guard !progress.isCancelled, !Task.isCancelled else {
            throw Self.uploadVerificationRetryError(progress: progress)
        }
        guard case let .version(etag, digest) = result else {
            if case .relocated = result {
                signalUploadReconciliation(for: domain)
            }
            throw Self.uploadVerificationRetryError(progress: progress)
        }
        if digest == nil || digest == local.digest || digest == copy?.digest || digest == copy?.attemptedDigest {
            return (etag, digest)
        }
        guard !pending.isPendingConflictCopy,
              dbManager.recordUploadFailure(
                  pending,
                  errorDescription: NSFileProviderError(.cannotSynchronize).localizedDescription,
                  staleLockToken: pending.lockToken,
                  serverVersionConflict: true,
                  verifiedRemotePath: remotePath,
                  recovery: .conflict(needsRefresh: true)
              ) != nil
        else { throw Self.uploadVerificationRetryError(progress: progress) }
        throw uploadConflictError(domain: domain, nativeFailOnConflict: Self.usesNativeConflictHandling(options))
    }

    private func uploadConflictError(domain: NSFileProviderDomain?, nativeFailOnConflict: Bool) -> Error {
        signalUploadReconciliation(for: domain)

        if nativeFailOnConflict, #available(macOS 26.0, *) {
            return NSFileProviderError(.localVersionConflictingWithServer)
        }

        return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError, userInfo: [
            NSLocalizedDescriptionKey: "Upload rejected: the file changed on the server since it was last synced."
        ])
    }

    /// Ask File Provider to retry while a listing is pending or report a conflict when the edit's base version cannot be used.
    private func uploadReconciliationError(
        _ error: FilesDatabaseManager.UploadReconciliationError,
        options: NSFileProviderModifyItemOptions,
        domain: NSFileProviderDomain?,
        progress: Progress
    ) -> Error {
        if error == .awaitingListing {
            signalUploadReconciliation(for: domain)
            return Self.uploadVerificationRetryError(progress: progress)
        }
        return uploadConflictError(domain: domain, nativeFailOnConflict: Self.usesNativeConflictHandling(options))
    }

    private static func usesNativeConflictHandling(_ options: NSFileProviderModifyItemOptions) -> Bool {
        if #available(macOS 26.0, *) {
            return options.contains(.failOnConflict)
        }
        return false
    }

    /// After a version conflict, require File Provider to supply the content version from refreshed metadata.
    private static func hasRefreshedUploadBase(_ version: NSFileProviderItemVersion, metadata: SendableItemMetadata) -> Bool {
        guard let needsRefresh = metadata.uploadRecovery?.conflictNeedsRefresh else { return true }
        guard !needsRefresh,
              version.contentVersion != NSFileProviderItemVersion.beforeFirstSyncComponent,
              let etag = etagForConditionalWrite(metadata.etag)
        else { return false }
        return version.contentVersion == Data((metadata.fileProviderContentVersion ?? etag).utf8)
    }

    /// Use a conditional write for a local edit. A pending conflict copy starts with a create-only write, and a retry verifies any saved receipt before proceeding.
    ///
    /// - Parameters:
    ///   - newContents: File Provider URL containing the local edit.
    ///   - verifiedMoveContents: Digest and size of the same local edit if already read before a move.
    ///   - itemTarget: Item whose timestamps should be applied to the upload.
    ///   - remotePath: Server path at which the edit should be applied.
    ///   - baseVersion: Version File Provider used as the base for the edit.
    ///   - fallbackVersion: Stored content version or ETag used when the base content version is empty.
    ///   - options: File Provider options for handling version conflicts.
    ///   - forcedChunkSize: Optional override of the chunk size and upload threshold.
    ///   - domain: Domain used to register tasks, report quota errors and signal reconciliation, if available.
    ///   - progress: Progress for the upload and its cancellation.
    ///   - dbManager: Metadata database that owns the upload session.
    ///   - appProxy: Optional app connection for reporting quota errors.
    /// - Returns: The updated item when the upload is accepted, or an error when it fails or needs verification.
    private func modifyContents(
        contents newContents: URL?,
        verifiedMoveContents: UploadContents? = nil,
        itemTarget: NSFileProviderItem,
        remotePath: String,
        baseVersion: NSFileProviderItemVersion,
        fallbackVersion: String,
        options: NSFileProviderModifyItemOptions,
        forcedChunkSize: Int?,
        domain: NSFileProviderDomain?,
        progress: Progress,
        dbManager: FilesDatabaseManager,
        appProxy: (any AppProtocol)? = nil
    ) async -> (Item?, Error?) {
        let ocId = itemIdentifier.rawValue
        let newCreationDate = itemTarget.creationDate ?? creationDate
        let newContentModificationDate = itemTarget.contentModificationDate ?? contentModificationDate

        guard let newContents else {
            logger.error("Cannot upload modified content because a nil URL was provided.", [.item: itemIdentifier])
            return (nil, NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier))
        }

        let nativeFailOnConflict = Self.usesNativeConflictHandling(options)
        let hasUnknownBase = baseVersion.contentVersion == NSFileProviderItemVersion.beforeFirstSyncComponent
        let requiresSourceVerification = dbManager.itemMetadata(ocId: ocId)?.requiresSourceVerificationForMutation == true
        var metadata: SendableItemMetadata
        do {
            guard let started = try dbManager.beginContentUpload(
                ocId: ocId,
                destinationURL: remotePath,
                baseVersion: baseVersion.contentVersion,
                allowsFirstSyncUpload: !nativeFailOnConflict
            ) else { return (nil, NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier)) }
            metadata = started
        } catch let error as FilesDatabaseManager.UploadReconciliationError {
            return (nil, uploadReconciliationError(error, options: options, domain: domain, progress: progress))
        } catch {
            logger.error("Could not start content upload.", [.item: itemIdentifier, .error: error])
            return (nil, NSFileProviderError(.cannotSynchronize))
        }

        let isConflictCopy = metadata.isPendingConflictCopy
        let existingCopyReceipt = isConflictCopy ? metadata.uploadRecovery?.conflictCopyReceipt : nil
        var acceptedCopyOcId = existingCopyReceipt?.ocId
        if metadata.requiresExplicitConflictCopyRecovery || dbManager.conflictCopyWasPublishedAtAnotherPath(metadata) {
            if !progress.isCancelled, !Task.isCancelled {
                return (nil, Self.unconfirmedConflictCopyUploadError)
            }
            return (nil, Self.uploadVerificationRetryError(progress: progress))
        }
        if let existingCopyReceipt, existingCopyReceipt.ocId == nil || existingCopyReceipt.digest == nil {
            return (nil, Self.uploadVerificationRetryError(progress: progress))
        }

        var headers: [String: String] = if isConflictCopy {
            ["If-None-Match": "*"]
        } else {
            contentUploadOptions(
                to: remotePath,
                lockToken: metadata.lockToken,
                baseVersion: hasUnknownBase ? Data() : baseVersion.contentVersion,
                fallbackVersion: hasUnknownBase ? "" : fallbackVersion
            )?.customHeader ?? [:]
        }
        let baseMatch = headers.removeValue(forKey: "If-Match")
        var ifMatch = if metadata.uploadRecovery?.conflictNeedsRefresh != nil {
            etagForConditionalWrite(metadata.etag)
        } else {
            etagForConditionalWrite(baseMatch)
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

        let verificationError = NSFileProviderError(.cannotSynchronize)
        var verifiedVersion: (etag: String, size: Int64)?
        let local: UploadContents?
        do {
            if isConflictCopy, existingCopyReceipt == nil {
                local = nil
            } else {
                local = try verifiedMoveContents ?? Self.uploadDigest(at: newContents, isCancelled: { Task.isCancelled || progress.isCancelled })
            }
        } catch {
            if !metadata.awaitsUploadVerification {
                dbManager.recordUploadFailure(
                    metadata,
                    errorDescription: error.localizedDescription,
                    staleLockToken: nil,
                    recovery: metadata.uploadRecovery
                )
            }
            return (nil, Self.uploadVerificationRetryError(progress: progress))
        }

        if metadata.awaitsUploadVerification, let local {
            do {
                let version = try await verifiedUploadVersion(
                    for: metadata,
                    at: remotePath,
                    local: local,
                    modificationDate: itemTarget.contentModificationDate ?? nil,
                    options: options,
                    progress: progress,
                    domain: domain,
                    dbManager: dbManager,
                    taskHandler: registerTask
                )
                if version.digest == local.digest {
                    verifiedVersion = (version.etag, local.size)
                } else {
                    if isConflictCopy {
                        guard let digest = version.digest,
                              let session = metadata.session,
                              let started = try dbManager.beginContentUpload(
                                  ocId: ocId,
                                  destinationURL: remotePath,
                                  baseVersion: baseVersion.contentVersion,
                                  replacingVerificationSession: session,
                                  conflictCopyAttempt: (digest, local.digest)
                              )
                        else { return (nil, Self.uploadVerificationRetryError(progress: progress)) }
                        metadata = started
                        headers.removeValue(forKey: "If-None-Match")
                    }
                    ifMatch = version.etag
                }
            } catch let error as FilesDatabaseManager.UploadReconciliationError {
                return (nil, uploadReconciliationError(error, options: options, domain: domain, progress: progress))
            } catch {
                return (nil, error)
            }
        }

        let needsFirstSyncVersion = hasUnknownBase && metadata.uploadRecovery == nil
        if !isConflictCopy, !metadata.awaitsUploadVerification, needsFirstSyncVersion || requiresSourceVerification {
            guard let sourceVersion = await verifySourceETag(at: remotePath, progress: progress, taskHandler: registerTask).etag else {
                dbManager.recordUploadFailure(
                    metadata,
                    errorDescription: verificationError.localizedDescription,
                    staleLockToken: nil,
                    awaitingReconciliation: true
                )
                return (nil, uploadReconciliationError(.awaitingListing, options: options, domain: domain, progress: progress))
            }
            if ifMatch == nil, headers.isEmpty || requiresSourceVerification {
                ifMatch = sourceVersion
            }
        }

        if verifiedVersion == nil, headers.isEmpty, ifMatch == nil {
            dbManager.recordUploadFailure(
                metadata,
                errorDescription: verificationError.localizedDescription,
                staleLockToken: nil,
                awaitingReconciliation: true,
                recovery: metadata.uploadRecovery
            )
            return (nil, uploadReconciliationError(.awaitingListing, options: options, domain: domain, progress: progress))
        }
        let uploadOptions = NKRequestOptions(customHeader: headers, queue: .global(qos: .utility))
        let priorRecovery = metadata.uploadRecovery
        func editReceipt(retryETag: String? = nil) -> UploadRecovery? {
            guard !isConflictCopy, let local else { return nil }
            return .editVerification(digest: local.digest, destination: Self.uploadDestination(self), baseETag: retryETag)
        }
        // A token-only write has no If-Match. The lock response can still identify the unchanged version.
        let pendingEdit = editReceipt(retryETag: ifMatch ?? etagForConditionalWrite(metadata.etag))
        let destinationSession = OSAllocatedUnfairLock(initialState: String?.none)
        let response = verifiedVersion != nil ? nil : await upload(
            fileLocatedAt: newContents.path,
            toRemotePath: remotePath,
            sourceMetadata: metadata,
            usingRemoteInterface: remoteInterface,
            withAccount: account,
            inChunksSized: forcedChunkSize,
            forItemWithIdentifier: ocId,
            dbManager: dbManager,
            progress: progress,
            creationDate: newCreationDate,
            modificationDate: newContentModificationDate,
            options: uploadOptions,
            destinationEtag: ifMatch,
            editChecksum: isConflictCopy ? nil : local.flatMap { CreateUploadChecksum.header(forBase64Digest: $0.digest) },
            log: logger.log,
            taskHandler: registerTask,
            progressHandler: { $0.copyCurrentStateToProgress(progress) },
            destinationWriteStartHandler: { [metadata, parentItemIdentifier] in
                // A listing can replace the parent while the chunks are in flight.
                if isConflictCopy, dbManager.parentItemIdentifierFromMetadata(metadata) != parentItemIdentifier {
                    throw NKError.staleRemoteRead
                }
                let session = try dbManager.markUploadDestinationStarted(metadata, at: remotePath, editReceipt: pendingEdit)
                destinationSession.withLock { $0 = session }
            }
        )
        let startedSession = destinationSession.withLock { $0 }
        if let startedSession {
            metadata.session = startedSession
        }

        if let error = response?.failure?.underlyingError {
            logger.error(
                """
                Could not upload item \(ocId)
                with filename: \(filename),
                received error: \(error.errorCode),
                \(error.errorDescription)
                """
            )

            let pendingRecovery = priorRecovery?.isConflictCopyStaging == true ? nil : priorRecovery
            let shouldClearLockToken = error.isPreconditionFailedError || error.isLockedError || error.isNotFoundError
            let needsVersionCheck = !isConflictCopy && error.isPreconditionFailedError && pendingRecovery != nil
            let awaitsListing = pendingRecovery == nil
                && (error.isPreconditionFailedError || error == .errorChunkCreateFolder)
            var serverVersionConflict = false
            var verifiedRemotePath: String?
            // A stale lock or a relocated file can also fail the write condition.
            if needsVersionCheck,
               let ifMatch,
               let current = await verifySourceETag(at: remotePath, progress: progress, taskHandler: registerTask).etag
            {
                serverVersionConflict = !current.utf8.elementsEqual(ifMatch.utf8)
                verifiedRemotePath = remotePath
            }
            // A server or gateway can fail after the destination write commits.
            let destinationWriteUnconfirmed = startedSession != nil && error.isAmbiguousCreateResponse
            let uploadReceiptUnavailable = error == .errorChunkMoveFile || destinationWriteUnconfirmed
            let needsExplicitCopyRecovery = isConflictCopy && pendingRecovery == nil && uploadReceiptUnavailable
            let supersedingWriteRejected = error.isPreconditionFailedError
                || (startedSession == nil && !uploadReceiptUnavailable)
            let recovery: UploadRecovery? = if serverVersionConflict {
                .conflict(needsRefresh: true)
            } else if let pendingEdit, destinationWriteUnconfirmed {
                // A failed readback follows a successful MOVE. Only an uncertain write may need resending.
                error == .errorChunkMoveFile ? editReceipt() : pendingEdit
            } else if needsExplicitCopyRecovery {
                .conflictCopyVerification(digest: nil, ocId: nil)
            } else if let receipt = pendingRecovery?.conflictCopyReceipt,
                      receipt.attemptedDigest != nil,
                      supersedingWriteRejected
            {
                .conflictCopyVerification(digest: receipt.digest, ocId: receipt.ocId)
            } else {
                pendingRecovery
            }
            let recordedFailure = dbManager.recordUploadFailure(
                metadata,
                errorDescription: error.errorDescription,
                staleLockToken: shouldClearLockToken ? metadata.lockToken : nil,
                serverVersionConflict: serverVersionConflict,
                verifiedRemotePath: verifiedRemotePath,
                awaitingReconciliation: awaitsListing,
                recovery: recovery
            ) != nil
            if verifiedRemotePath != nil, !recordedFailure {
                signalUploadReconciliation(for: domain)
                return (nil, Self.uploadVerificationRetryError(progress: progress))
            }

            if awaitsListing {
                return (nil, uploadReconciliationError(.awaitingListing, options: options, domain: domain, progress: progress))
            }
            if recordedFailure,
               needsExplicitCopyRecovery,
               error.errorCode != NSURLErrorCancelled,
               !progress.isCancelled,
               !Task.isCancelled
            {
                signalUploadReconciliation(for: domain)
                return (nil, Self.unconfirmedConflictCopyUploadError)
            }

            // Enumeration can now publish the conflicting server version.
            if serverVersionConflict {
                logger.error("Upload rejected: server version changed since last sync (If-Match precondition failed).", [.item: itemIdentifier, .name: filename])
                return (nil, uploadConflictError(domain: domain, nativeFailOnConflict: nativeFailOnConflict))
            }

            if error.isPreconditionFailedError || error.isLockedError || error == .errorChunkCreateFolder {
                logger.info("Upload failed with a lock or precondition error.", [.item: itemIdentifier])
                // Signal re-enumeration: if the parent was also renamed (causing the
                // precondition failure), the working set check will update the path
                // before the system retries.
                signalUploadReconciliation(for: domain)
                if pendingRecovery != nil {
                    return (nil, Self.uploadVerificationRetryError(progress: progress))
                }
            }

            // A missing path can mean the item moved. Refresh its location before retrying.
            if error.isNotFoundError {
                signalUploadReconciliation(for: domain)
                if pendingRecovery != nil {
                    return (nil, Self.uploadVerificationRetryError(progress: progress))
                }
                return (nil, NSFileProviderError(.cannotSynchronize))
            }

            // Surface the quota refusal in the main app's activity view (per-item entry +
            // per-folder summary with a "Retry all uploads" button), matching the parity
            // classic sync provides via `User::slotAddError(InsufficientRemoteStorage)` and
            // `User::slotAddErrorToGui`. See nextcloud/desktop#9598.
            if error.isGoingOverQuotaError {
                let relativePath = remotePath.replacingOccurrences(of: account.davFilesUrl, with: "")
                let fileBytes = (try? FileManager.default.attributesOfItem(atPath: newContents.path)[.size] as? Int64) ?? documentSize?.int64Value
                InsufficientQuotaReporter.reportItem(relativePath: relativePath, fileName: filename, fileBytes: fileBytes, availableBytes: nil, domainIdentifier: domain?.identifier, appProxy: appProxy, log: logger.log)
                await InsufficientQuotaReporter.reportSummary(domainIdentifier: domain?.identifier, appProxy: appProxy, log: logger.log)
            }

            return (nil, error.fileProviderError(handlingNoSuchItemErrorUsingItemIdentifier: itemIdentifier))
        }

        // Save any available server file ID and local checksum so a retry can verify the copy before writing again.
        func persistAcceptedConflictCopy() -> SendableItemMetadata? {
            let digest = local?.digest ?? (try? Self.uploadDigest(at: newContents, isCancelled: { false }).digest)
            return dbManager.recordUploadFailure(
                metadata,
                errorDescription: verificationError.localizedDescription,
                staleLockToken: nil,
                recovery: .conflictCopyVerification(digest: digest, ocId: acceptedCopyOcId)
            )
        }

        if isConflictCopy, let response {
            if let receivedOcId = response.ocId, !receivedOcId.isEmpty, receivedOcId != metadata.ocId {
                if let acceptedCopyOcId, acceptedCopyOcId != receivedOcId {
                    signalUploadReconciliation(for: domain)
                    return (nil, Self.uploadVerificationRetryError(progress: progress))
                }
                acceptedCopyOcId = receivedOcId
            }
        } else if !isConflictCopy,
                  let receivedOcId = response?.ocId,
                  !receivedOcId.isEmpty,
                  receivedOcId != metadata.ocId
        {
            logger.error("Completed upload response referred to a different file.", [.item: ocId])
            dbManager.recordUploadFailure(
                metadata,
                errorDescription: verificationError.localizedDescription,
                staleLockToken: metadata.lockToken,
                awaitingReconciliation: true,
                recovery: priorRecovery
            )
            return (nil, uploadReconciliationError(.awaitingListing, options: options, domain: domain, progress: progress))
        }

        guard let completedETag = verifiedVersion?.etag ?? etagForConditionalWrite(response?.etag) else {
            logger.error("The upload response did not include a usable ETag.", [.item: ocId])
            dbManager.recordUploadFailure(
                metadata,
                errorDescription: verificationError.localizedDescription,
                staleLockToken: nil,
                awaitingReconciliation: !isConflictCopy,
                recovery: isConflictCopy ? .conflictCopyVerification(digest: nil, ocId: acceptedCopyOcId) : editReceipt()
            )
            signalUploadReconciliation(for: domain)
            if isConflictCopy, !progress.isCancelled, !Task.isCancelled {
                return (nil, Self.unconfirmedConflictCopyUploadError)
            }
            return (nil, Self.uploadVerificationRetryError(progress: progress))
        }

        let completedSize = verifiedVersion?.size
            ?? response?.size
            ?? (try? newContents.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            ?? metadata.size

        // Re-arm the per-domain dedup so a future quota event can surface a fresh summary.
        await InsufficientQuotaReporter.clearSummaryDedup(domainIdentifier: domain?.identifier)

        if verifiedVersion != nil, progress.isCancelled || Task.isCancelled {
            return (nil, Self.uploadVerificationRetryError(progress: progress))
        }
        // Preserve the mtime File Provider supplied at local precision.
        let uploadedOcId = response == nil && isConflictCopy ? acceptedCopyOcId : response?.ocId
        guard let newMetadata = dbManager.recordSuccessfulUpload(
            metadata,
            remotePath: remotePath,
            uploadedOcId: uploadedOcId,
            verifiedRemotePath: verifiedVersion != nil ? remotePath : nil,
            etag: completedETag,
            modificationDate: newContentModificationDate ?? response?.date ?? metadata.date,
            size: completedSize
        ) else {
            guard isConflictCopy else { return (nil, verificationError) }
            if response != nil {
                _ = persistAcceptedConflictCopy()
            }
            signalUploadReconciliation(for: domain)
            return (nil, Self.uploadVerificationRetryError(progress: progress))
        }

        logger.info("Recorded the completed upload.", [.item: ocId, .name: filename])

        let displayFileActions = await Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: newMetadata.contentType)

        let currentParentItemIdentifier = newMetadata.serverUrl == metadata.serverUrl
            ? parentItemIdentifier
            : dbManager.parentItemIdentifierFromMetadata(newMetadata) ?? parentItemIdentifier
        let modifiedItem = await Item(
            metadata: newMetadata,
            parentItemIdentifier: currentParentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: remoteInterface.supportsTrash(account: account),
            log: logger.log
        )

        return (modifiedItem, nil)
    }

    /// Apply the fields File Provider changed. A retry of an unresolved edit uses the current server location for any location field File Provider did not change.
    ///
    /// - Parameters:
    ///   - itemTarget: Item with the requested properties.
    ///   - baseVersion: Version File Provider used as the base for the changes.
    ///   - changedFields: Fields File Provider asks to modify.
    ///   - newContents: URL of the replacement contents for a content edit.
    ///   - options: File Provider options for the modification.
    ///   - request: File Provider request forwarded to handlers for excluded files.
    ///   - ignoredFiles: Rules used to detect excluded paths, if supplied.
    ///   - domain: Domain used to register tasks, signal reconciliation and report sync issues, if available.
    ///   - forcedChunkSize: Optional override of the chunk size and upload threshold.
    ///   - progress: Progress for the modification and its cancellation.
    ///   - dbManager: Metadata database that owns the item and transfer state.
    ///   - appProxy: Optional app connection for reporting sync issues.
    ///   - exclusionMarkerWriter: Optional writer returning whether the exclusion marker was stored. Defaults to the metadata database.
    /// - Returns: The resulting item and any error. A local item may accompany an exclusion error.
    func modify(
        itemTarget: NSFileProviderItem,
        baseVersion: NSFileProviderItemVersion = NSFileProviderItemVersion(),
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        request: NSFileProviderRequest = NSFileProviderRequest(),
        ignoredFiles: IgnoredFilesMatcher? = nil,
        domain: NSFileProviderDomain? = nil,
        forcedChunkSize: Int? = nil,
        progress: Progress = .init(),
        dbManager: FilesDatabaseManager,
        appProxy: (any AppProtocol)? = nil,
        exclusionMarkerWriter: (@Sendable (String) -> Bool)? = nil
    ) async -> (Item?, Error?) {
        let changesRemoteItem = !changedFields.isDisjoint(with: [.contents, .filename, .parentItemIdentifier])
        if changesRemoteItem, !dbManager.beginItemModification(ocId: itemIdentifier.rawValue) {
            // File Provider retries this error without waiting for a domain signal.
            let cancelled = progress.isCancelled || Task.isCancelled
            return (nil, CocoaError(cancelled ? .userCancelled : .fileWriteUnknown))
        }
        defer {
            if changesRemoteItem {
                dbManager.endItemModification(ocId: itemIdentifier.rawValue)
            }
        }

        // For your own good: don't use "self" below here, it'll save you pain debugging when you do
        // refactors later on. Just use modifiedItem
        var modifiedItem = self

        // A retry can still request the original destination after another client has moved the file.
        var changedFields = changedFields
        if changedFields.contains(.contents),
           let receipt = modifiedItem.metadata.uploadRecovery?.editReceipt,
           receipt.destination == Self.uploadDestination(itemTarget),
           baseVersion.metadataVersion != modifiedItem.itemVersion.metadataVersion
        {
            changedFields.subtract([.filename, .parentItemIdentifier])
        }

        if changedFields.contains(.contents), !Self.hasRefreshedUploadBase(baseVersion, metadata: modifiedItem.metadata) {
            return (nil, uploadConflictError(domain: domain, nativeFailOnConflict: Self.usesNativeConflictHandling(options)))
        }

        // Bundle/package modifications never reach the server in this build (see Item.create).
        // We still see them on this code path for items that are already on disk locally — e.g.
        // a previously-synced bundle that the user just edited. Refuse the modification, route
        // through `modifyUnuploaded` (which returns `NSFileProviderError(.excludedFromSync)`),
        // and surface the situation in the activity view.
        // Tracked at https://github.com/nextcloud/desktop/issues/9827.
        // A package on the ignore list that keeps its name and folder is excluded here too, but without the warning, because a rename or move may take it off the list.

        let sourceRelativePath = account.filesRootRelativePath(for: modifiedItem.metadata.remotePath())
        let sourceIsExcluded = sourceRelativePath.map { ignoredFiles?.isExcluded($0) ?? false } ?? false

        if isBundleOrPackage {
            logger.info("Refusing to sync modification of bundle/package — feature not supported.", [.name: filename])

            let staysExcluded = sourceIsExcluded && changedFields.isDisjoint(with: [.filename, .parentItemIdentifier])

            if let domain, !staysExcluded {
                let relativePath = (metadata.serverUrl + "/" + metadata.fileName).replacingOccurrences(of: account.davFilesUrl, with: "")
                ItemExclusionReporter.report(relativePath: relativePath, fileName: filename, domainIdentifier: domain.identifier, appProxy: appProxy, log: logger.log)
            }

            guard let modifiedIgnored = await modifyUnuploaded(itemTarget: itemTarget, baseVersion: baseVersion, changedFields: changedFields, contents: newContents, options: options, request: request, ignoredFiles: ignoredFiles, domain: domain, forcedChunkSize: forcedChunkSize, progress: progress, dbManager: dbManager) else {
                logger.error("Unable to mark bundle as excluded.", [.name: filename])
                return (nil, NSFileProviderError(.cannotSynchronize))
            }

            guard exclusionMarkerWriter?(metadata.ocId) ?? dbManager.markItemAsExcludedFromSync(ocId: metadata.ocId) else {
                logger.error("Unable to persist bundle exclusion state.", [.item: itemIdentifier, .name: filename])
                return (nil, NSFileProviderError(.cannotSynchronize))
            }

            return (modifiedIgnored, NSFileProviderError(.excludedFromSync))
        }

        guard metadata.classFile != "lock", !isLockFileName(metadata.fileName) else {
            return await modifiedItem.modifyLockFile(
                itemTarget: itemTarget,
                baseVersion: baseVersion,
                changedFields: changedFields,
                contents: newContents,
                options: options,
                request: request,
                ignoredFiles: ignoredFiles,
                domain: domain,
                forcedChunkSize: forcedChunkSize,
                progress: progress,
                dbManager: dbManager
            )
        }

        if metadata.isPendingConflictCopy {
            guard itemTarget.itemIdentifier == itemIdentifier,
                  !sourceIsExcluded,
                  !metadata.isAtHoldingPath
            else { return (nil, CocoaError(.fileWriteUnknown)) }
            if changedFields == .lastUsedDate {
                return (self, nil)
            }
            guard changedFields.contains(.contents), let newContents
            else { return (nil, CocoaError(.fileWriteUnknown)) }
            return await modifyContents(
                contents: newContents,
                itemTarget: itemTarget,
                remotePath: metadata.remotePath(),
                baseVersion: baseVersion,
                fallbackVersion: metadata.fileProviderContentVersion ?? metadata.etag,
                options: options,
                forcedChunkSize: forcedChunkSize,
                domain: domain,
                progress: progress,
                dbManager: dbManager,
                appProxy: appProxy
            )
        }

        guard !sourceIsExcluded else {
            logger.info("File is in the ignore list. Any follow-up provider deletion will have no remote effect.", [.item: modifiedItem.itemIdentifier, .name: modifiedItem.filename])

            guard let modifiedIgnored = await modifyUnuploaded(
                itemTarget: itemTarget,
                baseVersion: baseVersion,
                changedFields: changedFields,
                contents: newContents,
                options: options,
                request: request,
                ignoredFiles: ignoredFiles,
                domain: domain,
                forcedChunkSize: forcedChunkSize,
                progress: progress,
                dbManager: dbManager
            ) else {
                logger.error("Unable to modify ignored file.", [.item: modifiedItem.itemIdentifier, .name: modifiedItem.filename])
                return (nil, NSFileProviderError(.cannotSynchronize))
            }

            return (modifiedIgnored, NSFileProviderError(.excludedFromSync))
        }

        guard !metadata.isAtHoldingPath || changedFields.isDisjoint(with: [.contents, .filename, .parentItemIdentifier]) else {
            logger.info("Not modifying an item whose folder waits to be placed again by a listing.", [.item: itemIdentifier, .name: filename])
            return (nil, NSFileProviderError(.cannotSynchronize))
        }

        guard itemTarget.itemIdentifier == modifiedItem.itemIdentifier else {
            logger.error("Could not modify item, different identifier to the item the modification was targeting (\(itemTarget.itemIdentifier.rawValue)).", [.item: modifiedItem])

            return (nil, NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier))
        }

        let nativeFailOnConflict = Self.usesNativeConflictHandling(options)
        let firstSyncUpload = changedFields.contains(.contents)
            && baseVersion.contentVersion == NSFileProviderItemVersion.beforeFirstSyncComponent
            && modifiedItem.metadata.uploadRecovery == nil

        // A listing cannot reconcile an edit whose server file is gone. As a conflict copy under its own name, the edit uploads as a new file on the next attempt.
        if changedFields.contains(.contents),
           modifiedItem.metadata.requiresUploadListing,
           await modifiedItem.serverFileIsGone(progress: progress),
           dbManager.keepPendingUploadAsNewFileWhileModifying(modifiedItem.metadata)
        {
            logger.info("Keeping the edit of a file the server no longer has as a new file.", [.item: modifiedItem.itemIdentifier, .name: modifiedItem.filename])
            modifiedItem.signalUploadReconciliation(for: domain)
            return (nil, Self.uploadVerificationRetryError(progress: progress))
        }

        if changedFields.contains(.contents),
           changedFields.contains(.filename)
           || changedFields.contains(.parentItemIdentifier)
           || modifiedItem.metadata.status == Status.uploadAwaitingReconciliation.rawValue
        {
            do {
                try dbManager.checkMoveBeforeContentUpload(
                    modifiedItem.metadata,
                    baseVersion: baseVersion.contentVersion,
                    allowsFirstSyncUpload: !nativeFailOnConflict
                )
            } catch let error as FilesDatabaseManager.UploadReconciliationError {
                return (nil, uploadReconciliationError(error, options: options, domain: domain, progress: progress))
            } catch {
                return (nil, NSFileProviderError(.cannotSynchronize))
            }
        }

        // A retry may still carry the item snapshot from before a server-side rename.
        let retryingFailedUpload = modifiedItem.metadata.uploadRecovery != nil
            || modifiedItem.metadata.status == Status.uploadError.rawValue
        let newParentItemIdentifier = retryingFailedUpload && !changedFields.contains(.parentItemIdentifier)
            ? modifiedItem.parentItemIdentifier : itemTarget.parentItemIdentifier
        let destinationFilename = retryingFailedUpload && !changedFields.contains(.filename)
            ? modifiedItem.filename : itemTarget.filename
        let isFolder = modifiedItem.contentType.conforms(to: .directory)
        // Bundles/packages were short-circuited at the top of this function, so anything that
        // makes it this far as a folder is a regular directory.

        if options.contains(.mayAlreadyExist) {
            // TODO: This needs to be properly handled with a check in the db
            logger.info("Modification for item may already exist.", [.item: modifiedItem])
        }

        var newParentItemRemoteUrl: String

        // The target parent should already be present in our database. The system will have synced
        // remote changes and then, upon user interaction, will try to modify the item.
        // That is, if the parent item has changed at all (it might not have)
        if newParentItemIdentifier == .rootContainer {
            newParentItemRemoteUrl = account.davFilesUrl
        } else if newParentItemIdentifier == .trashContainer {
            newParentItemRemoteUrl = account.trashUrl
        } else {
            guard let parentItemMetadata = dbManager.directoryMetadata(ocId: newParentItemIdentifier.rawValue) else {
                logger.error("Not modifying item, could not find metadata for target parentItemIdentifier \"\(newParentItemIdentifier.rawValue)\"!", [.item: modifiedItem])
                return (
                    nil,
                    NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier)
                )
            }

            guard !parentItemMetadata.isAtHoldingPath || !changedFields.contains(.parentItemIdentifier) else {
                logger.info("Not modifying an item whose target folder waits to be placed again by a listing.", [.item: modifiedItem.itemIdentifier, .name: itemTarget.filename])
                return (nil, NSFileProviderError(.cannotSynchronize))
            }

            newParentItemRemoteUrl = parentItemMetadata.serverUrl + "/" + parentItemMetadata.fileName
        }

        let newServerUrlFileName = newParentItemRemoteUrl + "/" + destinationFilename
        let destinationRelativePath = account.filesRootRelativePath(for: newServerUrlFileName)
        let destinationIsExcluded = destinationRelativePath.map { ignoredFiles?.isExcluded($0) ?? false } ?? false

        logger.debug("About to modify item.", [.item: modifiedItem])

        if destinationIsExcluded {
            logger.info("Destination is excluded from sync.", [.item: modifiedItem.itemIdentifier, .name: itemTarget.filename])

            guard let modifiedIgnored = await modifyUnuploaded(
                itemTarget: itemTarget,
                baseVersion: baseVersion,
                changedFields: changedFields,
                contents: newContents,
                options: options,
                request: request,
                ignoredFiles: ignoredFiles,
                domain: domain,
                forcedChunkSize: forcedChunkSize,
                progress: progress,
                dbManager: dbManager
            ) else {
                logger.error("Unable to modify item with an excluded destination.", [.item: modifiedItem.itemIdentifier, .name: itemTarget.filename])
                return (nil, NSFileProviderError(.cannotSynchronize))
            }

            // The provider will call deleteItem after receiving .excludedFromSync. Persist this
            // intent before deleting remotely so a successful remote delete cannot be followed by
            // an unrecognised local deletion if the database write fails.
            guard exclusionMarkerWriter?(modifiedItem.metadata.ocId) ?? dbManager.markItemAsExcludedFromSync(ocId: modifiedItem.metadata.ocId) else {
                logger.error("Unable to persist exclusion state for an excluded destination.", [.item: modifiedItem.itemIdentifier, .name: itemTarget.filename])
                return (nil, NSFileProviderError(.cannotSynchronize))
            }

            let hasRemoteCounterpart = modifiedItem.isUploaded || !modifiedItem.metadata.etag.isEmpty
            if hasRemoteCounterpart, !modifiedItem.metadata.isTrashed {
                switch await modifiedItem.deleteRemoteItem(progress: progress, domain: domain, dbManager: dbManager) {
                    case .success:
                        if let domain, let destinationRelativePath {
                            ItemExclusionReporter.report(
                                relativePath: destinationRelativePath,
                                fileName: itemTarget.filename,
                                reason: .excludedDestination,
                                domainIdentifier: domain.identifier,
                                appProxy: appProxy,
                                log: logger.log
                            )
                        }

                        return (modifiedIgnored, NSFileProviderError(.excludedFromSync))
                    case let .retryableFailure(error):
                        if !dbManager.removeExcludedFromSyncMarker(ocId: modifiedItem.metadata.ocId) {
                            logger.error("Unable to roll back exclusion state after remote deletion failed.", [.item: modifiedItem.itemIdentifier, .name: itemTarget.filename])
                        }

                        return (nil, error)
                    case .permanentFailure:
                        logger.error("Retaining exclusion state after a permanent remote deletion failure.", [.item: modifiedItem.itemIdentifier, .name: itemTarget.filename])
                        if let domain, let destinationRelativePath {
                            ItemExclusionReporter.report(
                                relativePath: destinationRelativePath,
                                fileName: itemTarget.filename,
                                reason: .remoteDeletionFailed,
                                domainIdentifier: domain.identifier,
                                appProxy: appProxy,
                                log: logger.log
                            )
                        }
                        return (modifiedIgnored, NSFileProviderError(.excludedFromSync))
                }
            }

            if let domain, let destinationRelativePath {
                ItemExclusionReporter.report(
                    relativePath: destinationRelativePath,
                    fileName: itemTarget.filename,
                    reason: .excludedDestination,
                    domainIdentifier: domain.identifier,
                    appProxy: appProxy,
                    log: logger.log
                )
            }

            return (modifiedIgnored, NSFileProviderError(.excludedFromSync))
        }

        // We are handling an item that is available locally but not on the server -- so create it
        // This can happen when a previously ignored file is no longer ignored
        if !modifiedItem.isUploaded, modifiedItem.isDownloaded, modifiedItem.metadata.etag == "" {
            return await modifiedItem.createUnuploaded(
                itemTarget: itemTarget,
                baseVersion: baseVersion,
                changedFields: changedFields,
                contents: newContents,
                options: options,
                request: request,
                ignoredFiles: ignoredFiles,
                domain: domain,
                forcedChunkSize: forcedChunkSize,
                progress: progress,
                dbManager: dbManager
            )
        }

        if firstSyncUpload, nativeFailOnConflict, !isFolder, newParentItemIdentifier != .trashContainer {
            return (nil, uploadConflictError(domain: domain, nativeFailOnConflict: true))
        }

        var verifiedMoveContents: UploadContents?
        if changedFields.contains(.parentItemIdentifier),
           newParentItemIdentifier == .trashContainer,
           modifiedItem.metadata.isTrashed
        {
            if changedFields.contains(.filename) {
                logger.error("Tried to modify filename of already trashed item. This is not supported.", [.item: modifiedItem])
            }

            logger.info("Tried to trash item that is in fact already trashed.", [.item: modifiedItem])

            return (modifiedItem, nil)
        } else if changedFields.contains(.parentItemIdentifier), newParentItemIdentifier == .trashContainer {
            let (_, capabilities, _, error) = await remoteInterface.currentCapabilities(account: account)

            guard let capabilities, error == .success else {
                logger.error("Could not acquire capabilities during item move to trash, won't proceed.", [.item: modifiedItem, .error: error])
                return (nil, error.fileProviderError)
            }

            guard capabilities.files?.undelete == true else {
                logger.error("Cannot delete item as server does not support trashing.", [.item: modifiedItem])
                return (nil, NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError))
            }

            // We can't just move files into the trash, we need to issue a deletion; let's handle it
            // Rename the item if necessary before doing the trashing procedures
            if changedFields.contains(.filename) {
                let currentParentItemRemotePath = modifiedItem.metadata.serverUrl
                let (renameModifiedItem, renameError) = await modifiedItem.moveWhileModifying(
                    newFileName: itemTarget.filename,
                    newParentItemIdentifier: modifiedItem.parentItemIdentifier,
                    newParentItemRemotePath: currentParentItemRemotePath,
                    domain: domain,
                    progress: progress,
                    dbManager: dbManager
                )

                guard renameError == nil, let renameModifiedItem else {
                    logger.error("Could not rename pre-trash item.", [.item: modifiedItem.itemIdentifier, .error: error])
                    return (nil, renameError)
                }

                modifiedItem = renameModifiedItem
            }

            let (trashedItem, trashingError) = await Self.trash(
                modifiedItem,
                account: account,
                dbManager: dbManager,
                domain: domain,
                progress: progress,
                log: logger.log
            )

            guard trashingError == nil else {
                return (modifiedItem, trashingError)
            }

            modifiedItem = trashedItem
        } else if changedFields.contains(.filename) || changedFields.contains(.parentItemIdentifier) {
            // Recover the item first
            if modifiedItem.parentItemIdentifier != newParentItemIdentifier,
               modifiedItem.parentItemIdentifier == .trashContainer,
               modifiedItem.metadata.isTrashed
            {
                let (restoredItem, restoreError) = await Self.restoreFromTrash(
                    modifiedItem,
                    account: account,
                    remoteInterface: remoteInterface,
                    dbManager: dbManager,
                    domain: domain,
                    log: logger.log
                )
                guard restoreError == nil else {
                    return (modifiedItem, restoreError)
                }
                modifiedItem = restoredItem
            }

            // Maybe during the untrashing the item's intended modifications were complete.
            // If not the case, or the item modification does not involve untrashing, move/rename.
            let renamesItem = changedFields.contains(.filename) && modifiedItem.filename != destinationFilename
            let movesItem = changedFields.contains(.parentItemIdentifier) && modifiedItem.parentItemIdentifier != newParentItemIdentifier
            if renamesItem || movesItem {
                var verifiedSourceETag: String?
                if changedFields.contains(.contents), modifiedItem.metadata.awaitsUploadVerification {
                    guard let newContents else { return (nil, Self.uploadVerificationRetryError(progress: progress)) }
                    do {
                        let local = try Self.uploadDigest(at: newContents, isCancelled: { Task.isCancelled || progress.isCancelled })
                        verifiedMoveContents = local
                        verifiedSourceETag = try await modifiedItem.verifiedUploadVersion(
                            for: modifiedItem.metadata,
                            at: modifiedItem.metadata.remotePath(),
                            local: local,
                            modificationDate: itemTarget.contentModificationDate ?? nil,
                            options: options,
                            progress: progress,
                            domain: domain,
                            dbManager: dbManager,
                            taskHandler: { _ in }
                        ).etag
                    } catch {
                        return (nil, error)
                    }
                } else if firstSyncUpload, !isFolder {
                    let sourcePath = modifiedItem.metadata.remotePath()
                    guard let etag = await modifiedItem.verifySourceETag(at: sourcePath, progress: progress, taskHandler: { _ in }).etag else {
                        modifiedItem.signalUploadReconciliation(for: domain)
                        return (nil, Self.uploadVerificationRetryError(progress: progress))
                    }
                    verifiedSourceETag = etag
                }
                let (renameModifiedItem, renameError) = await modifiedItem.moveWhileModifying(
                    newFileName: destinationFilename,
                    newParentItemIdentifier: newParentItemIdentifier,
                    newParentItemRemotePath: newParentItemRemoteUrl,
                    verifiedSourceETag: verifiedSourceETag,
                    contentOptions: changedFields.contains(.contents) ? options : nil,
                    domain: domain,
                    progress: progress,
                    dbManager: dbManager
                )

                guard renameError == nil, let renameModifiedItem else {
                    return (nil, renameError)
                }

                modifiedItem = renameModifiedItem
            }
        }

        guard !isFolder else {
            logger.debug("System requested modification for folder of something other than folder name. This is not supported.", [.item: modifiedItem])
            return (modifiedItem, nil)
        }

        guard newParentItemIdentifier != .trashContainer else {
            logger.debug("System requested modification of item in trash. This is not supported.", [.item: modifiedItem])
            return (modifiedItem, nil)
        }

        if changedFields.contains(.contents) {
            logger.debug("Item content modified.", [.item: modifiedItem])

            let (contentModifiedItem, contentError) = await modifiedItem.modifyContents(
                contents: newContents,
                verifiedMoveContents: verifiedMoveContents,
                itemTarget: itemTarget,
                remotePath: newServerUrlFileName,
                baseVersion: baseVersion,
                fallbackVersion: metadata.fileProviderContentVersion ?? metadata.etag,
                options: options,
                forcedChunkSize: forcedChunkSize,
                domain: domain,
                progress: progress,
                dbManager: dbManager,
                appProxy: appProxy
            )

            guard contentError == nil, let contentModifiedItem else {
                logger.error("Could not modify contents.", [.item: modifiedItem, .error: contentError])
                return (nil, contentError)
            }

            modifiedItem = contentModifiedItem
        }

        logger.debug("All modifications processed.", [.item: modifiedItem])
        return (modifiedItem, nil)
    }
}
