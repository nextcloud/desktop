//  SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import NextcloudKit

extension Enumerator {
    private static func handleDepth1ReadFileOrFolder(
        serverUrl: String,
        dbManager: FilesDatabaseManager,
        files: [NKFile],
        preserveDeletedTarget: Bool,
        isWorkingSetScan: Bool,
        persistDirectoryDeletions: Bool,
        readStartedAt: Date,
        claimDeliveryBeforeSaving: Bool,
        isCancelled: @Sendable @escaping () -> Bool,
        log: any FileProviderLogging
    ) async -> RemoteReadResult {
        let logger = FileProviderLogger(category: "Enumerator", log: log)
        let accountKey = dbManager.account.ncKitAccount

        logger.debug("Starting async conversion of NKFiles for serverUrl: \(serverUrl) for user: \(accountKey)")

        let signposter = EnumerationSignposter.signposter
        let convDirState = signposter.beginInterval(
            "ConvertDirectoryMetadata",
            id: signposter.makeSignpostID(),
            "serverUrl=\(serverUrl, privacy: .public) files=\(files.count)"
        )
        let convertedDirectory = await files.toSendableDirectoryMetadata(requestedDirectoryURL: serverUrl)
        signposter.endInterval("ConvertDirectoryMetadata", convDirState)

        guard let (directory, _, children) = convertedDirectory else {
            logger.error("Failed to convert array of NKFile to directory and files metadata objects!")
            return RemoteReadResult(error: .invalidData)
        }

        // STORE DATA FOR CURRENTLY SCANNED DIRECTORY
        guard directory.directory else {
            logger.error("Expected directory metadata but received file metadata!", [.url: serverUrl])
            return RemoteReadResult(error: .invalidData)
        }

        if isWorkingSetScan {
            return RemoteReadResult(metadatas: [directory] + children, readStartedAt: readStartedAt)
        }

        var visitedDirectory = directory
        visitedDirectory.visitedDirectory = true
        let listingMetadata = [visitedDirectory] + children

        // Saved container changes must be delivered before a replacement account can take over.
        guard !isCancelled(),
              !claimDeliveryBeforeSaving || SyncOperations.Operation.current?.beginDelivery() != false
        else { return RemoteReadResult(error: .cancelled) }
        let (listing, batchElapsed) = await dbManager.perform { dbManager in
            let batchClock = ContinuousClock()
            let batchStart = batchClock.now
            let batchWriteState = signposter.beginInterval(
                "Depth1BatchWrite",
                id: signposter.makeSignpostID(),
                "serverUrl=\(serverUrl, privacy: .public) items=\(listingMetadata.count)"
            )
            let listing = Result {
                try dbManager.saveDepth1Listing(
                    serverUrl: serverUrl,
                    updatedMetadatas: listingMetadata,
                    keepExistingDownloadState: true,
                    preserveDeletedTarget: preserveDeletedTarget,
                    persistDeletions: persistDirectoryDeletions,
                    readStartedAt: readStartedAt,
                    isCancelled: isCancelled
                )
            }
            signposter.endInterval("Depth1BatchWrite", batchWriteState)

            return (listing, batchClock.now - batchStart)
        }

        let batchRate = batchElapsed.fpSeconds > 0 ? Double(listingMetadata.count) / batchElapsed.fpSeconds : 0
        logger.performance(
            "PERF Depth1BatchWrite items=\(listingMetadata.count) write_s=\(batchElapsed.fpSeconds) items_per_s=\(batchRate)",
            [.url: serverUrl]
        )

        do {
            let listing = try listing.get()
            return RemoteReadResult(metadatas: listing.metadatas, changes: listing.changes)
        } catch is CancellationError {
            return RemoteReadResult(error: .cancelled)
        } catch let error as NKError {
            return RemoteReadResult(error: error)
        } catch {
            logger.error("Could not persist directory metadata.", [.url: serverUrl, .error: error])
            return RemoteReadResult(error: .metadataDatabaseWriteFailed)
        }
    }

    static func readCompleteDirectory(
        _ serverUrl: String,
        sourceMetadata: SendableItemMetadata? = nil,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        expectedDirectoryOcId: String? = nil,
        log: any FileProviderLogging
    ) async -> RemoteReadResult {
        await readServerUrl(
            serverUrl,
            sourceMetadata: sourceMetadata,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            expectedDirectoryOcId: expectedDirectoryOcId,
            persistDirectoryDeletions: false,
            log: log
        )
    }

