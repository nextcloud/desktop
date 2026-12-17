//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import NextcloudCapabilitiesKit
import NextcloudKit

extension Item {
    /// LOCK returns the token without a file ID. Request both together before recording ownership.
    private static let lockVerificationBody = Data("""
    <d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:nc="http://nextcloud.org/ns">
        <d:prop>\(NKProperties.properties(createProperties: nil))<nc:lock-token/></d:prop>
    </d:propfind>
    """.utf8)

    ///
    /// Shared capability assertion before dispatching (un)lock requests to the server.
    ///
    private static func assertRequiredCapabilities(account: Account, remoteInterface: RemoteInterface, logger: FileProviderLogger) async -> Bool {
        let (_, capabilities, _, capabilitiesError) = await remoteInterface.currentCapabilities(account: account)

        guard capabilitiesError == .success else {
            logger.error("Request for capability assertion failed!")
            return false
        }

        guard let capabilities else {
            logger.error("Capabilities to assert are nil!")
            return false
        }

        guard capabilities.files?.locking != nil else {
            logger.error("Capability assertion failed because file locks are not supported!")
            return false
        }

        return true
    }

    ///
    /// Keep the application's lock file local and verify the server lock on the guarded document.
    ///
    /// - Parameters:
    ///     - basedOn: Passed through as received from the file provider framework.
    ///     - parentItemIdentifier: Passed through as received from the file provider framework.
    ///     - parentItemRemotePath: Passed through as received from the file provider framework.
    ///     - progress: Passed through as received from the file provider framework.
    ///     - domain: File provider domain with which the background network task should be associated with.
    ///     - account: The Nextcloud account to use for interaction with the server.
    ///     - remoteInterface: The server API abstraction to use for calls.
    ///     - dbManager: The database manager to use for managing metadata.
    ///
    /// - Returns: The local lock file, if available, and any error acquiring or verifying the server lock.
    ///
    static func createLockFile(
        basedOn itemTemplate: NSFileProviderItem,
        parentItemIdentifier: NSFileProviderItemIdentifier,
        parentItemRemotePath: String,
        progress: Progress,
        domain: NSFileProviderDomain? = nil,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        log: any FileProviderLogging
    ) async -> (Item?, Error?) {
        let logger = FileProviderLogger(category: "Item", log: log)
        progress.totalUnitCount = 1

        guard await assertRequiredCapabilities(account: account, remoteInterface: remoteInterface, logger: logger) else {
            logger.debug("Excluding lock file from synchronizing due to lack of server-side locking capability.", [.item: itemTemplate.itemIdentifier, .name: itemTemplate.filename])
            return (nil, NSFileProviderError(.excludedFromSync))
        }

        logger.info("Item to create is a lock file. Will attempt to lock the associated file on the server.", [.name: itemTemplate.filename])

        guard let targetFileName = lockFileTargetName(forLockFileName: itemTemplate.filename, parentServerUrl: parentItemRemotePath, dbManager: dbManager) else {
            logger.error("Will not lock the target file because it could not be determined based on the lock file name.", [.name: itemTemplate.filename])
            return (nil, NSFileProviderError(.excludedFromSync))
        }

        logger.debug("Derived target file name for lock file.", [.name: targetFileName])
        let targetFileRemotePath = parentItemRemotePath + "/" + targetFileName

        let metadata = SendableItemMetadata(
            ocId: itemTemplate.itemIdentifier.rawValue,
            account: account.ncKitAccount,
            classFile: "lock", // Indicates this metadata is for a locked file
            contentType: itemTemplate.contentType?.preferredMIMEType ?? "",
            creationDate: itemTemplate.creationDate as? Date ?? Date(),
            date: Date(),
            directory: false,
            e2eEncrypted: false,
            etag: "",
            fileId: itemTemplate.itemIdentifier.rawValue,
            fileName: itemTemplate.filename,
            fileNameView: itemTemplate.filename,
            hasPreview: false,
            iconName: "lockIcon", // Custom icon for locked items
            isLockfileOfLocalOrigin: true,
            mountType: "",
            ownerId: account.id,
            ownerDisplayName: "",
            path: targetFileRemotePath,
            serverUrl: parentItemRemotePath,
            size: 0,
            status: Status.normal.rawValue,
            downloaded: true,
            uploaded: false,
            urlBase: account.serverUrl,
            user: account.username,
            userId: account.id
        )

        guard dbManager.beginItemModification(ocId: metadata.ocId) else {
            return (nil, NSFileProviderError(.cannotSynchronize))
        }
        defer { dbManager.endItemModification(ocId: metadata.ocId) }

        let lockItem = await Item(
            metadata: metadata,
            parentItemIdentifier: parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: false,
            remoteSupportsTrash: remoteInterface.supportsTrash(account: account),
            log: log
        )
        let registerTask: @Sendable (URLSessionTask) -> Void = { task in
            if let domain {
                NSFileProviderManager(for: domain)?.register(
                    task,
                    forItemWithIdentifier: lockItem.itemIdentifier,
                    completionHandler: { _ in }
                )
            }
        }
        var errorToReturn: Error?

        do {
            var lock = try dbManager.prepareLockFile(metadata)
            if lock == nil {
                lock = try await remoteInterface.lockUnlockFile(
                    serverUrlFileName: targetFileRemotePath,
                    type: .token,
                    shouldLock: true,
                    account: account,
                    options: .init(),
                    taskHandler: registerTask
                )
                if let lock {
                    try dbManager.recordPendingLock(lock, for: metadata)
                }
            }

            if let lock {
                try await lockItem.storeVerifiedLock(lock, at: targetFileRemotePath, progress: progress, taskHandler: registerTask)
                if let domain {
                    FileProviderChangeNotificationInterface(domain: domain, log: log).notifyChange()
                }
            } else {
                logger.info("Locked file but did not receive lock information.", [.name: targetFileName])
            }
        } catch {
            logger.error("Failed to acquire or verify a file lock.", [.name: targetFileName, .error: error])

            if let nkError = error as? NKError {
                // Attempt to map a possible NKError to an NSFileProviderError.
                errorToReturn = nkError.fileProviderError
            } else {
                // Return the error as it is.
                errorToReturn = error
            }
        }

        progress.completedUnitCount = 1

        return (lockItem, errorToReturn)
    }

