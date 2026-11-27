//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import CryptoKit
@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC
import NextcloudKit

public extension Item {
    private enum RemoteDeletionResult {
        case success
        case retryableServerFailure
        case retryableAuthenticationFailure
        case permanentFailure
    }

    private func deleteRemoteItem(
        domain: NSFileProviderDomain?,
        dbManager: FilesDatabaseManager
    ) async -> RemoteDeletionResult {
        let remotePath = metadata.remotePath()
        let chunkUploadOwnerIdentifiersToDiscard = chunkUploadItemIdentifiersToDiscard(dbManager: dbManager)
        let (_, _, error) = await remoteInterface.delete(
            remotePath: remotePath,
            account: account,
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

        guard error == .success || error.isNotFoundError else {
            logger.error("Could not delete the remote item for an excluded destination.", [.item: itemIdentifier, .url: remotePath, .error: error])

            if error == .urlError || error.isCouldntConnectError {
                return .retryableServerFailure
            }

            if error.isUnauthenticatedError || error.isUnauthorizedError {
                return .retryableAuthenticationFailure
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
        guard let current = dbManager.itemMetadata(ocId: ocId),
              !current.deleted,
              current.hasSameLocation(as: metadata),
              !current.isUpload || current.awaitsUploadVerification,
              !current.isPendingConflictCopy,
              current.status != Status.uploadAwaitingReconciliation.rawValue
        else { return (nil, CocoaError(.fileWriteUnknown)) }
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
        if sourceETag == nil, metadata.awaitsUploadVerification || metadata.uploadRecovery?.conflictNeedsRefresh != nil {
            sourceETag = await withCancellableUploadRead(progress: progress) { [self] cancellation in
                let source = await readUploadFile(at: oldRemotePath, cancellation: cancellation, taskHandler: registerTask)
                guard source.error == .success,
                      let file = source.file,
                      file.ocId == ocId,
                      !file.directory
                else { return nil as String? }
                return etagForConditionalWrite(file.etag)
            }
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
        guard SyncOperations.beginServerWrite() else {
            return (nil, NSFileProviderError(.serverUnreachable))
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

    private func withCancellableUploadRead<Result: Sendable>(
        progress: Progress,
        _ read: @escaping @Sendable (NetworkOperationCancellation) async -> Result
    ) async -> Result {
        await NetworkOperationCancellation(log: logger.log).run(progress: progress) { cancellation in
            let operation = SyncOperations.Operation.current
            operation?.cancelReadOnStop { cancellation.cancel(forAccountChange: true) }
            operation?.setUploadCancellation { cancellation.cancel(forAccountChange: true) }
            defer { operation?.setUploadCancellation(nil) }
            return await read(cancellation)
        }
    }

    private func readUploadFile(
        at path: String,
        cancellation: NetworkOperationCancellation,
        taskHandler: @escaping @Sendable (URLSessionTask) -> Void
    ) async -> (file: NKFile?, error: NKError) {
        guard !cancellation.isCancelled else { return (nil, .cancelled) }
        let (_, files, _, error) = await remoteInterface.enumerate(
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
        guard !cancellation.isCancelled else { return (nil, .cancelled) }
        guard error == .success,
              files.count == 1,
              let file = files.first,
              !file.ocId.isEmpty,
              account.hasSameDAVPath(path, file.serverUrl + "/" + file.fileName)
        else { return (nil, error) }
        return (file, .success)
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
                  account.hasSameDAVPath(remotePath, file.serverUrl + "/" + file.fileName)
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

    private enum UploadVerification {
        case version(etag: String, digest: String, size: Int64)
        case different
        case relocated
        case unavailable
    }

    /// File Provider retries this error while the accepted upload still awaits verification.
    private static func uploadVerificationRetryError(progress: Progress) -> CocoaError {
        CocoaError(progress.isCancelled || Task.isCancelled ? .userCancelled : .fileWriteUnknown)
    }

    private func signalUploadReconciliation(for domain: NSFileProviderDomain?) {
        if let domain, let manager = NSFileProviderManager(for: domain) {
            Task {
                try? await manager.signalEnumerator(for: .workingSet)
            }
        }
    }

    private static func uploadDigest(at url: URL, isCancelled: () -> Bool) throws -> (digest: String, size: Int64) {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let bufferSize = 64 * 1024
        var digest = SHA256()
        var size: Int64 = 0
        while !isCancelled() {
            let bytes = try file.read(upToCount: bufferSize) ?? Data()
            if bytes.isEmpty {
                return (Data(digest.finalize()).base64EncodedString(), size)
            }
            digest.update(data: bytes)
            size += Int64(bytes.count)
        }
        throw CancellationError()
    }

    /// Bind the uploaded bytes to an ETag without assigning a concurrent server edit to this upload.
    private func verifyUploadedContents(
        at remotePath: String,
        expectedOcId: String,
        progress: Progress,
        taskHandler: @escaping @Sendable (URLSessionTask) -> Void
    ) async -> UploadVerification {
        await withCancellableUploadRead(progress: progress) { [self] cancellation in
            let source = await readUploadFile(at: remotePath, cancellation: cancellation, taskHandler: taskHandler)
            if source.error.isNotFoundError {
                return .relocated
            }
            guard let file = source.file else { return .unavailable }
            guard !file.directory, file.ocId == expectedOcId else { return .relocated }
            guard let etag = etagForConditionalWrite(file.etag) else { return .unavailable }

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
            let completeDownloadStatus = 200
            guard !cancellation.isCancelled,
                  downloadError == .success,
                  let httpResponse = response?.response,
                  httpResponse.statusCode == completeDownloadStatus,
                  httpResponse.value(forHTTPHeaderField: "Content-Range") == nil
            else { return .unavailable }
            if let responseETag = httpResponse.value(forHTTPHeaderField: "ETag"), !responseETag.utf8.elementsEqual(ifMatch.utf8) {
                return .unavailable
            }

            do {
                let contents = try Self.uploadDigest(at: temporaryFile, isCancelled: { cancellation.isCancelled })
                return .version(etag: etag, digest: contents.digest, size: contents.size)
            } catch {
                logger.error("Could not compare uploaded contents.", [.error: error, .item: expectedOcId])
            }
            return .unavailable
        }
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

    private func rejectVerifiedUploadConflict(
        _ metadata: SendableItemMetadata,
        verifiedRemotePath: String,
        domain: NSFileProviderDomain?,
        nativeFailOnConflict: Bool,
        progress: Progress,
        dbManager: FilesDatabaseManager
    ) -> Error {
        let retryError = NSFileProviderError(.cannotSynchronize)
        guard dbManager.recordUploadFailure(
            metadata,
            errorDescription: retryError.localizedDescription,
            staleLockToken: metadata.lockToken,
            serverVersionConflict: true,
            verifiedRemotePath: verifiedRemotePath,
            recovery: .conflict(needsRefresh: true)
        ) != nil else { return Self.uploadVerificationRetryError(progress: progress) }
        return uploadConflictError(domain: domain, nativeFailOnConflict: nativeFailOnConflict)
    }

    private static func usesNativeConflictHandling(_ options: NSFileProviderModifyItemOptions) -> Bool {
        if #available(macOS 26.0, *) {
            return options.contains(.failOnConflict)
        }
        return false
    }

    private static func hasRefreshedUploadBase(_ version: NSFileProviderItemVersion, metadata: SendableItemMetadata) -> Bool {
        guard let needsRefresh = metadata.uploadRecovery?.conflictNeedsRefresh else { return true }
        guard !needsRefresh,
              version.contentVersion != NSFileProviderItemVersion.beforeFirstSyncComponent,
              let etag = etagForConditionalWrite(metadata.etag)
        else { return false }
        return version.contentVersion == Data((metadata.fileProviderContentVersion ?? etag).utf8)
    }

    private func modifyContents(
        contents newContents: URL?,
        itemTarget: NSFileProviderItem,
        remotePath: String,
        requestedLocation: UploadRecovery.Location,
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
        var metadata: SendableItemMetadata
        do {
            guard let started = try dbManager.beginContentUpload(
                ocId: ocId,
                destinationURL: remotePath,
                baseVersion: baseVersion.contentVersion
            ) else { return (nil, NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier)) }
            metadata = started
        } catch let error as FilesDatabaseManager.UploadReconciliationError {
            return (nil, uploadReconciliationError(error, options: options, domain: domain, progress: progress))
        } catch {
            logger.error("Could not start content upload.", [.item: itemIdentifier, .error: error])
            return (nil, NSFileProviderError(.cannotSynchronize))
        }

        var headers: [String: String] = if metadata.isPendingConflictCopy {
            ["If-None-Match": "*"]
        } else {
            contentUploadOptions(
                to: remotePath,
                lockToken: metadata.lockToken,
                baseVersion: baseVersion.contentVersion,
                fallbackVersion: fallbackVersion
            )?.customHeader ?? [:]
        }
        var ifMatch = if metadata.uploadRecovery?.conflictNeedsRefresh != nil {
            etagForConditionalWrite(metadata.etag)
        } else {
            etagForConditionalWrite(headers["If-Match"])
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
        var localDigest: String?
        func verify(_ acceptedDigest: String) async -> UploadVerification {
            let result = await verifyUploadedContents(
                at: remotePath,
                expectedOcId: metadata.ocId,
                progress: progress,
                taskHandler: registerTask
            )
            if case let .version(_, digest, _) = result,
               digest != acceptedDigest,
               digest != localDigest
            {
                return .different
            }
            return result
        }
        func finishConflict() -> (Item?, Error?) {
            (nil, rejectVerifiedUploadConflict(
                metadata,
                verifiedRemotePath: remotePath,
                domain: domain,
                nativeFailOnConflict: nativeFailOnConflict,
                progress: progress,
                dbManager: dbManager
            ))
        }

        if let acceptedDigest = metadata.acceptedUploadDigest {
            localDigest = try? Self.uploadDigest(at: newContents, isCancelled: { Task.isCancelled || progress.isCancelled }).digest
            guard let localDigest else { return (nil, Self.uploadVerificationRetryError(progress: progress)) }
            switch await verify(acceptedDigest) {
                case let .version(etag, digest, size):
                    if localDigest == digest {
                        verifiedVersion = (etag, size)
                    } else {
                        // The server still has the accepted edit. Guard the newer edit with its verified version.
                        guard let session = metadata.session else {
                            return (nil, Self.uploadVerificationRetryError(progress: progress))
                        }
                        do {
                            guard let started = try dbManager.beginContentUpload(
                                ocId: ocId,
                                destinationURL: remotePath,
                                baseVersion: baseVersion.contentVersion,
                                replacingVerificationSession: session
                            ) else { return (nil, Self.uploadVerificationRetryError(progress: progress)) }
                            metadata = started
                        } catch let error as FilesDatabaseManager.UploadReconciliationError {
                            return (nil, uploadReconciliationError(error, options: options, domain: domain, progress: progress))
                        } catch {
                            return (nil, Self.uploadVerificationRetryError(progress: progress))
                        }
                        ifMatch = etag
                    }
                case .different:
                    return finishConflict()
                case .relocated:
                    signalUploadReconciliation(for: domain)
                    return (nil, Self.uploadVerificationRetryError(progress: progress))
                case .unavailable:
                    return (nil, Self.uploadVerificationRetryError(progress: progress))
            }
        }

        if let ifMatch {
            headers["If-Match"] = "\"\(ifMatch)\""
        }
        if verifiedVersion == nil, headers.isEmpty {
            SyncOperations.Operation.$current.withValue(nil) {
                dbManager.recordUploadFailure(
                    metadata,
                    errorDescription: verificationError.localizedDescription,
                    staleLockToken: nil,
                    awaitingReconciliation: true,
                    recovery: metadata.uploadRecovery
                )
            }
            if SyncOperations.Operation.current?.isStopped == true {
                return (nil, NSFileProviderError(.serverUnreachable))
            }
            return (nil, uploadReconciliationError(.awaitingListing, options: options, domain: domain, progress: progress))
        }
        let uploadOptions = NKRequestOptions(customHeader: headers, queue: .global(qos: .utility))
        let response = verifiedVersion != nil ? nil : await upload(
            fileLocatedAt: newContents.path,
            toRemotePath: remotePath,
            usingRemoteInterface: remoteInterface,
            withAccount: account,
            inChunksSized: forcedChunkSize,
            forItemWithIdentifier: ocId,
            dbManager: dbManager,
            progress: progress,
            creationDate: newCreationDate,
            modificationDate: newContentModificationDate,
            options: uploadOptions,
            log: logger.log,
            taskHandler: registerTask,
            progressHandler: { $0.copyCurrentStateToProgress(progress) }
        )

        if let error = response?.remoteError, error != .success {
            guard dbManager.isForCurrentDAVAccount() else {
                if error.isCancelledError {
                    return (nil, CocoaError(.userCancelled))
                }
                return (nil, CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: error]))
            }

            logger.error(
                """
                Could not upload item \(ocId)
                with filename: \(filename),
                received error: \(error.errorCode),
                \(error.errorDescription)
                """
            )

            let shouldClearLockToken = error.isPreconditionFailedError || error.isLockedError || error.isNotFoundError
            let needsVersionCheck = error.isPreconditionFailedError && metadata.uploadRecovery != nil
            let awaitsListing = metadata.uploadRecovery == nil
                && (error.isPreconditionFailedError || error == .errorChunkCreateFolder)
            var serverVersionConflict = false
            var verifiedRemotePath: String?
            if needsVersionCheck, let ifMatch {
                let expectedOcId = metadata.ocId
                // A stale lock or a relocated file can also fail the write condition.
                let versionChanged = await withCancellableUploadRead(progress: progress) { [self] cancellation -> Bool? in
                    let source = await readUploadFile(at: remotePath, cancellation: cancellation, taskHandler: registerTask)
                    guard let file = source.file,
                          file.ocId == expectedOcId,
                          !file.directory,
                          let etag = etagForConditionalWrite(file.etag)
                    else { return nil }
                    return !etag.utf8.elementsEqual(ifMatch.utf8)
                }
                serverVersionConflict = versionChanged == true
                if versionChanged != nil {
                    verifiedRemotePath = remotePath
                }
            }
            let recovery = if serverVersionConflict {
                (metadata.uploadRecovery == nil) ? nil : UploadRecovery.conflict(needsRefresh: true)
            } else {
                metadata.uploadRecovery
            }
            // A stopped quota or capabilities check may have already staged this attempt.
            let recordedFailure = SyncOperations.Operation.$current.withValue(nil) {
                dbManager.recordUploadFailure(
                    metadata,
                    errorDescription: error.errorDescription,
                    staleLockToken: shouldClearLockToken ? metadata.lockToken : nil,
                    serverVersionConflict: serverVersionConflict,
                    verifiedRemotePath: verifiedRemotePath,
                    awaitingReconciliation: awaitsListing,
                    recovery: recovery
                ) != nil
            }
            if SyncOperations.Operation.current?.isStopped == true {
                return (nil, NSFileProviderError(.serverUnreachable))
            }
            if verifiedRemotePath != nil, !recordedFailure {
                signalUploadReconciliation(for: domain)
                return (nil, Self.uploadVerificationRetryError(progress: progress))
            }

            if awaitsListing {
                return (nil, uploadReconciliationError(.awaitingListing, options: options, domain: domain, progress: progress))
            }
            if error.matchesCollisionError {
                signalUploadReconciliation(for: domain)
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
                if metadata.uploadRecovery != nil {
                    return (nil, Self.uploadVerificationRetryError(progress: progress))
                }
            }

            // A missing path can mean the item moved. Refresh its location before retrying.
            if error.isNotFoundError {
                signalUploadReconciliation(for: domain)
                if metadata.uploadRecovery != nil {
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

        func persistAcceptedUpload() -> SendableItemMetadata? {
            guard !metadata.isPendingConflictCopy,
                  let digest = localDigest ?? (try? Self.uploadDigest(at: newContents, isCancelled: { false }).digest)
            else { return nil }
            var location = requestedLocation
            location.relocationIdentifier = metadata.uploadRecovery?.acceptedLocation?.relocationIdentifier
            return dbManager.recordUploadFailure(
                metadata,
                errorDescription: verificationError.localizedDescription,
                staleLockToken: nil,
                serverVersionConflict: false,
                recovery: .verification(digest: digest, location: location)
            )
        }

        if !metadata.isPendingConflictCopy,
           let receivedOcId = response?.ocId,
           !receivedOcId.isEmpty,
           receivedOcId != metadata.ocId
        {
            dbManager.recordUploadFailure(
                metadata,
                errorDescription: verificationError.localizedDescription,
                staleLockToken: nil,
                awaitingReconciliation: true,
                recovery: metadata.uploadRecovery
            )
            return (nil, uploadReconciliationError(.awaitingListing, options: options, domain: domain, progress: progress))
        }

        var completedETag = verifiedVersion?.etag ?? etagForConditionalWrite(response?.etag)
        if completedETag == nil {
            if metadata.isPendingConflictCopy {
                dbManager.recordUploadFailure(
                    metadata,
                    errorDescription: verificationError.localizedDescription,
                    staleLockToken: nil
                )
                return (nil, verificationError)
            }
            guard let pending = persistAcceptedUpload(), let digest = pending.acceptedUploadDigest else { return (nil, verificationError) }
            metadata = pending
            switch await verify(digest) {
                case let .version(etag, _, size):
                    completedETag = etag
                    verifiedVersion = (etag, size)
                case .different:
                    return finishConflict()
                case .relocated:
                    signalUploadReconciliation(for: domain)
                    return (nil, Self.uploadVerificationRetryError(progress: progress))
                case .unavailable:
                    return (nil, Self.uploadVerificationRetryError(progress: progress))
            }
        }

        let completedSize = verifiedVersion?.size ?? response?.size ??
            (try? newContents.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        guard let completedETag, let completedSize else {
            logger.error("Could not verify upload completion.", [.item: ocId])
            _ = persistAcceptedUpload()
            return (nil, verificationError)
        }

        // Re-arm the per-domain dedup so a future quota event can surface a fresh summary.
        await InsufficientQuotaReporter.clearSummaryDedup(domainIdentifier: domain?.identifier)

        // Preserve the mtime File Provider supplied at local precision.
        let newMetadata: SendableItemMetadata
        do {
            newMetadata = try dbManager.recordSuccessfulUpload(
                metadata,
                uploadedOcId: verifiedVersion == nil ? response?.ocId : nil,
                verifiedRemotePath: verifiedVersion != nil ? remotePath : nil,
                etag: completedETag,
                modificationDate: newContentModificationDate ?? response?.date ?? metadata.date,
                size: completedSize
            )
        } catch let error as FilesDatabaseManager.UploadReconciliationError {
            dbManager.recordUploadFailure(
                metadata,
                errorDescription: error.localizedDescription,
                staleLockToken: nil,
                awaitingReconciliation: true,
                recovery: metadata.uploadRecovery
            )
            return (nil, uploadReconciliationError(error, options: options, domain: domain, progress: progress))
        } catch {
            if metadata.isPendingConflictCopy {
                dbManager.recordUploadFailure(
                    metadata,
                    errorDescription: error.localizedDescription,
                    staleLockToken: nil
                )
                signalUploadReconciliation(for: domain)
                return (nil, CocoaError(.fileWriteUnknown))
            }
            logger.error("Could not record the completed upload.", [.item: ocId, .error: error])
            if verifiedVersion != nil {
                return (nil, Self.uploadVerificationRetryError(progress: progress))
            }
            _ = persistAcceptedUpload()
            return (nil, verificationError)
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
            return (nil, Self.uploadVerificationRetryError(progress: progress))
        }
        defer {
            if changesRemoteItem {
                dbManager.endItemModification(ocId: itemIdentifier.rawValue)
            }
        }

        // For your own good: don't use "self" below here, it'll save you pain debugging when you do
        // refactors later on. Just use modifiedItem
        var modifiedItem = self

        let requestedLocation = UploadRecovery.Location(
            filename: itemTarget.filename,
            parentIdentifier: itemTarget.parentItemIdentifier.rawValue,
            changesFilename: changedFields.contains(.filename),
            changesParent: changedFields.contains(.parentItemIdentifier)
        )
        // An older base can carry a MOVE we already accepted. A base at the rediscovered
        // location can explicitly request a new MOVE back to the same destination.
        let replayedLocation = changedFields.contains(.contents)
            && modifiedItem.metadata.uploadRecovery?.includesLocationChange(requestedLocation) == true
            && !modifiedItem.isBasedOnCurrentLocation(baseVersion)
        let changedFields = replayedLocation ? changedFields.subtracting([.filename, .parentItemIdentifier]) : changedFields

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
                  !metadata.isAtHoldingPath,
                  changedFields.contains(.contents),
                  let newContents
            else { return (nil, CocoaError(.fileWriteUnknown)) }
            return await modifyContents(
                contents: newContents,
                itemTarget: itemTarget,
                remotePath: metadata.remotePath(),
                requestedLocation: requestedLocation,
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

        if changedFields.contains(.contents),
           changedFields.contains(.filename)
           || changedFields.contains(.parentItemIdentifier)
           || modifiedItem.metadata.status == Status.uploadAwaitingReconciliation.rawValue
        {
            do {
                try dbManager.checkMoveBeforeContentUpload(modifiedItem.metadata, baseVersion: baseVersion.contentVersion)
            } catch let error as FilesDatabaseManager.UploadReconciliationError {
                return (nil, uploadReconciliationError(error, options: options, domain: domain, progress: progress))
            } catch {
                return (nil, NSFileProviderError(.cannotSynchronize))
            }
        }

        // A retry may still carry the item snapshot from before a server-side rename.
        let retryingFailedUpload = modifiedItem.metadata.uploadRecovery != nil
            || (modifiedItem.metadata.hasPendingUpload && modifiedItem.metadata.status == Status.uploadError.rawValue)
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

        if newParentItemIdentifier == .rootContainer {
            newParentItemRemoteUrl = account.davFilesUrl
        } else if newParentItemIdentifier == .trashContainer {
            newParentItemRemoteUrl = account.trashUrl
        } else {
            do {
                let destination = try Self.destinationFolderMetadata(
                    for: newParentItemIdentifier,
                    account: account,
                    dbManager: dbManager
                )
                guard !destination.metadata.isAtHoldingPath
                    || changedFields.isDisjoint(with: [.contents, .filename, .parentItemIdentifier])
                else {
                    logger.info("Not modifying an item whose target folder waits to be placed again by a listing.", [.item: modifiedItem.itemIdentifier, .name: itemTarget.filename])
                    return (nil, NSFileProviderError(.cannotSynchronize))
                }
                newParentItemRemoteUrl = destination.metadata.remotePath()
            } catch {
                logger.error("Could not look up the destination folder before modifying the item.", [.item: newParentItemIdentifier, .error: error])
                return (nil, error)
            }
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

            let hasRemoteCounterpart = modifiedItem.isUploaded || !modifiedItem.metadata.etag.isEmpty
            let deleteFromServer = hasRemoteCounterpart && !modifiedItem.metadata.isTrashed
            if deleteFromServer, !SyncOperations.beginServerWrite() {
                return (nil, NSFileProviderError(.serverUnreachable))
            }

            // The provider will call deleteItem after receiving .excludedFromSync. Persist this
            // intent before deleting remotely so a successful remote delete cannot be followed by
            // an unrecognised local deletion if the database write fails.
            guard exclusionMarkerWriter?(modifiedItem.metadata.ocId) ?? dbManager.markItemAsExcludedFromSync(ocId: modifiedItem.metadata.ocId) else {
                logger.error("Unable to persist exclusion state for an excluded destination.", [.item: modifiedItem.itemIdentifier, .name: itemTarget.filename])
                return (nil, NSFileProviderError(.cannotSynchronize))
            }

            if deleteFromServer {
                switch await modifiedItem.deleteRemoteItem(domain: domain, dbManager: dbManager) {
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
                    case .retryableServerFailure:
                        if !dbManager.removeExcludedFromSyncMarker(ocId: modifiedItem.metadata.ocId) {
                            logger.error("Unable to roll back exclusion state after remote deletion failed.", [.item: modifiedItem.itemIdentifier, .name: itemTarget.filename])
                        }

                        return (nil, NSFileProviderError(.serverUnreachable))
                    case .retryableAuthenticationFailure:
                        if !dbManager.removeExcludedFromSyncMarker(ocId: modifiedItem.metadata.ocId) {
                            logger.error("Unable to roll back exclusion state after remote deletion failed.", [.item: modifiedItem.itemIdentifier, .name: itemTarget.filename])
                        }

                        return (nil, NSFileProviderError(.notAuthenticated))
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
                let (renameModifiedItem, renameError) = await modifiedItem.move(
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

            let (trashedItem, trashingError) = await Self.trash(modifiedItem, account: account, dbManager: dbManager, domain: domain, log: logger.log)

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
                if changedFields.contains(.contents),
                   let acceptedDigest = modifiedItem.metadata.acceptedUploadDigest,
                   let newContents
                {
                    let sourcePath = modifiedItem.metadata.remotePath()
                    let source = await modifiedItem.verifyUploadedContents(
                        at: sourcePath,
                        expectedOcId: modifiedItem.itemIdentifier.rawValue,
                        progress: progress,
                        taskHandler: { _ in }
                    )
                    switch source {
                        case let .version(etag, digest, _):
                            let local = try? Self.uploadDigest(at: newContents, isCancelled: { Task.isCancelled || progress.isCancelled })
                            guard let local else { return (nil, Self.uploadVerificationRetryError(progress: progress)) }
                            guard digest == acceptedDigest || digest == local.digest else {
                                let error = modifiedItem.rejectVerifiedUploadConflict(
                                    modifiedItem.metadata,
                                    verifiedRemotePath: sourcePath,
                                    domain: domain,
                                    nativeFailOnConflict: Self.usesNativeConflictHandling(options),
                                    progress: progress,
                                    dbManager: dbManager
                                )
                                return (nil, error)
                            }
                            verifiedSourceETag = etag
                        case .relocated:
                            modifiedItem.signalUploadReconciliation(for: domain)
                            return (nil, Self.uploadVerificationRetryError(progress: progress))
                        case .different, .unavailable:
                            return (nil, Self.uploadVerificationRetryError(progress: progress))
                    }
                }
                let (renameModifiedItem, renameError) = await modifiedItem.move(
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
                itemTarget: itemTarget,
                remotePath: newServerUrlFileName,
                requestedLocation: requestedLocation,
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
