//  SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import NextcloudKit

extension Enumerator {
    /// Persist a DAV page and return its children with the local state used for delivery.
    ///
    /// - Parameters:
    ///   - files: The DAV entries, with the target directory first on page zero.
    ///   - pageIndex: The zero-based index of the page.
    ///   - cachedSince: When the server's cached listing began, if this page reuses it.
    ///   - listingStart: When the first page was requested. Use it as the earliest stamp for returned children so a clock change cannot turn them into omissions.
    ///   - dbManager: The metadata database for this account.
    ///   - readStartedAt: When this request began, used to protect newer writes.
    ///   - expectedDirectory: The stored directory ID and path to verify before writing the page.
    ///   - isCancelled: Whether to abandon the page before committing its metadata.
    ///   - noteDeferredChange: Called after a successful write if the page deferred a change to a complete listing.
    ///   - log: The File Provider log.
    /// - Returns: The stored children, or an error if the page could not be saved.
    static func handlePagedReadResults(
        files: [NKFile],
        pageIndex: Int,
        cachedSince: Date? = nil,
        listingStart: Date? = nil,
        dbManager: FilesDatabaseManager,
        readStartedAt: Date? = nil,
        confirmedMounts: [String: Set<String>] = [:],
        expectedDirectory: (ocId: String, path: String)? = nil,
        isCancelled: @Sendable @escaping () -> Bool = { Task.isCancelled },
        noteDeferredChange: () -> Void = {},
        log: any FileProviderLogging
    ) -> (metadatas: [SendableItemMetadata]?, error: NKError?) {
        let isFirstPage = pageIndex == 0
        guard !isFirstPage || !files.isEmpty else {
            return (nil, .invalidResponseError)
        }

        let signposter = EnumerationSignposter.signposter
        let convAndPersistState = signposter.beginInterval(
            "ConvertAndPersistPage",
            id: signposter.makeSignpostID(),
            "pageIndex=\(pageIndex) files=\(files.count)"
        )
        var itemCount = 0
        defer { signposter.endInterval("ConvertAndPersistPage", convAndPersistState, "items=\(itemCount)") }

        let clock = ContinuousClock()
        let conversionStart = clock.now
        var target: SendableItemMetadata?
        if isFirstPage {
            // The initial response includes the target. Persist its visit with the page and report only children.
            var metadata = files[0].toItemMetadata()
            if metadata.directory {
                metadata.visitedDirectory = true
            }
            target = metadata
        }

        let children = files.dropFirst(isFirstPage ? 1 : 0).map { file in
            var child = file.toItemMetadata()
            if let listingStart {
                child.syncTime = max(child.syncTime, listingStart)
            }
            return child
        }
        let dbStart = clock.now
        guard let metadatas = dbManager.persistPaginatedMetadata(
            target: target,
            children: children,
            cachedSince: cachedSince,
            readStartedAt: readStartedAt,
            confirmedMounts: confirmedMounts,
            expectedDirectory: expectedDirectory,
            isCancelled: isCancelled,
            noteDeferredChange: noteDeferredChange
        ) else {
            return (nil, isCancelled() ? .cancelled : .metadataDatabaseWriteFailed)
        }

        itemCount = metadatas.count
        let convAccum = dbStart - conversionStart
        let dbSeconds = (clock.now - dbStart).fpSeconds
        let dbRate = dbSeconds > 0 ? Double(itemCount) / dbSeconds : 0
        FileProviderLogger(category: "Enumerator", log: log).performance(
            "PERF ConvertAndPersistPage pageIndex=\(pageIndex) items=\(itemCount) conv_s=\(convAccum.fpSeconds) db_s=\(dbSeconds) db_items_per_s=\(dbRate)"
        )

        return (metadatas, nil)
    }