    private func storeVerifiedLock(
        _ lock: NKLock,
        at path: String,
        progress: Progress,
        taskHandler: @escaping @Sendable (URLSessionTask) -> Void
    ) async throws {
        // Servers without typed locks can grant a user lock without a token.
        let tokenLock = lock.ownerType == .token && lock.token?.isEmpty == false
        guard lock.owner == account.id, tokenLock || lock.ownerType == .user else { throw NSFileProviderError(.cannotSynchronize) }

        let readStartedAt = Date()
        let source = await NetworkOperationCancellation(log: logger.log).run(progress: progress) { [self] cancellation in
            func readLock() async -> (file: NKFile?, responseBody: Data?, error: NKError) {
                await readSourceFile(
                    at: path,
                    requestBody: tokenLock ? Self.lockVerificationBody : nil,
                    cancellation: cancellation,
                    taskHandler: taskHandler
                )
            }

            let first = await readLock()
            guard first.error.isCouldntConnectError, !cancellation.isCancelled else { return first }
            return await readLock()
        }
        guard source.error == .success else { throw source.error }
        guard let file = source.file,
              !file.directory,
              file.account == account.ncKitAccount,
              file.lock,
              file.lockOwner == lock.owner,
              file.lockOwnerType == lock.ownerType.rawValue,
              let body = source.responseBody
        else { throw NSFileProviderError(.cannotSynchronize) }
        if let etag = lock.etag, !file.etag.utf8.elementsEqual(etag.utf8) {
            throw NSFileProviderError(.cannotSynchronize)
        }

        let verified = file.toItemMetadata()
        guard let properties = verified.davProperties(in: body) else { throw NSFileProviderError(.cannotSynchronize) }
        if tokenLock {
            let tokens = properties.flatMap { $0.elements(forLocalName: "lock-token", uri: "http://nextcloud.org/ns") }
            guard tokens.count == 1,
                  let listedToken = tokens.first?.stringValue,
                  let token = lock.token,
                  listedToken.utf8.elementsEqual(token.utf8)
            else { throw NSFileProviderError(.cannotSynchronize) }
        }
        guard try dbManager.applyLock(lock, to: verified, readStartedAt: readStartedAt, from: metadata) else {
            throw NSFileProviderError(.cannotSynchronize)
        }
    }

