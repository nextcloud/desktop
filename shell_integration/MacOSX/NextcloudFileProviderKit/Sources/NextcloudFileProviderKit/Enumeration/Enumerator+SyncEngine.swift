//  SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import NextcloudKit

extension Enumerator {
    /// - Parameter listingStart: When the first page was requested. Each returned child gets a sync time at or after this point, even if the clock goes backward.
    /// - Parameter expectedDirectory: The directory ID and path the database must still hold before saving this page.
    /// - Parameter keptElsewhere: Item identifiers of rows the server still lists at their stored location outside this page, which a listed item of the same `ocId` does not take.
    /// - Parameter listedWithoutStoredRow: The `ocId`s of listed items which had no live row when their stored locations were checked; a listed item does not take a live row of such an item written elsewhere since.
    /// - Parameter isCancelled: Returns `true` when the page request has been cancelled or superseded and its write must stop.
    /// - Parameter noteDeferredChange: Called after saving the page if any item needs a complete directory listing to apply its change.
    static func handlePagedReadResults(
        files: [NKFile],
        pageIndex: Int,
        cachedSince: Date? = nil,
        listingStart: Date? = nil,
        dbManager: FilesDatabaseManager,
        readStartedAt: Date? = nil,
        expectedDirectory: (ocId: String, path: String)? = nil,
        keptElsewhere: Set<String> = [],
        listedWithoutStoredRow: Set<String> = [],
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
            expectedDirectory: expectedDirectory,
            keptElsewhere: keptElsewhere,
            listedWithoutStoredRow: listedWithoutStoredRow,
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

    /// Save the items from a depth-1 read. A paginated read returns the items on the page and can
    /// flag changes that need a complete listing.
    ///
    /// - Parameter expectedDirectoryOcId: The ID the database must still have at the listed path when saving a page or a complete item listing.
    /// - Parameter keptElsewhere: Item identifiers of rows the server still lists at their stored location outside this listing, which a listed item of the same `ocId` does not take.
    /// - Parameter persistDeletions: Whether a complete listing soft-deletes missing children. Pass `false` for item enumeration, which leaves deletion to change enumeration.
    /// - Parameter isCancelled: Returns `true` when the read should stop before saving metadata.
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
        keptElsewhere: Set<String> = [],
        storedAtListingStart: (time: Date, paths: [String: String])?,
        readStartedAt: Date,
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
                    expectedDirectory: expectedDirectoryOcId.map { ($0, serverUrl) },
                    keptElsewhere: keptElsewhere,
                    listedWithoutStoredRow: listedWithoutStoredRow,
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
        // A domain which mints its own identifiers has a row for each mount of a folder, and the one at the path read is this folder's.
        let listedDirectory = directory
        let existingMetadata = await dbManager.perform { manager in
            manager.identifierScheme == .uuid
                ? manager.itemMetadatas(ocIds: [listedDirectory.ocId])?.first { $0.hasSameLocation(as: listedDirectory) }
                : manager.itemMetadata(ocId: listedDirectory.ocId)
        }
        if let existingMetadata {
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
                    keptElsewhere: keptElsewhere,
                    storedAtListingStart: storedAtListingStart,
                    readStartedAt: readStartedAt,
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
    /// A depth-1 listing with the local state stored after the write, in the server's order.
    ///
    /// Keep the listed names and encryption state, with the local flags and transfer status from the store.
    /// An uploaded file with a pending edit also keeps its stored content version and upload bookkeeping.
    /// A tombstone, a parked item or an item stored outside the listed folder keeps the server conversion.
    ///
    /// The listing itself keeps the server's conversions, because a folder download compares the version it transferred against them.
    ///
    /// - Parameter files: The listing, the directory read first, as ``handleDepth1ReadFileOrFolder`` returns it.
    ///
    static func storedRows(for files: [SendableItemMetadata], dbManager: FilesDatabaseManager) -> [SendableItemMetadata] {
        guard let directory = files.first, directory.directory else {
            return files
        }

        var storedByItemIdentifier = Dictionary(
            dbManager.immediateChildItems(directoryMetadata: directory).map { ($0.itemIdentifier, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        if let storedDirectory = dbManager.itemMetadata(NSFileProviderItemIdentifier(directory.itemIdentifier)) {
            storedByItemIdentifier[directory.itemIdentifier] = storedDirectory
        }

        return files.map { converted in
            guard let stored = storedByItemIdentifier[converted.itemIdentifier],
                  !stored.deleted,
                  !stored.isAtHoldingPath
            else {
                return converted
            }

            let isDirectoryRead = converted.itemIdentifier == directory.itemIdentifier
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

    /// READ THIS CAREFULLY.
    ///
    /// This method supports paginated and non-paginated reads. Handled by the pageSettings argument.
    /// Paginated reads is used by enumerateItems, non-paginated reads is used by enumerateChanges.
    /// Pass the source row for stored URLs so a parser-normalized base can be checked against the row's account.
    /// Pass the listing's start as `cachedSince` for a follow-up page the server can cut from the result set it cached for the first one: a row stored since then is newer than the page and stays as it is.
    ///
    /// Paginated reads WILL NOT HANDLE REMOVAL OF REMOTELY DELETED ITEMS FROM THE LOCAL DATABASE.
    /// Paginated reads WILL ONLY REPORT THE FILES DISCOVERED REMOTELY.
    /// This means that if you decide to use this method to implement change enumeration, you will
    /// have to collect the full results of all the pages before proceeding with discovering what
    /// has changed relative to the state of the local database -- manually! The item enumeration
    /// does so by date once its last page is in; see `dropChildrenNotListed(since:isCancelled:)`.
    ///
    /// Non-paginated reads will update the database with created and updated items. With
    /// `persistDeletions` enabled, they also mark missing items deleted.
    ///
    /// A listing which finds items stored at another path reads up to `storedParentChecks` of their stored
    /// parents at once to tell a move from a second mount; the working-set scan, which bounds its own listings,
    /// reads them one at a time.
    ///
    /// - Parameter fetchingDirectoryContents: Pass `true` for a folder download so a soft-deleted target stays deleted until the download succeeds.
    /// - Parameter persistDeletions: Pass `false` for item enumeration to leave deletion of missing children to change enumeration.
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

        func finishTargetRead(
            _ received: SendableItemMetadata,
            keptElsewhere: Set<String> = [],
            listedWithoutStoredRow: Set<String> = []
        ) async -> RemoteReadResult {
            do {
                let (metadata, changes) = try await dbManager.reconcileItemMetadataFromRemoteRead(
                    received,
                    readStartedAt: readStartedAt,
                    keptElsewhere: keptElsewhere,
                    listedWithoutStoredRow: listedWithoutStoredRow,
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

        let mintsIdentifiers = dbManager.identifierScheme == .uuid
        let readsFile = !isFollowUpPaginatedRequest && !(
            receivedFile.directory ||
                serverUrl == dbManager.account.davFilesUrl ||
                receivedFile.fullUrlMatches(dbManager.account.davFilesUrl + "/.") ||
                (receivedFile.fileName == NextcloudKit.shared.nkCommonInstance.rootFileName && receivedFile.serverUrl == dbManager.account.davFilesUrl)
        )

        if readsFile, !mintsIdentifiers {
            logger.debug("Read item is a file, converting.", [.url: serverUrl])
            return await finishTargetRead(receivedFile.toItemMetadata())
        }

        // A listed item stored at another path was either moved here or is a second mount of the same item (#10106).
        // A domain identified by `ocId` has one row per item, so it drops a second mount from the listing. A domain
        // which mints its own identifiers stores a second mount in a row of its own, so the listing must not take the
        // row of the other mount, and leaves a listed item to the next listing while it cannot tell which it is.
        let listsTarget = depth != .target && !isFollowUpPaginatedRequest
        guard let mounts = await secondMounts(
            among: listsTarget && !mintsIdentifiers ? Array(files.dropFirst()) : files,
            listedFolder: mintsIdentifiers && depth != .target
                ? (forms: Set(account.davResponseForms(of: serverUrl).map(\.precomposedStringWithCanonicalMapping)), isComplete: pageSettings == nil)
                : nil,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            taskHandler: registeringTaskHandler,
            isCancelled: isCancelled,
            width: storedParentChecks,
            logger: logger
        ) else {
            return RemoteReadResult(error: .cancelled)
        }
        let droppedSecondMounts = mintsIdentifiers ? [:] : Dictionary(mounts.kept.map { ($0.ocId, $0) }, uniquingKeysWith: { _, last in last })
        let keptElsewhere: Set<String> = mintsIdentifiers ? Set(mounts.kept.map(\.itemIdentifier)) : []
        let isDeferred = { (file: NKFile) in
            mounts.deferred.contains { $0.ocId == file.ocId && $0.serverUrl == file.serverUrl && $0.fileName == file.fileName }
        }

        if !isFollowUpPaginatedRequest, isDeferred(receivedFile) {
            return RemoteReadResult(error: .staleRemoteRead)
        }

        files.removeAll { droppedSecondMounts[$0.ocId] != nil || isDeferred($0) }

        if depth == .target || readsFile {
            if let storedMetadata = droppedSecondMounts[receivedFile.ocId] {
                return RemoteReadResult(metadatas: [storedMetadata], changes: ChangeSet(), nextPage: nextPage)
            }

            return await finishTargetRead(receivedFile.toItemMetadata(), keptElsewhere: keptElsewhere, listedWithoutStoredRow: mounts.listedWithoutStoredRow)
        } else if depth == .targetAndDirectChildren {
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
                keptElsewhere: keptElsewhere,
                storedAtListingStart: storedAtListingStart,
                readStartedAt: readStartedAt,
                expectedDirectoryOcId: expectedDirectoryOcId,
                persistDeletions: persistDeletions,
                isCancelled: isCancelled,
                log: logger.log
            )
            var changes = depth1Read.changes
            if !mounts.deferred.isEmpty, depth1Read.readError == nil {
                changes = changes ?? ChangeSet()
                changes?.hasDeferredRemoteChanges = true
            }

            return RemoteReadResult(
                metadatas: depth1Read.metadatas,
                changes: changes,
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
                keptElsewhere: keptElsewhere,
                listedWithoutStoredRow: mounts.listedWithoutStoredRow,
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

    ///
    /// The rows of listed items which the server still lists at their stored path.
    ///
    /// An item listed without a stored row at its own path but with a live one at another path was either moved here or is mounted
    /// there as well. Only a row stored at the root or below another live parent can belong to a second mount. A single such row
    /// below a parent is read at its stored path, several are checked with one listing of their stored parent, and a row the server
    /// no longer lists there was moved. Up to `width` stored parents are checked at once.
    ///
    /// A domain identified by `ocId` has one row per item, checks the listed folders stored below another parent, and treats a row
    /// whose check fails as moved. A domain which mints its own identifiers has a row per mount and checks listed files as well, but
    /// only the rows elsewhere of listed items without a row at their listed location. A check which fails for any reason but the
    /// absence of the stored location decides nothing there: the rows checked stay where they are, and unless the listing shows
    /// another row of the item moved, which a listed location can take, its listed locations without a row wait for the next listing.
    ///
    /// - Parameter listedFolder: The forms of the path of the folder whose children are listed, and whether the listing holds all of
    ///   them, or `nil` to check rows stored there like any other. A complete listing already shows that a row stored in that folder
    ///   and not listed there is gone, and a folder listed in pages is not listed again in full: its rows are read one at a time.
    /// - Returns: The rows to keep at their stored path, the `ocId`s of listed items which had no live stored row at the check, and the
    ///   listed items to leave out of this listing; `nil` when the read was cancelled.
    ///
    private static func secondMounts(
        among files: [NKFile],
        listedFolder: (forms: Set<String>, isComplete: Bool)?,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void,
        isCancelled: @Sendable () -> Bool,
        width: Int,
        logger: FileProviderLogger
    ) async -> (kept: [SendableItemMetadata], listedWithoutStoredRow: Set<String>, deferred: [NKFile])? {
        let mintsIdentifiers = dbManager.identifierScheme == .uuid
        let listedItems = mintsIdentifiers ? files : files.filter(\.directory)

        guard !listedItems.isEmpty else {
            return ([], [], [])
        }

        let (candidates, listedWithoutStoredRow, stored) = await dbManager.perform { manager in
            let stored = manager.itemMetadatas(ocIds: listedItems.map(\.ocId)) ?? []
            let liveByOcId = Dictionary(grouping: stored.filter { !$0.deleted }, by: \.ocId)
            let unstored = Set(listedItems.map(\.ocId).filter { liveByOcId[$0] == nil })
            let canBeSecondMount = { (stored: SendableItemMetadata) in
                !stored.isTrashed
                    && !stored.isAtHoldingPath
                    && (stored.serverUrl == account.davFilesUrl || manager.parentDirectoryMetadataForItem(stored).map { !$0.deleted } == true)
            }

            guard mintsIdentifiers else {
                let storedByOcId = Dictionary(stored.map { ($0.ocId, $0) }, uniquingKeysWith: { first, _ in first })
                let candidates = listedItems.compactMap { listed -> SendableItemMetadata? in
                    guard let stored = storedByOcId[listed.ocId],
                          stored.directory,
                          !stored.deleted,
                          stored.serverUrl.precomposedStringWithCanonicalMapping != listed.serverUrl.precomposedStringWithCanonicalMapping,
                          canBeSecondMount(stored)
                    else { return nil }
                    return stored
                }
                return (candidates, unstored, stored)
            }

            let listedByOcId = Dictionary(grouping: listedItems, by: \.ocId)
            let candidates = Dictionary(grouping: stored, by: \.ocId).flatMap { ocId, rows -> [SendableItemMetadata] in
                let listed = listedByOcId[ocId] ?? []
                // A row at a listed location, even a deleted one, is that location's, and only a listed location without one can take a live row from elsewhere.
                guard listed.contains(where: { location in !rows.contains { isListed(location, at: $0) } }) else {
                    return []
                }
                return rows.filter { row in !row.deleted && !listed.contains { isListed($0, at: row) } && canBeSecondMount(row) }
            }
            return (candidates, unstored, stored)
        }

        let checks = Dictionary(grouping: candidates, by: \.serverUrl).flatMap { storedParentPath, storedItems -> [(String, [SendableItemMetadata])] in
            guard let listedFolder, listedFolder.forms.contains(storedParentPath.precomposedStringWithCanonicalMapping) else {
                return [(storedParentPath, storedItems)]
            }
            return listedFolder.isComplete ? [] : storedItems.map { (storedParentPath, [$0]) }
        }
        var kept: [SendableItemMetadata] = []
        var undecided: [SendableItemMetadata] = []

        await withTaskGroup(of: (kept: [SendableItemMetadata], undecided: [SendableItemMetadata]).self) { group in
            for (index, (storedParentPath, storedItems)) in checks.enumerated() {
                if index >= max(1, width), let checked = await group.next() {
                    kept += checked.kept
                    undecided += checked.undecided
                }

                guard !isCancelled() else {
                    group.cancelAll()
                    break
                }

                group.addTask {
                    await itemsStillListed(
                        among: storedItems,
                        storedAt: storedParentPath,
                        rowPerMount: mintsIdentifiers,
                        account: account,
                        remoteInterface: remoteInterface,
                        taskHandler: taskHandler,
                        logger: logger
                    )
                }
            }

            for await checked in group {
                kept += checked.kept
                undecided += checked.undecided
            }
        }

        guard !isCancelled() else {
            return nil
        }

        let notMoved = Set((kept + undecided).map(\.itemIdentifier))
        let movedOcIds = Set(candidates.filter { !notMoved.contains($0.itemIdentifier) }.map(\.ocId))
        kept += undecided.filter { movedOcIds.contains($0.ocId) }
        let deferredOcIds = Set(undecided.map(\.ocId)).subtracting(movedOcIds)
        let deferred = listedItems.filter { listed in
            deferredOcIds.contains(listed.ocId) && !stored.contains { isListed(listed, at: $0) }
        }

        for listed in deferred {
            logger.info("Left a listed item to the next listing because another row of it could not be checked.", [.item: listed.ocId, .url: listed.serverUrl])
        }

        return (kept, listedWithoutStoredRow, deferred)
    }

    ///
    /// The rows among `storedItems`, all stored below `storedParentPath`, which the server still lists there.
    ///
    /// - Parameter rowPerMount: Whether the domain has a row per mount. A row is then kept only where the server lists its item at the stored location, because the same item under another name in that folder can be a mount of its own, and a read which fails for any reason but the absence of what was read leaves every row undecided, so that no row moves on a transient failure.
    /// - Returns: The rows the server still lists at their stored location, and the rows whose check could not tell.
    ///
    private static func itemsStillListed(
        among storedItems: [SendableItemMetadata],
        storedAt storedParentPath: String,
        rowPerMount: Bool,
        account: Account,
        remoteInterface: RemoteInterface,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void,
        logger: FileProviderLogger
    ) async -> (kept: [SendableItemMetadata], undecided: [SendableItemMetadata]) {
        // A single item is read on its own, so a large stored parent is not downloaded on every listing.
        let checksSingleItem = storedItems.count == 1
        let checkedPath = checksSingleItem ? storedItems[0].remotePath() : storedParentPath
        let (listedAtStoredLocation, error) = await listedItems(
            at: checkedPath,
            depth: checksSingleItem ? .target : .targetAndDirectChildren,
            account: account,
            remoteInterface: remoteInterface,
            taskHandler: taskHandler
        )

        guard error == .success else {
            // Only a failure which may pass leaves the decision to a later listing; a location the account cannot read any more counts as moved.
            if rowPerMount, error.isCouldntConnectError || error.errorCode >= 500 {
                logger.info("Could not tell whether items are still at their stored path because it could not be read.", [.url: checkedPath, .error: error])
                return ([], storedItems)
            }

            logger.info("Treated items as moved because their stored location could not be read.", [.url: checkedPath, .error: error])
            return ([], [])
        }

        let listedByOcId = Dictionary(grouping: listedAtStoredLocation, by: \.ocId)
        let kept = storedItems.filter { stored in
            listedByOcId[stored.ocId]?.contains { !rowPerMount || isListed($0, at: stored) } == true
        }

        for stored in kept {
            logger.info("Kept an item at its stored path because the server still lists it there.", [.item: stored.itemIdentifier, .url: storedParentPath])
        }

        return (kept, [])
    }

    /// Whether the server lists `listed` as the item of `stored` at its stored location.
    private static func isListed(_ listed: NKFile, at stored: SendableItemMetadata) -> Bool {
        listed.ocId == stored.ocId
            && listed.serverUrl.precomposedStringWithCanonicalMapping == stored.serverUrl.precomposedStringWithCanonicalMapping
            && listed.fileName.precomposedStringWithCanonicalMapping == stored.fileName.precomposedStringWithCanonicalMapping
    }

    /// Accept exactly one result with a nonempty item ID and a matching account and path.
    private static func exactTargetMetadata(in files: [NKFile], at path: String, account: Account) -> SendableItemMetadata? {
        guard files.count == 1,
              let target = files.first?.toItemMetadata(),
              target.account == account.ncKitAccount,
              !target.ocId.isEmpty,
              account.davResponseForms(of: path).contains(where: { target.hasSameRemotePath(as: $0) })
        else { return nil }
        return target
    }

    /// Confirm the item at a path with a depth-zero DAV read without saving the result.
    ///
    /// - Parameter sourceMetadata: Allows the account to validate a stored URL whose path was normalized by the DAV parser.
    /// - Returns: The verified item, the server error, or `.invalidData` when the URL or response cannot be verified.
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

    /// The items the server lists at `remotePath` to the given depth, or the error of the read.
    static func listedItems(
        at remotePath: String,
        depth: EnumerateDepth,
        account: Account,
        remoteInterface: RemoteInterface,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void = { _ in }
    ) async -> (items: [NKFile], error: NKError) {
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

        return (files, error)
    }
}
