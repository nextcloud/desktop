//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import NextcloudCapabilitiesKit
import NextcloudKit

extension Item {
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

    private func requestLock(at path: String, acquire: Bool, domain: NSFileProviderDomain?, options: NKRequestOptions = .init()) async throws -> NKLock? {
        try await remoteInterface.lockUnlockFile(
            serverUrlFileName: path,
            type: .token,
            shouldLock: acquire,
            account: account,
            options: options,
            taskHandler: registerTask(in: domain)
        )
    }

    private func registerTask(in domain: NSFileProviderDomain?) -> @Sendable (URLSessionTask) -> Void {
        { [itemIdentifier] task in
            guard let domain else { return }
            NSFileProviderManager(for: domain)?.register(task, forItemWithIdentifier: itemIdentifier) { _ in }
        }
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
        defer { progress.completedUnitCount = 1 }
        do {
            try await lockItem.acquireLock(progress: progress, domain: domain)
            return (lockItem, nil)
        } catch {
            logger.error("Failed to acquire or verify a file lock.", [.name: targetFileName, .error: error])
            return (lockItem, (error as? NKError)?.fileProviderError ?? error)
        }
    }

    private func acquireLock(progress: Progress, domain: NSFileProviderDomain?) async throws {
        try dbManager.prepareLockFile(metadata)
        guard let lock = try await requestLock(at: metadata.path, acquire: true, domain: domain) else {
            logger.info("Locked file but did not receive lock information.", [.url: metadata.path])
            return
        }
        // Servers without typed locks can grant a user lock without a token.
        let token = lock.ownerType == .token ? NKLock.davTokenHeaderValue(lock.token) : nil
        guard lock.owner == account.id, token != nil || lock.ownerType == .user else { throw NSFileProviderError(.cannotSynchronize) }

        do {
            try await verifyLock(lock, progress: progress, domain: domain)
        } catch {
            if let token {
                await rollbackLock(token: token, domain: domain)
            }
            throw error
        }
    }

    private func rollbackLock(token: String, domain: NSFileProviderDomain?) async {
        // A later deletion of this failed marker must not unlock the path again.
        dbManager.deleteItemMetadata(ocId: metadata.ocId)
        guard !hasAutoCADSibling(in: dbManager) else { return }

        let options = NKRequestOptions(customHeader: ["Lock-Token": token])
        do {
            _ = try await requestLock(at: metadata.path, acquire: false, domain: domain, options: options)
        } catch {
            logger.error("Failed to release an unverified lock.", [.name: filename, .error: error])
        }
    }

    private func verifyLock(_ lock: NKLock, progress: Progress, domain: NSFileProviderDomain?) async throws {
        let taskHandler = registerTask(in: domain)
        let readStartedAt = Date()
        let source = await NetworkOperationCancellation(log: logger.log).run(progress: progress) { [self] cancellation in
            let readLock = { [self] in
                await readSourceFile(at: metadata.path, cancellation: cancellation, taskHandler: taskHandler)
            }

            let first = await readLock()
            guard first.error.isCouldntConnectError, !cancellation.isCancelled else { return first }
            return await readLock()
        }
        guard source.error == .success else { throw source.error }
        guard let file = source.file,
              !file.directory,
              file.account == account.ncKitAccount,
              file.explicitLockProperties.isSuperset(of: [.id, .lock, .lockowner, .lockownertype]),
              file.lock,
              file.lockOwner == lock.owner,
              file.lockOwnerType == lock.ownerType.rawValue
        else { throw NSFileProviderError(.cannotSynchronize) }
        if let expected = lock.etag, !expected.isEmpty {
            guard file.explicitLockProperties.contains(.getetag),
                  let etag = etagForConditionalWrite(file.etag),
                  etag.utf8.elementsEqual(expected.utf8)
            else { throw NSFileProviderError(.cannotSynchronize) }
        }
        if lock.ownerType == .token {
            guard file.explicitLockProperties.contains(.lockToken),
                  let expected = lock.token,
                  file.lockToken?.utf8.elementsEqual(expected.utf8) == true
            else { throw NSFileProviderError(.cannotSynchronize) }
        }
        guard try dbManager.applyLock(lock, to: file.toItemMetadata(), for: metadata, readStartedAt: readStartedAt) else {
            throw NSFileProviderError(.cannotSynchronize)
        }
        if let domain {
            FileProviderChangeNotificationInterface(domain: domain, log: logger.log).notifyChange()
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

    /// AutoCAD creates .dwl and .dwl2 as a pair. Only unlock when both are gone.
    private func hasAutoCADSibling(in dbManager: FilesDatabaseManager) -> Bool {
        isAutoCADLockFileName(metadata.fileName)
            && autoCADSiblingLockFileExists(lockFilename: metadata.fileName, parentServerUrl: metadata.serverUrl, dbManager: dbManager)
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

        if hasAutoCADSibling(in: dbManager) {
            logger.info("AutoCAD sibling lock file still present; keeping document locked.", [.name: originalFileName])
            return nil
        }

        let originalFileServerFileNameUrl = metadata.serverUrl + "/" + originalFileName

        do {
            _ = try await requestLock(at: originalFileServerFileNameUrl, acquire: false, domain: domain)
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