    /// Reconcile a depth-1 response against the metadata database.
    ///
    /// A complete listing derives item changes. A page can save its entries and flag deferred changes for a complete read.
    ///
    /// - Parameters:
    ///   - serverUrl: The DAV URL requested for the directory.
    ///   - account: The account that owns the requested URL.
    ///   - dbManager: The metadata database for this account.
    ///   - files: The DAV entries after filtering duplicate mounts.
    ///   - pageIndex: The zero-based page index, or `nil` for a complete listing.
    ///   - cachedSince: When the server's cached listing began, if this page reuses it.
    ///   - listingStart: When the first page was requested, used as the earliest stamp for its children.
    ///   - preserveDeletedTarget: Whether a folder fetch should keep a deleted target tombstoned until transfer completes.
    ///   - recordVisit: Whether a complete listing records a File Provider visit.
    ///   - listedWithoutStoredRow: Folder IDs that had no live record during duplicate-mount checking.
    ///   - storedAtListingStart: The stored paths and their snapshot time, used to reject a listing older than a local move.
    ///   - readStartedAt: When this request began, used to protect newer writes.
    ///   - expectedDirectoryOcId: The directory ID to check before applying an item page or complete item listing.
    ///   - persistDeletions: Whether a complete listing can mark omitted children deleted.
    ///   - isCancelled: Whether to abandon the listing before committing its metadata.
    ///   - log: The File Provider log.
    /// - Returns: The item metadata, a complete change set or a page's deferred-change flag when available, and any read error.
    static func handleDepth1ReadFileOrFolder(
        serverUrl: String,
        account: Account,
        dbManager: FilesDatabaseManager,
        files: [NKFile],
        pageIndex: Int?,
        cachedSince: Date? = nil,
        listingStart: Date? = nil,
        preserveDeletedTarget: Bool,
        recordVisit: Bool = true,
        listedWithoutStoredRow: Set<String> = [],
        storedAtListingStart: (time: Date, paths: [String: String])?,
        readStartedAt: Date,
        confirmedMounts: [String: Set<String>],
        confirmedSiblingMountOcIds: Set<String> = [],
        expectedDirectoryOcId: String?,
        persistDeletions: Bool,
        isCancelled: @Sendable @escaping () -> Bool,
        log: any FileProviderLogging
    ) async -> (
        metadatas: [SendableItemMetadata]?,
        changes: ChangeSet?,
        readError: NKError?
    ) {
        let logger = FileProviderLogger(category: "Enumerator", log: log)

        logger.debug("Starting async conversion of NKFiles for serverUrl: \(serverUrl) for user: \(account.ncKitAccount)")

        if let pageIndex {
            // Persist off the cooperative pool: see `FilesDatabaseManager.perform(_:)`.
            return await dbManager.perform { dbManager in
                var changes = ChangeSet()
                let (metadatas, error) = handlePagedReadResults(
                    files: files,
                    pageIndex: pageIndex,
                    cachedSince: cachedSince,
                    listingStart: listingStart,
                    dbManager: dbManager,
                    readStartedAt: readStartedAt,
                    confirmedMounts: confirmedMounts,
                    expectedDirectory: expectedDirectoryOcId.map { ($0, serverUrl) },
                    isCancelled: isCancelled,
                    noteDeferredChange: { changes.hasDeferredRemoteChanges = true },
                    log: log
                )
                return (metadatas, changes.hasDeferredRemoteChanges ? changes : nil, error)
            }
        }

        // The parser can return the folder at a normalized form of the path read, which its stored children carry.
        let listedServerUrl = account.davResponseForms(of: serverUrl).first { form in
            files.contains { files.isDirectoryToRead($0, directoryToRead: form) }
        } ?? serverUrl

        // Non-paginated path (older servers / change enumeration): conversion is parallelized and the
        // persist is a single batched transaction. Signpost each so its cost is comparable, in a trace,
        // against the paginated path.
        let signposter = EnumerationSignposter.signposter
        let convDirState = signposter.beginInterval(
            "ConvertDirectoryMetadata",
            id: signposter.makeSignpostID(),
            "serverUrl=\(serverUrl, privacy: .public) files=\(files.count)"
        )
        let convertedDirectory = await files.toSendableDirectoryMetadata(account: account, directoryToRead: listedServerUrl)
        signposter.endInterval("ConvertDirectoryMetadata", convDirState)

        guard var (directory, _, files) = convertedDirectory else {
            logger.error("Failed to convert array of NKFile to directory and files metadata objects!")
            return (nil, nil, .invalidData)
        }

        // STORE DATA FOR CURRENTLY SCANNED DIRECTORY
        guard directory.directory else {
            logger.error("Expected directory metadata but received file metadata!", [.url: serverUrl])
            return (nil, nil, .invalidData)
        }

        // Both database calls run off the cooperative pool: see `FilesDatabaseManager.perform(_:)`.
        let directoryOcId = directory.ocId
        if let existingMetadata = await dbManager.perform({ $0.itemMetadata(ocId: directoryOcId) }) {
            directory.downloaded = existingMetadata.downloaded
            directory.keepDownloaded = existingMetadata.keepDownloaded
            directory.visitedDirectory = existingMetadata.visitedDirectory
        }

        // The system visited the directory when it asked for this listing; a scan of our own did not.
        if recordVisit {
            directory.visitedDirectory = true
        }

        files.insert(directory, at: 0)

        guard !isCancelled() else { return (nil, nil, .cancelled) }
        let (result, batchElapsed) = await dbManager.perform { [files] dbManager in
            let batchClock = ContinuousClock()
            let batchStart = batchClock.now
            let batchWriteState = signposter.beginInterval(
                "Depth1BatchWrite",
                id: signposter.makeSignpostID(),
                "serverUrl=\(serverUrl, privacy: .public) items=\(files.count)"
            )
            let result = Result {
                try dbManager.reconcileDepth1Read(
                    account: account.ncKitAccount,
                    serverUrl: listedServerUrl,
                    updatedMetadatas: files,
                    keepExistingDownloadState: true,
                    preserveDeletedTarget: preserveDeletedTarget,
                    recordVisit: recordVisit,
                    listedWithoutStoredRow: listedWithoutStoredRow,
                    storedAtListingStart: storedAtListingStart,
                    readStartedAt: readStartedAt,
                    confirmedMounts: confirmedMounts,
                    confirmedSiblingMountOcIds: confirmedSiblingMountOcIds,
                    persistDeletions: persistDeletions,
                    confirmedFinderDirectory: persistDeletions ? nil : expectedDirectoryOcId.map { ($0, serverUrl) },
                    isCancelled: isCancelled
                )
            }
            signposter.endInterval("Depth1BatchWrite", batchWriteState)

            return (result, batchClock.now - batchStart)
        }

        // The non-paginated depth-1 write (change / working-set full-folder re-read) is the measured
        // enumeration bottleneck: its per-item logical-dedup scans are O(N²) over a flat folder. Log its
        // wall-clock + items/sec so the effect of the normalizedFileName index is visible in the JSONL
        // (the `Depth1BatchWrite` signpost shows the same in Instruments).
        let batchRate = batchElapsed.fpSeconds > 0 ? Double(files.count) / batchElapsed.fpSeconds : 0
        logger.performance(
            "PERF Depth1BatchWrite items=\(files.count) write_s=\(batchElapsed.fpSeconds) items_per_s=\(batchRate)",
            [.url: serverUrl]
        )

        switch result {
            case let .success(listing):
                return (listing.metadatas, listing.changes, nil)
            case let .failure(error as NKError) where error == .staleRemoteRead:
                return (nil, nil, error)
            case .failure(is CancellationError):
                return (nil, nil, .cancelled)
            case let .failure(error):
                logger.error("Could not persist directory metadata.", [.url: serverUrl, .error: error])
                return (nil, nil, .metadataDatabaseWriteFailed)
        }
    }