    func modifyLockFile(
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
        dbManager: FilesDatabaseManager
    ) async -> (Item?, Error?) {
        logger.info("System requested modification of lock file. Marking as complete without syncing to server.", [.name: filename])

        if isLockFileName(filename) == false {
            logger.fault("Should not handle non-lock files here.", [.name: filename])
        }

        guard let modifiedItem = await modifyUnuploaded(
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
            logger.info("Cannot modify lock file because received a nil modified item.", [.name: filename])
            return (nil, NSFileProviderError(.cannotSynchronize))
        }

        if !isLockFileName(modifiedItem.filename) {
            logger.info("After modification, lock file: \(filename) is no longer a lock file (it is now named: \(modifiedItem.filename)) Will proceed with creating item on server (if possible).")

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

        return (modifiedItem, nil)
    }

    func deleteLockFile(domain: NSFileProviderDomain? = nil, dbManager: FilesDatabaseManager) async -> Error? {
        // Always drop the local lock metadata first so it is never orphaned, even when the
        // server lacks the locking capability or the guarded document cannot be determined.
        dbManager.deleteItemMetadata(ocId: metadata.ocId)

        guard await Self.assertRequiredCapabilities(account: account, remoteInterface: remoteInterface, logger: logger) else {
            logger.info("Server does not support locking; removed local lock metadata without contacting the server.", [.name: metadata.fileName])
            return nil
        }

        guard let originalFileName = lockFileTargetName(forLockFileName: metadata.fileName, parentServerUrl: metadata.serverUrl, dbManager: dbManager) else {
            logger.error("Could not get original filename from lock file filename so will not unlock target file.", [.name: metadata.fileName])
            return nil
        }

        // (Newer versions of) AutoCAD creates .dwl and .dwl2 as a pair. Only unlock when both are gone.
        if isAutoCADLockFileName(metadata.fileName),
           autoCADSiblingLockFileExists(lockFilename: metadata.fileName, parentServerUrl: metadata.serverUrl, dbManager: dbManager)
        {
            logger.info("AutoCAD sibling lock file still present; keeping document locked.", [.name: originalFileName])
            return nil
        }

        let originalFileServerFileNameUrl = metadata.serverUrl + "/" + originalFileName

        do {
            let lock = try await remoteInterface.lockUnlockFile(
                serverUrlFileName: originalFileServerFileNameUrl,
                type: .token,
                shouldLock: false,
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

            if let lock {
                logger.info("Unlocked file and received lock.", [.name: originalFileName, .lock: lock])
            } else {
                logger.info("Unlocked file but did not receive lock information.", [.name: originalFileName])
            }
        } catch let error as NKError where error.isPreconditionFailedError {
            // files_lock returns 412 when UNLOCK finds no server-side lock. The requested state is
            // therefore already reached, so finish the local cleanup instead of reporting a sync error.
            logger.info("Server reported that the file is already unlocked.", [.name: originalFileName])
        } catch {
            logger.error("Could not unlock item.", [.name: filename, .error: error])

            if let error = error as? NKError {
                return error.fileProviderError(handlingNoSuchItemErrorUsingItemIdentifier: itemIdentifier)
            }

            return nil
        }

        logger.info("Removing lock from locally stored target item.", [.name: originalFileName])

        do {
            if try dbManager.clearLock(rawServerUrl: metadata.serverUrl, rawFileName: originalFileName) == false {
                logger.error("Failed to find target item for released lock.", [.name: originalFileName])
            }
        } catch {
            logger.error("Could not remove lock from locally stored target item.", [.name: originalFileName, .error: error])
        }

        return nil
    }
}