    /// Read and reconcile the target or a complete directory listing.
    /// Working-set scans defer reconciliation until all folders have been read.
    static func readServerUrl(
        _ serverUrl: String,
        sourceMetadata: SendableItemMetadata? = nil,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        domain: NSFileProviderDomain? = nil,
        enumeratedItemIdentifier: NSFileProviderItemIdentifier? = nil,
        expectedDirectoryOcId: String? = nil,
        depth: EnumerateDepth = .targetAndDirectChildren,
        isWorkingSetScan: Bool = false,
        persistDirectoryDeletions: Bool = true,
        claimDeliveryBeforeSaving: Bool = false,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void = { _ in },
        isCancelled: @Sendable @escaping () -> Bool = { Task.isCancelled },
        log: any FileProviderLogging
    ) async -> RemoteReadResult {
        let operation = SyncOperations.Operation.current
        let readIsCancelled: @Sendable () -> Bool = { isCancelled() || operation?.isStopped == true }
        guard !readIsCancelled() else { return RemoteReadResult(error: .cancelled) }
        let logger = FileProviderLogger(category: "Enumerator", log: log)

        guard !serverUrl.contains(FilesDatabaseManager.holdingNameSeparator) else {
            logger.info("Not reading a folder that waits to be placed again by a listing.", [.url: serverUrl])
            return RemoteReadResult(error: .parkedFolderPath)
        }

        let account = dbManager.account
        guard account.davReadPath(for: serverUrl, sourceMetadata: sourceMetadata) != nil else {
            logger.error("Skipping DAV read outside the current account roots.", [.url: serverUrl])
            return RemoteReadResult(error: .invalidData)
        }

        let isCurrent = await dbManager.perform { $0.isForCurrentDAVAccount() }
        guard isCurrent else { return RemoteReadResult(error: .davAccountChanged) }
        guard !readIsCancelled() else { return RemoteReadResult(error: .cancelled) }

        // The database can switch accounts while the server request or its write is in flight.
        func resultForCurrentDAVAccount(_ result: RemoteReadResult) async -> RemoteReadResult {
            let isCurrent = await dbManager.perform { $0.isForCurrentDAVAccount() }
            guard !readIsCancelled() else { return RemoteReadResult(error: .cancelled) }
            return isCurrent ? result : RemoteReadResult(error: .davAccountChanged)
        }

        logger.debug("Starting to read server URL.", [.url: serverUrl])

        let signposter = EnumerationSignposter.signposter
        let propfindSignpostID = signposter.makeSignpostID()
        let propfindState = signposter.beginInterval(
            "PROPFIND",
            id: propfindSignpostID,
            "serverUrl=\(serverUrl, privacy: .public) depth=\(depth.rawValue, privacy: .public)"
        )
        let networkClock = ContinuousClock()
        let networkStart = networkClock.now
        let readStartedAt = Date()

        let registeringTaskHandler: @Sendable (URLSessionTask) -> Void = { task in
            operation?.registerReadTask(task)
            taskHandler(task)
            if let domain, let enumeratedItemIdentifier {
                NSFileProviderManager(for: domain)?.register(
                    task,
                    forItemWithIdentifier: enumeratedItemIdentifier,
                    completionHandler: { _ in }
                )
            }
        }

        let (_, enumeratedFiles, data, error) = await remoteInterface.enumerate(
            remotePath: serverUrl,
            depth: depth,
            showHiddenFiles: true,
            includeHiddenFiles: [],
            requestBody: nil,
            account: account,
            options: .init(),
            taskHandler: registeringTaskHandler
        )

        var files = enumeratedFiles
        let networkElapsed = networkClock.now - networkStart
        signposter.endInterval("PROPFIND", propfindState, "files=\(files.count)")
        logger.performance(
            "PERF PROPFIND net_s=\(networkElapsed.fpSeconds) files=\(files.count) depth=\(depth.rawValue)",
            [.url: serverUrl]
        )

        guard !readIsCancelled() else { return RemoteReadResult(error: .cancelled) }
        guard error == .success else {
            logger.error("Read of URL did fail.", [.error: error, .url: serverUrl])
            // A 404 at the account's Files root means the domain could not be read. Let Finder retry.
            if error.isNotFoundError,
               account.davPath(forURL: serverUrl)?.isFilesRoot == true
            {
                return RemoteReadResult(error: .invalidData)
            }
            return await resultForCurrentDAVAccount(RemoteReadResult(error: error))
        }

        guard data != nil else {
            logger.error("\(depth.rawValue) depth read of url \(serverUrl) did not return data.")
            return RemoteReadResult(error: .invalidData)
        }

        if let expectedDirectoryOcId {
            // A path may now refer to a different item from the one this download owns.
            let target = files.first { $0.matchesRequestedDirectoryURL(serverUrl) }?.toItemMetadata()
            guard let target, target.directory, target.ocId == expectedDirectoryOcId, target.account == account.ncKitAccount else {
                logger.error("The server returned a different directory.", [.item: expectedDirectoryOcId, .url: serverUrl])
                return RemoteReadResult(error: .invalidData)
            }
        }

        guard let receivedFile = files.first else {
            logger.error("Received no items.", [.url: serverUrl])
            return RemoteReadResult(error: .invalidData)
        }

        func finishTargetRead(_ metadata: SendableItemMetadata) async -> RemoteReadResult {
            guard !claimDeliveryBeforeSaving || operation?.beginDelivery() != false else {
                return RemoteReadResult(error: .cancelled)
            }
            do {
                let (saved, changes) = try await dbManager.reconcileItemMetadataFromRemoteRead(
                    metadata,
                    requestedURL: serverUrl,
                    readStartedAt: readStartedAt,
                    isCancelled: readIsCancelled
                )
                return await resultForCurrentDAVAccount(RemoteReadResult(metadatas: [saved], changes: changes))
            } catch is CancellationError {
                return RemoteReadResult(error: .cancelled)
            } catch let error as NSFileProviderError where error.code == .cannotSynchronize {
                return RemoteReadResult(error: .davAccountChanged)
            } catch let error as NKError {
                return RemoteReadResult(error: error)
            } catch {
                guard !readIsCancelled() else { return RemoteReadResult(error: .cancelled) }
                logger.error("Could not persist remote item metadata.", [.item: metadata.ocId, .error: error])
                return RemoteReadResult(error: .metadataDatabaseWriteFailed)
            }
        }

        guard receivedFile.directory
            || serverUrl == dbManager.account.davFilesUrl
            || receivedFile.matchesResponseItemURL(dbManager.account.davFilesUrl + "/.")
            || (receivedFile.fileName == NextcloudKit.shared.nkCommonInstance.rootFileName && receivedFile.serverUrl == dbManager.account.davFilesUrl)
        else {
            if isWorkingSetScan {
                return RemoteReadResult(error: .staleRemoteRead)
            }
            logger.debug("Read item is a file, converting.", [.url: serverUrl])
            return await finishTargetRead(receivedFile.toItemMetadata())
        }

        // A listed folder stored at another path was either moved here or is a second mount of the same folder, which shares its identifier (#10106).
        let listsTarget = depth != .target
        guard let secondMounts = await secondMountedDirectories(
            among: listsTarget ? Array(files.dropFirst()) : files,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            taskHandler: registeringTaskHandler,
            isCancelled: readIsCancelled,
            logger: logger
        ) else {
            return RemoteReadResult(error: .cancelled)
        }
        files.removeAll { secondMounts[$0.ocId] != nil }

        if depth == .target {
            if let storedMetadata = secondMounts[receivedFile.ocId] {
                return await resultForCurrentDAVAccount(RemoteReadResult(metadatas: [storedMetadata], changes: ChangeSet()))
            }

            return await finishTargetRead(receivedFile.toItemMetadata())
        } else if depth == .targetAndDirectChildren {
            let listing = await handleDepth1ReadFileOrFolder(
                serverUrl: serverUrl,
                dbManager: dbManager,
                files: files,
                preserveDeletedTarget: expectedDirectoryOcId != nil,
                isWorkingSetScan: isWorkingSetScan,
                persistDirectoryDeletions: persistDirectoryDeletions,
                readStartedAt: readStartedAt,
                claimDeliveryBeforeSaving: claimDeliveryBeforeSaving,
                isCancelled: readIsCancelled,
                log: logger.log
            )
            return await resultForCurrentDAVAccount(listing)
        } else {
            logger.error("Infinite depth read requested.")
            return RemoteReadResult(error: .cancelled)
        }
    }