    ///
    /// A depth-1 listing with local state read after reconciliation, preserving the listing's order.
    ///
    /// Keep the listed names and encryption state, with the local flags and transfer status from the store.
    /// An uploaded file with a pending edit also keeps its stored content version and upload bookkeeping.
    /// A tombstone, a parked item or an item stored outside the listed folder keeps the server conversion.
    ///
    /// The listing itself keeps the server's conversions, because a folder download compares the version it transferred against them.
    ///
    /// - Parameters:
    ///   - files: The complete listing returned by ``handleDepth1ReadFileOrFolder``, with its directory first.
    ///   - dbManager: The metadata database from which to read local state.
    /// - Returns: Metadata in listing order with eligible local state preserved.
    ///
    static func storedRows(for files: [SendableItemMetadata], dbManager: FilesDatabaseManager) -> [SendableItemMetadata] {
        guard let directory = files.first, directory.directory else {
            return files
        }

        var storedByOcId = Dictionary(
            dbManager.immediateChildItems(directoryMetadata: directory).map { ($0.ocId, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        if let storedDirectory = dbManager.itemMetadata(ocId: directory.ocId) {
            storedByOcId[directory.ocId] = storedDirectory
        }

        return files.map { converted in
            guard let stored = storedByOcId[converted.ocId],
                  !stored.deleted,
                  !stored.isAtHoldingPath
            else {
                return converted
            }

            let isDirectoryRead = converted.ocId == directory.ocId
            if !isDirectoryRead,
               stored.hasSameLocation(as: converted),
               stored.hasPendingUpload || stored.uploadRecovery != nil
            {
                return stored
            }
            var handedOver = stored.mergingRemoteMetadata(
                converted,
                preserveVisitedDirectory: !isDirectoryRead,
                preserveDownloadState: true,
                lock: stored.hasSameLocation(as: converted) ? .preserveLocal : .clear
            )
            handedOver.status = stored.status
            handedOver.uploaded = stored.uploaded
            if !stored.directory, stored.hasPendingUpload {
                handedOver.etag = stored.etag
                handedOver.fileProviderContentVersion = stored.fileProviderContentVersion
                handedOver.chunkUploadId = stored.chunkUploadId
                handedOver.session = stored.session
                handedOver.sessionError = stored.sessionError
                handedOver.sessionTaskIdentifier = stored.sessionTaskIdentifier
            }
            // A row a later write moved or changed in its remote state or its encryption keeps the listing's stamp, so that state is not dated as handed over.
            if stored.hasSameLocation(as: converted), stored.isInSameDatabaseStoreableRemoteState(converted), stored.e2eEncrypted == converted.e2eEncrypted {
                handedOver.syncTime = max(converted.syncTime, stored.syncTime)
            }

            if isDirectoryRead {
                handedOver.keepPermissionsListedByParent(from: stored)
            }

            return handedOver
        }
    }

    /// Read a DAV path and reconcile the response with the metadata database.
    ///
    /// A page can defer a change to a complete listing. Item enumeration accounts for omissions
    /// only after all pages of a consistent listing arrive.
    ///
    /// - Parameters:
    ///   - serverUrl: The DAV URL to read within the account's permitted roots.
    ///   - pageSettings: The optional server token, zero-based page index, and page size. `nil` requests an unpaged read.
    ///   - cachedSince: When the server's cached listing began, if this page reuses it.
    ///   - listingStart: When the first page was requested, used as the earliest stamp for its children.
    ///   - account: The account that owns the requested URL.
    ///   - sourceMetadata: The stored metadata whose account can validate a parser-normalized DAV URL.
    ///   - remoteInterface: The interface used for DAV requests.
    ///   - dbManager: The metadata database for this account.
    ///   - domain: The File Provider domain for registering network tasks.
    ///   - enumeratedItemIdentifier: The File Provider item used to register tasks when a domain is present.
    ///   - expectedDirectoryOcId: The directory ID expected at the requested path, used to validate item listings.
    ///   - fetchingDirectoryContents: Whether to keep a deleted directory tombstoned until its contents are downloaded.
    ///   - depth: The requested WebDAV depth. A subtree read requires pagination.
    ///   - taskHandler: Called with each network task created by this read.
    ///   - isCancelled: Whether to abandon the read before reconciling its metadata.
    ///   - recordVisit: Whether a complete listing records a File Provider visit.
    ///   - storedParentChecks: The maximum number of concurrent checks of stored locations when distinguishing moved folders from duplicate mounts.
    ///   - persistDeletions: Whether a complete listing can mark omitted children deleted.
    ///   - log: The File Provider log.
    /// - Returns: The reconciled metadata, available changes and pagination state, or an error.
    static func readServerUrl(
        _ serverUrl: String,
        pageSettings: (page: NSFileProviderPage?, index: Int, size: Int)? = nil,
        cachedSince: Date? = nil,
        listingStart: Date? = nil,
        account: Account,
        sourceMetadata: SendableItemMetadata? = nil,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        domain: NSFileProviderDomain? = nil,
        enumeratedItemIdentifier: NSFileProviderItemIdentifier? = nil,
        expectedDirectoryOcId: String? = nil,
        fetchingDirectoryContents: Bool = false,
        depth: EnumerateDepth = .targetAndDirectChildren,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void = { _ in },
        isCancelled: @Sendable @escaping () -> Bool = { Task.isCancelled },
        recordVisit: Bool = true,
        storedParentChecks: Int = workingSetScanConcurrency,
        persistDeletions: Bool = true,
        checkUnlistedSiblingMounts: Bool = true,
        log: any FileProviderLogging
    ) async -> RemoteReadResult {
        guard !isCancelled() else { return RemoteReadResult(error: .cancelled) }
        let logger = FileProviderLogger(category: "Enumerator", log: log)

        guard !serverUrl.contains(FilesDatabaseManager.holdingNameSeparator) else {
            logger.info("Not reading a folder that waits to be placed again by a listing.", [.url: serverUrl])
            return RemoteReadResult(error: .parkedFolderPath)
        }

        guard account.ownsDAVReadURL(serverUrl, sourceMetadata: sourceMetadata) else {
            logger.error("Skipping DAV read outside the current account roots.", [.url: serverUrl])
            return RemoteReadResult(error: .invalidData)
        }

        logger.debug("Starting to read server URL.", [.url: serverUrl])

        let options: NKRequestOptions = if let pageSettings {
            .init(
                page: pageSettings.page,
                offset: pageSettings.index * pageSettings.size,
                count: pageSettings.size
            )
        } else {
            .init()
        }

        // Signpost + wall-clock the network read in isolation so a trace (or the JSONL PERF line) can
        // attribute enumeration latency to the paginated PROPFIND (server-bound) versus the local
        // conversion + database persistence (CPU-bound). begin/end stay in this one function scope so the
        // non-Sendable interval state never crosses the `await`'s potential thread hop.
        let pageIndexForLog = pageSettings?.index ?? 0
        let signposter = EnumerationSignposter.signposter
        let propfindSignpostID = signposter.makeSignpostID()
        let propfindState = signposter.beginInterval(
            "PROPFIND",
            id: propfindSignpostID,
            "serverUrl=\(serverUrl, privacy: .public) index=\(pageIndexForLog) depth=\(depth.rawValue, privacy: .public)"
        )
        let networkClock = ContinuousClock()
        let networkStart = networkClock.now
        let readStartedAt = Date()

        let registeringTaskHandler: @Sendable (URLSessionTask) -> Void = { task in
            taskHandler(task)
            if let domain, let enumeratedItemIdentifier {
                NSFileProviderManager(for: domain)?.register(
                    task,
                    forItemWithIdentifier: enumeratedItemIdentifier,
                    completionHandler: { _ in }
                )
            }
        }

        // What is stored at the path read when it is requested, so the write can tell a listing older than a move made meanwhile.
        let storedAtListingStart = depth == .targetAndDirectChildren && pageSettings == nil
            ? await dbManager.perform { manager in manager.remotePathsStored(atOrDirectlyBelow: serverUrl).map { (time: Date(), paths: $0) } }
            : nil
        guard !isCancelled() else {
            signposter.endInterval("PROPFIND", propfindState)
            return RemoteReadResult(error: .cancelled)
        }
        let (_, enumeratedFiles, data, error) = await remoteInterface.enumerate(
            remotePath: serverUrl,
            depth: depth,
            showHiddenFiles: true,
            includeHiddenFiles: [],
            requestBody: nil,
            account: account,
            options: options,
            taskHandler: registeringTaskHandler
        )

        var files = enumeratedFiles
        let networkElapsed = networkClock.now - networkStart
        signposter.endInterval("PROPFIND", propfindState, "files=\(files.count)")
        logger.performance(
            "PERF PROPFIND index=\(pageIndexForLog) net_s=\(networkElapsed.fpSeconds) files=\(files.count) depth=\(depth.rawValue)",
            [.url: serverUrl]
        )

        guard error == .success else {
            logger.error("Read of URL did fail.", [.error: error, .url: serverUrl])
            return RemoteReadResult(error: error)
        }

        guard let data else {
            logger.error("\(depth.rawValue) depth read of url \(serverUrl) did not return data.")
            return RemoteReadResult(error: error)
        }

        guard !isCancelled() else { return RemoteReadResult(error: .cancelled) }
        let isFollowUpPaginatedRequest = (pageSettings?.index ?? 0) > 0
        if let expectedDirectoryOcId, !isFollowUpPaginatedRequest {
            // A path may now refer to a different item from the one the caller expects there.
            let forms = account.davResponseForms(of: serverUrl)
            let target = files.first { file in
                forms.contains { files.isDirectoryToRead(file, directoryToRead: $0) }
            }?.toItemMetadata()
            guard let target, target.directory, target.ocId == expectedDirectoryOcId, target.account == account.ncKitAccount else {
                logger.error("Read directory is no longer the expected item.", [.item: expectedDirectoryOcId, .url: serverUrl])
                return RemoteReadResult(error: .invalidData)
            }
        }

        // This will be nil if the page settings were also nil, as the server will not give us the
        // pagination-related headers.
        let nextPage = EnumeratorPageResponse(
            nkResponseData: data,
            index: (pageSettings?.index ?? 0) + 1,
            fallbackToken: pageSettings == nil ? nil : options.paginateToken,
            log: log
        )

        let listedAgain = options.paginateToken == nil || nextPage?.token.map { $0 != options.paginateToken } == true
        if let expectedDirectoryOcId, isFollowUpPaginatedRequest, listedAgain {
            // A fresh offset response does not carry the target resource.
            let (target, error) = await readExactTarget(
                at: serverUrl,
                sourceMetadata: sourceMetadata,
                account: account,
                remoteInterface: remoteInterface,
                taskHandler: registeringTaskHandler
            )
            guard !isCancelled() else { return RemoteReadResult(error: .cancelled) }
            guard error == .success else { return RemoteReadResult(error: error) }
            guard let target, target.directory, target.ocId == expectedDirectoryOcId else {
                return RemoteReadResult(error: .invalidData)
            }
        }

        guard let receivedFile = files.first else {
            logger.error("Received no items.", [.url: serverUrl])
            // This is technically possible when doing a paginated request with the index too high.
            // It's technically not an error reply.
            return RemoteReadResult(metadatas: [], nextPage: nextPage, entriesListed: pageSettings == nil ? nil : 0)
        }

        func finishTargetRead(_ received: SendableItemMetadata) async -> RemoteReadResult {
            do {
                let (metadata, changes) = try await dbManager.reconcileItemMetadataFromRemoteRead(
                    received,
                    readStartedAt: readStartedAt,
                    isCancelled: isCancelled
                )
                return RemoteReadResult(metadatas: [metadata], changes: changes, nextPage: nextPage)
            } catch is CancellationError {
                return RemoteReadResult(error: .cancelled)
            } catch let error as NKError {
                return RemoteReadResult(error: error)
            } catch {
                logger.error("Could not reconcile remote item metadata.", [.item: received.ocId, .error: error])
                return RemoteReadResult(error: .metadataDatabaseWriteFailed)
            }
        }

        if !isFollowUpPaginatedRequest {
            guard receivedFile.directory ||
                serverUrl == dbManager.account.davFilesUrl ||
                receivedFile.fullUrlMatches(dbManager.account.davFilesUrl + "/.") ||
                (receivedFile.fileName == NextcloudKit.shared.nkCommonInstance.rootFileName && receivedFile.serverUrl == dbManager.account.davFilesUrl)
            else {
                logger.debug("Read item is a file, converting.", [.url: serverUrl])
                return await finishTargetRead(receivedFile.toItemMetadata())
            }
        }

        // A listed folder stored at another path was either moved here or is a second mount of the same folder, which shares its identifier (#10106).
        let listsTarget = depth != .target && !isFollowUpPaginatedRequest
        guard let mounts = await secondMountedDirectories(
            among: listsTarget ? Array(files.dropFirst()) : files,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            taskHandler: registeringTaskHandler,
            isCancelled: isCancelled,
            width: storedParentChecks,
            checkUnlistedSiblingMounts: checkUnlistedSiblingMounts,
            logger: logger
        ) else {
            return RemoteReadResult(error: .cancelled)
        }
        guard mounts.unverifiedSiblingOcIds.isEmpty else { return RemoteReadResult(error: .staleRemoteRead) }
        files.removeAll { file in
            guard let stored = mounts.kept[file.ocId] else { return false }
            return !file.toItemMetadata().hasSameLocation(as: stored)
        }

        if depth == .target {
            if let storedMetadata = mounts.kept[receivedFile.ocId] {
                return RemoteReadResult(metadatas: [storedMetadata], changes: ChangeSet(), nextPage: nextPage)
            }

            return await finishTargetRead(receivedFile.toItemMetadata())
        } else if depth == .targetAndDirectChildren {
            let confirmedMounts = await confirmDirectoryMounts(
                among: (listsTarget ? Array(files.dropFirst()) : files).filter(\.directory).map { $0.toItemMetadata() },
                account: account,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                taskHandler: registeringTaskHandler,
                isCancelled: isCancelled,
                width: storedParentChecks
            )
            guard !isCancelled() else { return RemoteReadResult(error: .cancelled) }
            let depth1Read = await handleDepth1ReadFileOrFolder(
                serverUrl: serverUrl,
                account: account,
                dbManager: dbManager,
                files: files,
                pageIndex: pageSettings?.index,
                cachedSince: cachedSince,
                listingStart: listingStart,
                preserveDeletedTarget: fetchingDirectoryContents,
                recordVisit: recordVisit,
                listedWithoutStoredRow: mounts.listedWithoutStoredRow,
                storedAtListingStart: storedAtListingStart,
                readStartedAt: readStartedAt,
                confirmedMounts: confirmedMounts,
                confirmedSiblingMountOcIds: mounts.confirmedSiblingMountOcIds,
                expectedDirectoryOcId: expectedDirectoryOcId,
                persistDeletions: persistDeletions,
                isCancelled: isCancelled,
                log: logger.log
            )

            return RemoteReadResult(
                metadatas: depth1Read.metadatas,
                changes: depth1Read.changes,
                nextPage: nextPage,
                error: depth1Read.readError,
                entriesListed: pageSettings == nil ? nil : enumeratedFiles.count,
                listedRemoteState: listsTarget ? enumeratedFiles.first.map { FilesDatabaseManager.scanRemoteState(of: $0.toItemMetadata()) } : nil
            )
        } else if let pageIndex = pageSettings?.index {
            let (metadatas, error) = handlePagedReadResults(
                files: files,
                pageIndex: pageIndex,
                cachedSince: cachedSince,
                listingStart: listingStart,
                dbManager: dbManager,
                readStartedAt: readStartedAt,
                isCancelled: isCancelled,
                log: log
            )
            return RemoteReadResult(metadatas: metadatas, nextPage: nextPage, error: error)
        } else {
            // Infinite depth unpaged reads are a bad idea
            logger.error("Infinite depth read requested.")
            return RemoteReadResult(error: .cancelled)
        }
    }

    private enum StoredMountCheck {
        case kept([SendableItemMetadata])
        case confirmedSiblingMount(SendableItemMetadata)
        case unverifiedSibling(String)
    }

    /// The listed folders to keep at their stored path, keyed by identifier, because the server still lists them there.
    ///
    /// Only a folder stored at the root or below another live parent can be a second mount. Sibling names need an exact-path
    /// check. For other parents, a single candidate is read at its stored path and several can share a parent listing.
    /// Up to `width` checks run at once.
    ///
    private static func secondMountedDirectories(
        among files: [NKFile],
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void,
        isCancelled: @Sendable @escaping () -> Bool,
        width: Int,
        checkUnlistedSiblingMounts: Bool,
        logger: FileProviderLogger
    ) async -> (
        kept: [String: SendableItemMetadata],
        listedWithoutStoredRow: Set<String>,
        unverifiedSiblingOcIds: Set<String>,
        confirmedSiblingMountOcIds: Set<String>
    )? {
        let listedDirectories = files.filter(\.directory).map { $0.toItemMetadata() }
        guard !listedDirectories.isEmpty else { return ([:], [], [], []) }

        let (candidates, listedWithoutStoredRow) = await dbManager.perform { manager in
            let storedByOcId = manager.itemMetadatas(ocIds: listedDirectories.map(\.ocId)) ?? [:]
            let unstored = Set(listedDirectories.filter { storedByOcId[$0.ocId].map(\.deleted) ?? true }.map(\.ocId))
            let listedPaths = Set(listedDirectories.map { $0.remotePath() })
            var candidates = [SendableItemMetadata]()
            var siblings = [String: SendableItemMetadata]()
            for listed in listedDirectories {
                guard let stored = storedByOcId[listed.ocId],
                      stored.directory,
                      !stored.deleted,
                      !stored.isTrashed,
                      !stored.isAtHoldingPath,
                      !stored.hasSameLocation(as: listed),
                      stored.serverUrl == account.davFilesUrl || manager.parentDirectoryMetadataForItem(stored).map({ !$0.deleted }) == true
                else { continue }
                if stored.serverUrl == listed.serverUrl {
                    // A parent-level identifier check cannot distinguish a rename from a second name.
                    // When both paths were listed together, let the two-path confirmation check both.
                    if checkUnlistedSiblingMounts, !listedPaths.contains(stored.remotePath()) {
                        siblings[stored.ocId] = stored
                    }
                } else {
                    candidates.append(stored)
                }
            }
            let otherParents = Dictionary(grouping: candidates, by: \.serverUrl).map { (path: $0.key, folders: $0.value, exact: false) }
            let exactPaths = siblings.values.map { (path: $0.remotePath(), folders: [$0], exact: true) }
            return (otherParents + exactPaths, unstored)
        }

        var secondMounts: [String: SendableItemMetadata] = [:]
        var unverifiedSiblingOcIds = Set<String>()
        var confirmedSiblingMountOcIds = Set<String>()
        await withTaskGroup(of: StoredMountCheck.self) { group in
            func collect(_ result: StoredMountCheck) {
                switch result {
                    case let .kept(folders):
                        folders.forEach { secondMounts[$0.ocId] = $0 }
                    case let .confirmedSiblingMount(folder):
                        secondMounts[folder.ocId] = folder
                        confirmedSiblingMountOcIds.insert(folder.ocId)
                    case let .unverifiedSibling(ocId):
                        unverifiedSiblingOcIds.insert(ocId)
                }
            }

            for (index, candidate) in candidates.enumerated() {
                if index >= max(1, width), let result = await group.next() {
                    collect(result)
                }
                guard !isCancelled() else {
                    group.cancelAll()
                    break
                }
                group.addTask {
                    if candidate.exact {
                        guard let stored = candidate.folders.first else { return .kept([]) }
                        guard !isCancelled() else { return .unverifiedSibling(stored.ocId) }
                        let (target, error) = await readExactTarget(
                            at: candidate.path,
                            sourceMetadata: stored,
                            account: account,
                            remoteInterface: remoteInterface,
                            taskHandler: taskHandler
                        )
                        if let target {
                            if target.ocId != stored.ocId {
                                return .kept([])
                            }
                            return target.directory ? .confirmedSiblingMount(stored) : .unverifiedSibling(stored.ocId)
                        }
                        return error.isNotFoundError ? .kept([]) : .unverifiedSibling(stored.ocId)
                    }
                    let kept = await foldersStillListed(
                        among: candidate.folders,
                        storedAt: candidate.path,
                        account: account,
                        remoteInterface: remoteInterface,
                        taskHandler: taskHandler,
                        logger: logger
                    )
                    return .kept(kept)
                }
            }
            for await result in group {
                collect(result)
            }
        }
        guard !isCancelled() else { return nil }
        return (
            secondMounts,
            listedWithoutStoredRow,
            unverifiedSiblingOcIds,
            confirmedSiblingMountOcIds
        )
    }

    /// Confirm two paths still lead to the same folder before choosing a canonical mount.
    private static func confirmDirectoryMounts(
        among directories: [SendableItemMetadata],
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void = { _ in },
        isCancelled: @Sendable @escaping () -> Bool = { Task.isCancelled },
        width: Int
    ) async -> [String: Set<String>] {
        let locationsById = Dictionary(grouping: directories, by: \.ocId)
            .mapValues { Dictionary($0.map { ($0.remotePath(), $0) }, uniquingKeysWith: { first, _ in first }) }
            .filter { $0.value.count > 1 }
        guard !locationsById.isEmpty else { return [:] }
        let candidateIds = Array(locationsById.keys)
        guard let stored = await dbManager.perform({ $0.itemMetadatas(ocIds: candidateIds) }) else { return [:] }
        let candidates = locationsById.filter { id, paths in
            guard let canonical = stored[id] else { return true }
            return paths[canonical.remotePath()] != nil
                && paths.values.allSatisfy { $0.serverUrl == canonical.serverUrl }
        }
        let confirmations = await withTaskGroup(of: (id: String, path: String, isPresent: Bool).self) { group in
            var confirmed = [String: Set<String>]()
            func collect(_ result: (id: String, path: String, isPresent: Bool)) {
                if result.isPresent {
                    confirmed[result.id, default: []].insert(result.path)
                }
            }
            for (index, folder) in candidates.values.flatMap(\.values).enumerated() {
                if index >= max(1, width), let result = await group.next() {
                    collect(result)
                }
                guard !isCancelled() else {
                    group.cancelAll()
                    break
                }
                group.addTask {
                    let path = folder.remotePath()
                    guard !isCancelled() else {
                        return (folder.ocId, path, false)
                    }
                    let (target, _) = await readExactTarget(
                        at: path,
                        sourceMetadata: folder,
                        account: account,
                        remoteInterface: remoteInterface,
                        taskHandler: taskHandler
                    )
                    let isPresent = target?.directory == true && target?.ocId == folder.ocId
                    return (folder.ocId, path, isPresent)
                }
            }
            for await result in group {
                collect(result)
            }
            return confirmed
        }
        return isCancelled() ? [:] : confirmations.filter { id, paths in paths.count == candidates[id]?.count }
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

    private static func exactTargetMetadata(in files: [NKFile], at path: String, account: Account) -> SendableItemMetadata? {
        guard files.count == 1,
              let target = files.first?.toItemMetadata(),
              target.account == account.ncKitAccount,
              !target.ocId.isEmpty,
              account.davResponseForms(of: path).contains(where: { target.hasSameRemotePath(as: $0) })
        else { return nil }
        return target
    }

    private static func readExactTarget(
        at path: String,
        sourceMetadata: SendableItemMetadata?,
        account: Account,
        remoteInterface: RemoteInterface,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (SendableItemMetadata?, NKError) {
        guard account.ownsDAVReadURL(path, sourceMetadata: sourceMetadata) else { return (nil, .invalidData) }
        let (_, files, _, error) = await remoteInterface.enumerate(
            remotePath: path,
            depth: .target,
            showHiddenFiles: true,
            includeHiddenFiles: [],
            requestBody: nil,
            account: account,
            options: .init(),
            taskHandler: taskHandler
        )
        guard error == .success else { return (nil, error) }
        guard let target = exactTargetMetadata(in: files, at: path, account: account) else { return (nil, .invalidData) }
        return (target, .success)
    }

    /// The identifiers the server lists at `remotePath` to the given depth, or the error of the read.
    static func listedIdentifiers(
        at remotePath: String,
        depth: EnumerateDepth,
        account: Account,
        remoteInterface: RemoteInterface,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void = { _ in }
    ) async -> (ocIds: Set<String>, error: NKError) {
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