    ///
    /// The listed folders to keep at their stored path, keyed by identifier, because the server still lists them there.
    ///
    /// Only a folder stored at the root or below another live parent can be a second mount. A single such folder below a parent
    /// is read at its stored path, several are checked with one listing of their stored parent, and a folder the server no
    /// longer has there, or whose check fails, was moved. Up to ``workingSetScanConcurrency`` stored parents are checked at once.
    ///
    /// - Returns: `nil` when the read was cancelled.
    ///
    private static func secondMountedDirectories(
        among files: [NKFile],
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void,
        isCancelled: @Sendable () -> Bool,
        logger: FileProviderLogger
    ) async -> [String: SendableItemMetadata]? {
        let listedDirectories = files.filter(\.directory)

        guard !listedDirectories.isEmpty else {
            return [:]
        }

        let candidates = await dbManager.perform { manager in
            let storedByOcId = manager.itemMetadatas(ocIds: listedDirectories.map(\.ocId)) ?? [:]

            return listedDirectories.compactMap { listed -> SendableItemMetadata? in
                guard let stored = storedByOcId[listed.ocId],
                      stored.directory,
                      !stored.deleted,
                      !stored.isFilesRoot,
                      !stored.isTrashed,
                      !stored.isAtHoldingPath,
                      !account.hasSameDAVPath(stored.serverUrl, listed.serverUrl),
                      account.davPath(forURL: stored.serverUrl)?.isFilesRoot == true
                      || manager.parentDirectoryMetadataForItem(stored).map({ !$0.deleted }) == true
                else {
                    return nil
                }

                return stored
            }
        }

        var secondMounts: [String: SendableItemMetadata] = [:]

        await withTaskGroup(of: [SendableItemMetadata].self) { group in
            for (index, (storedParentPath, storedDirectories)) in Dictionary(grouping: candidates, by: \.serverUrl).enumerated() {
                if index >= workingSetScanConcurrency, let kept = await group.next() {
                    kept.forEach { secondMounts[$0.ocId] = $0 }
                }

                guard !isCancelled() else {
                    group.cancelAll()
                    break
                }

                group.addTask {
                    await foldersStillListed(among: storedDirectories, storedAt: storedParentPath, account: account, remoteInterface: remoteInterface, taskHandler: taskHandler, logger: logger)
                }
            }

            for await kept in group {
                kept.forEach { secondMounts[$0.ocId] = $0 }
            }
        }

        return isCancelled() ? nil : secondMounts
    }

    /// The folders among `storedDirectories`, all stored below `storedParentPath`, that the server still lists there.
    private static func foldersStillListed(
        among storedDirectories: [SendableItemMetadata],
        storedAt storedParentPath: String,
        account: Account,
        remoteInterface: RemoteInterface,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void,
        logger: FileProviderLogger
    ) async -> [SendableItemMetadata] {
        // A single folder is read on its own, so a large stored parent is not downloaded on every listing.
        let checksSingleFolder = storedDirectories.count == 1
        let checkedPath = checksSingleFolder ? storedDirectories[0].remotePath() : storedParentPath
        let (listedAtStoredLocation, error) = await listedIdentifiers(
            at: checkedPath,
            depth: checksSingleFolder ? .target : .targetAndDirectChildren,
            account: account,
            sourceMetadata: storedDirectories.first,
            remoteInterface: remoteInterface,
            taskHandler: taskHandler
        )

        guard error == .success else {
            logger.info("Treated folders as moved because their stored location could not be read.", [.url: checkedPath, .error: error])
            return []
        }

        let kept = storedDirectories.filter { listedAtStoredLocation.contains($0.ocId) }

        for stored in kept {
            logger.info("Kept a folder at its stored path because the server still lists it there.", [.item: stored.ocId, .url: storedParentPath])
        }

        return kept
    }

    /// The identifiers the server lists at `remotePath` to the given depth, or the error of the read.
    static func listedIdentifiers(
        at remotePath: String,
        depth: EnumerateDepth,
        account: Account,
        sourceMetadata: SendableItemMetadata? = nil,
        remoteInterface: RemoteInterface,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void = { _ in }
    ) async -> (ocIds: Set<String>, error: NKError) {
        guard account.davReadPath(for: remotePath, sourceMetadata: sourceMetadata) != nil else {
            return ([], .invalidData)
        }

        let (_, files, _, error) = await remoteInterface.enumerate(
            remotePath: remotePath,
            depth: depth,
            showHiddenFiles: true,
            includeHiddenFiles: [],
            requestBody: nil,
            account: account,
            options: .init(),
            taskHandler: taskHandler
        )

        return (Set(files.map(\.ocId)), error)
    }
}
