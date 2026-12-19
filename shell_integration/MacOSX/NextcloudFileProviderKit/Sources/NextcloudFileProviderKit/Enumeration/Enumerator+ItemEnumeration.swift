//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import CryptoKit
@preconcurrency import FileProvider
import NextcloudCapabilitiesKit
import NextcloudKit

///
/// Full item enumeration (`NSFileProviderEnumerator.enumerateItems`) for the working set and for a
/// regular directory container. The trash container is handled in ``Enumerator`` (Trash) and remote
/// change derivation in ``Enumerator`` (ChangeEnumeration) / (WorkingSetScan).
///
extension Enumerator {
    ///
    /// Enumerate the working set: the items the system keeps track of, i.e. visited folders and
    /// downloaded files, read straight from the local database.
    ///
    func enumerateWorkingSetItems(
        for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage
    ) {
        logger.info("Upcoming enumeration is of working set.")

        // Visited folders and downloaded files, read straight from the local database. The materialised
        // set can be large, so report it one page at a time to stay under the framework's per-page limit.
        // Sort by a stable key (ocId) so the offset cursor stays consistent across the paginated
        // re-invocations the framework drives; the read itself is non-destructive, so re-reading and
        // slicing on each page needs no cross-call buffer.
        guard let storedMaterialisedItems = dbManager.materialisedItemMetadatas(account: account.ncKitAccount) else {
            // Reporting nothing would tell the framework the working set is empty; the framework asks again later.
            logger.error("Could not read the materialized items. Finishing the enumeration with an error.", [.account: account.ncKitAccount])
            observer.finishEnumeratingWithError(NSFileProviderError(.cannotSynchronize))
            return
        }

        let materialisedItems = storedMaterialisedItems
            .filter { !$0.deleted }
            .sorted { $0.ocId < $1.ocId }

        let offset = Self.itemPageOffset(from: page)
        let pageSize = effectiveBatchSize(suggested: observer.suggestedPageSize)
        let start = min(offset, materialisedItems.count)
        let end = min(start + pageSize, materialisedItems.count)
        let pageItems = Array(materialisedItems[start ..< end])
        let nextPage = end < materialisedItems.count ? Self.itemPage(forOffset: end) : nil

        logger.debug(
            "Enumerating working-set items page. offset: \(offset), pageSize: \(pageSize), pageItems: \(pageItems.count), totalMaterialised: \(materialisedItems.count), hasNextPage: \(nextPage != nil)",
            [.account: account.ncKitAccount]
        )

        completeEnumerationObserver(observer, nextPage: nextPage, itemMetadatas: pageItems)
    }

    ///
    /// Enumerate the direct children of a regular directory container by reading it from the server,
    /// paginating when the server supports it.
    ///
    /// - Note: On servers older than Nextcloud 31 the read is not server-paginated and all direct
    ///   children are reported in one page. A single directory with more than ~100× the suggested page
    ///   size of *direct* children could in theory still hit the framework's per-page limit there. This
    ///   is left unhandled for now: the supported (Nextcloud 31+) path paginates, and the working-set
    ///   item path — the realistic large-listing case — is paged in ``enumerateWorkingSetItems(for:startingAt:)``.
    ///
    func enumerateContainerItems(
        for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage
    ) {
        guard serverUrl != "" else {
            logger.error("Enumerator has empty serverUrl - cannot enumerate that!", [.item: enumeratedItemIdentifier])

            let error = NSError.fileProviderErrorForNonExistentItem(withIdentifier: enumeratedItemIdentifier)
            observer.finishEnumeratingWithError(error)
            return
        }

        logger.debug("Enumerating page: \(String(data: page.rawValue, encoding: .utf8) ?? "")", [.account: account.ncKitAccount, .url: serverUrl])

        let cursor = paginationCursor(from: page)
        guard cursor.conflictCopyScope == nil || cursor.conflictCopyScope == conflictCopyPageScope,
              cursor.index == 0 || cursor.conflictCopyScope != nil
        else {
            observer.finishEnumeratingWithError(NSFileProviderError(.pageExpired))
            return
        }
        let startsListing = cursor.index == 0 && cursor.conflictCopyScope == nil
        let requestedGeneration = startsListing ? nil : cursor.generation
        let acceptedGeneration = itemEnumerationGeneration.withLock { current -> UUID? in
            if startsListing || current == nil {
                current = requestedGeneration ?? UUID()
            }
            return requestedGeneration == nil || requestedGeneration == current ? current : nil
        }
        guard let generation = acceptedGeneration else {
            observer.finishEnumeratingWithError(NSFileProviderError(.pageExpired))
            return
        }
        // A request already handed to a replacement enumerator can still be delivered without marking it.
        let wasInvalidated = invalidation.isSet
        let isCancelled: @Sendable () -> Bool = { [invalidation, itemEnumerationGeneration] in
            Task.isCancelled
                || (!wasInvalidated && invalidation.isSet)
                || itemEnumerationGeneration.withLock { $0 != generation }
        }
        let expectedParentIdentifier = enumeratedItemMetadata?.directory == false ? nil : enumeratedItemIdentifier
        let conflictCopyListingStartedAt = cursor.conflictCopyListingStartedAt ?? cursor.startedAt ?? Date()
        if let afterCopy = cursor.conflictCopiesAfter {
            Task {
                _ = await enumerateLocalConflictCopies(
                    for: observer,
                    after: afterCopy,
                    listingStartedAt: conflictCopyListingStartedAt,
                    generation: generation,
                    isCancelled: isCancelled
                )
            }
            return
        }
        Task {
            // Bound the synchronous page work (cursor decode + capabilities + network + convert +
            // persist) for a trace, and record its wall-clock for the JSONL fallback. The `defer` ends
            // the interval on every exit — including the error returns below — so no interval dangles.
            // The trailing observer conversion/report runs in a detached Task and is captured by the
            // separate `ToFileProviderItems` / `ObserverReport` signposts.
            let signposter = EnumerationSignposter.signposter
            let pageWorkState = signposter.beginInterval(
                "EnumeratePageWork",
                id: signposter.makeSignpostID(),
                "serverUrl=\(self.serverUrl, privacy: .public)"
            )
            defer { signposter.endInterval("EnumeratePageWork", pageWorkState) }
            let pageWorkClock = ContinuousClock()
            let pageWorkStart = pageWorkClock.now

            guard !isCancelled(), startsListing || storesDirectoryAtListedPath() else {
                observer.finishEnumeratingWithError(NSFileProviderError(.pageExpired))
                return
            }
            // Read before the first page records the visit.
            let visitsForTheFirstTime = cursor.index == 0 && dbManager.itemMetadata(enumeratedItemIdentifier)?.visitedDirectory == false
            // Read before the listing start, so the last page notices a correction at any point after it.
            let syncTimeCorrection = cursor.index == 0 ? dbManager.syncTimeCorrection : cursor.syncTimeCorrection
            // Rows a page writes carry a `syncTime` no earlier than this moment, so the last page can tell the children no page returned. A continuation from a build which did not record it reconciles nothing. Neither does one which finds the clock set back to before it: the store sets stamps from the future back to the current time, those of the earlier pages included, and the remaining pages stamp none from the future.
            var listingStart: Date? = cursor.index == 0 ? Date() : cursor.startedAt
            if let start = listingStart, start > Date() {
                logger.info("Concluding no deletion: the clock was set back to before the listing started.", [.url: serverUrl])
                listingStart = nil
            }

            // Check server version to determine if pagination should be enabled.
            // Pagination was fixed in Nextcloud 31 (server bug: https://github.com/nextcloud/server/issues/53674)
            // For older servers, we fall back to non-paginated requests.
            // Note: currentCapabilities uses RetrievedCapabilitiesActor which caches capabilities
            // for 30 minutes, so this call is efficient and doesn't make a network request on every enumeration.
            let (_, capabilities, _, _) = await remoteInterface.currentCapabilities(
                account: account
            )

            let serverMajorVersion = capabilities?.major ?? 0
            let supportsPagination = serverMajorVersion >= 31
            // Without the token, the server lists every page afresh.
            let reusesToken = capabilities.map(Self.servesIntactCachedPages) ?? false

            // Enable pagination by passing page settings if the server supports it.
            var pageSettings: (page: NSFileProviderPage?, index: Int, size: Int)? = supportsPagination ? (
                page: reusesToken && cursor.index > 0 ? cursor.page : nil,
                index: cursor.index,
                size: pageItemCount
            ) : nil

            func readPage(cachedSince: Date?) async -> RemoteReadResult {
                await Self.readServerUrl(
                    serverUrl,
                    pageSettings: pageSettings,
                    cachedSince: cachedSince,
                    listingStart: listingStart,
                    account: account,
                    sourceMetadata: enumeratedItemMetadata,
                    remoteInterface: remoteInterface,
                    dbManager: dbManager,
                    expectedDirectoryOcId: enumeratedItemMetadata?.directory == true ? enumeratedItemMetadata?.ocId : nil,
                    depth: .targetAndDirectChildren,
                    isCancelled: isCancelled,
                    persistDeletions: false,
                    log: logger.log
                )
            }

            var pageRequestedAt = Date()
            var readResult = await readPage(cachedSince: reusesToken ? cursor.listedAgainAt ?? cursor.startedAt : nil)

            // A server whose pagination cache lost rows of the result set answers a page cut from it with status 500 (nextcloud/server#62538). Without the token, the server lists the page afresh at the same offset.
            if pageSettings?.page != nil, readResult.error?.isInternalServerError == true {
                logger.info("Requesting the page again without the pagination token.", [.error: readResult.error, .url: serverUrl])
                pageSettings?.page = nil
                pageRequestedAt = Date()
                readResult = await readPage(cachedSince: nil)
            }

            let deferredThisPage = readResult.changes?.hasDeferredRemoteChanges == true
            let hasDeferredRemoteChanges = cursor.hasDeferredRemoteChanges || deferredThisPage
            if deferredThisPage {
                forgetReconciledAncestors(includingDirectory: true)
                changeNotificationInterface?.notifyChange()
            }
            guard !isCancelled(), startsListing || storesDirectoryAtListedPath() else {
                observer.finishEnumeratingWithError(NSFileProviderError(.pageExpired))
                return
            }
            let items = readResult.metadatas
            let readError = readResult.error
            var nextPage = readResult.nextPage

            guard readError == nil else {
                if readError == .staleRemoteRead {
                    if visitsForTheFirstTime, let directory = enumeratedItemMetadata, directory.directory {
                        await dbManager.perform {
                            guard !isCancelled() else { return }
                            $0.setMaterializationStates([(ocId: directory.ocId, downloaded: nil, visitedDirectory: true)])
                        }
                        forgetReconciledAncestors()
                    }
                    changeNotificationInterface?.notifyChange()
                }
                logger.error("Finishing enumeration for page with error.", [.account: self.account.ncKitAccount, .error: readError, .url: self.serverUrl])

                let error: Error = if !startsListing, readError?.isNotFoundError == true || readError == .invalidData {
                    NSFileProviderError(.pageExpired)
                } else {
                    readError?.fileProviderError(
                        handlingNoSuchItemErrorUsingItemIdentifier: self.enumeratedItemIdentifier
                    ) ?? NSFileProviderError(.cannotSynchronize)
                }
                observer.finishEnumeratingWithError(error)
                return
            }

            guard let items else {
                logger.error("Finishing enumeration with invalid metadata.", [.account: self.account.ncKitAccount, .url: self.serverUrl])
                observer.finishEnumeratingWithError(NSFileProviderError(.cannotSynchronize))
                return
            }

            // A follow-up page carries a token of its own only when the server could not serve it from the cache its first page created and listed the directory again, and one requested without the token is listed again anyway. Its pages then come from two listings and a child can fall between them, so the listing concludes nothing.
            let listedAgain = pageSettings?.page == nil || nextPage?.token.map { $0 != cursor.token } == true
            var listedAgainAt = cursor.listedAgainAt
            if cursor.index > 0, listedAgain {
                logger.info("Concluding no deletion: the server listed the directory again between pages.", [.url: serverUrl])
                listingStart = nil
                // Cached follow-up pages now come from the new listing, which began after this page was requested.
                listedAgainAt = pageRequestedAt
            }

            let serverItemTotal = nextPage?.total ?? cursor.total
            // Cached follow-up pages omit X-NC-Paginate-Total; keep it so the stop check below still fires.
            nextPage?.total = serverItemTotal

            // Counted as the server sent them: a second mount the read leaves out still filled the page. The target comes back on the first page only.
            let entriesReturned = readResult.entriesListed ?? items.count + (cursor.index == 0 ? 1 : 0)

            // A page the server did not fill is its own end-of-listing marker, and counting up to the total it reported
            // says the same thing. Absent either, a missing next page says only that this response carried no pagination
            // headers; the tail may still be there. Newer servers send a first page which the listing fills exactly without
            // pagination headers; it is the whole listing, but looks the same as a page whose headers were lost on the way,
            // so it concludes nothing either.
            var listingReachedTheEnd = entriesReturned < pageItemCount

            if let pendingPage = nextPage, let serverItemTotal, pendingPage.index * pageItemCount >= serverItemTotal {
                // Server will sometimes provide a valid next page data even though there are no
                // items to enumerate anymore
                logger.debug("No more items to enumerate, stopping paged enumeration.")
                nextPage = nil
                listingReachedTheEnd = true
            }

            // Every listing holds the directory itself on its first page, and pages short of the total the server reported lost entries on the way. A proxy's login page served with status 200 is read as a successful listing without a single entry.
            let answeredWithoutEntry = cursor.index == 0 && entriesReturned == 0
            let fellShortOfTheTotal = serverItemTotal.map { cursor.index * pageItemCount + entriesReturned < $0 } ?? false
            if answeredWithoutEntry || fellShortOfTheTotal {
                listingReachedTheEnd = false
            }
            let pageSummary = "page \(cursor.index) returned \(entriesReturned) of \(pageItemCount) entries, server total \(serverItemTotal.map(String.init) ?? "unknown")"

            // The system takes a finished listing for the whole container and drops the children it did not return, which the store keeps.
            if pageSettings != nil, answeredWithoutEntry || (nextPage == nil && fellShortOfTheTotal) {
                logger.error("Finishing enumeration with an error: the listing stopped before the end the server reported.", [.url: serverUrl, .name: pageSummary])
                if visitsForTheFirstTime {
                    forgetReconciledAncestors()
                }
                observer.finishEnumeratingWithError(NSFileProviderError(.cannotSynchronize))
                return
            }

            // The state the pages come from: the directory as the first page listed it, or what the token carried.
            let listingState = cursor.index == 0 ? readResult.listedRemoteState : cursor.remoteState
            nextPage?.startedAt = listingStart
            nextPage?.listedAgainAt = listedAgainAt
            nextPage?.remoteState = listingState
            nextPage?.generation = generation
            nextPage?.hasDeferredRemoteChanges = hasDeferredRemoteChanges ? true : nil
            nextPage?.syncTimeCorrection = syncTimeCorrection
            nextPage?.conflictCopyListingStartedAt = conflictCopyListingStartedAt
            nextPage?.conflictCopyScope = conflictCopyPageScope

            logger.info(
                """
                Finished reading page:
                    \(String(data: page.rawValue, encoding: .utf8) ?? "")
                    serverUrl: \(self.serverUrl)
                    for user: \(self.account.ncKitAccount).
                    Processed \(items.count) metadatas
                """
            )

            // A replacement may take the copy's old name, so deliver local copies before any DAV children.
            if pageSettings != nil || cursor.conflictCopyScope != nil {
                if startsListing {
                    if await enumerateLocalConflictCopies(
                        for: observer,
                        after: nil,
                        listingStartedAt: conflictCopyListingStartedAt,
                        generation: generation,
                        isCancelled: isCancelled
                    ) {
                        return
                    }
                } else {
                    do {
                        _ = try await localConflictCopies(after: "", listingStartedAt: conflictCopyListingStartedAt, limit: 0)
                    } catch {
                        observer.finishEnumeratingWithError(itemListingError(error, isCancelled: isCancelled()))
                        return
                    }
                }
            }

            // completeEnumerationObserver finishes on an already-encoded page, so serialise the server's
            // pagination cursor here (nil ends the enumeration). Each server page is already bounded by
            // pageItemCount, so it stays under the framework's per-page limit.
            let rawNextPage: NSFileProviderPage?
            do {
                if let nextPage {
                    let nextPageData = try JSONEncoder().encode(nextPage)
                    logger.info("Next page: \(String(data: nextPageData, encoding: .utf8) ?? "?").")
                    rawNextPage = NSFileProviderPage(nextPageData)
                } else {
                    rawNextPage = nil
                }
            } catch {
                if visitsForTheFirstTime {
                    forgetReconciledAncestors()
                }
                observer.finishEnumeratingWithError(itemListingError(error, isCancelled: isCancelled()))
                return
            }

            let pageWorkElapsed = pageWorkClock.now - pageWorkStart
            logger.performance(
                "PERF EnumeratePageWork items=\(items.count) page_work_s=\(pageWorkElapsed.fpSeconds) hasNextPage=\(rawNextPage != nil)",
                [.url: self.serverUrl]
            )

            // A few milliseconds of store work before the last page is handed over, so the observer's finish means the store is reconciled. Only a listing which compared the children with the stored rows reconciles: the depth-1 write did, a paginated listing only once its by-date drop ran.
            // The server saying that no page follows is what ends the listing here: a page which could not be encoded ends the enumeration too, but then nothing was compared.
            var reconciled = false
            if nextPage == nil,
               !hasDeferredRemoteChanges,
               storesDirectoryAtListedPath(),
               !isCancelled()
            {
                if pageSettings == nil {
                    reconciled = storesListedChildren(items) && reconcileEnumeratedDirectory(stateAtListingStart: listingState)
                } else if let listingStart {
                    // A listing which stopped short of the end compared nothing: it neither concludes a deletion nor
                    // reconciles the directory, because recording it would leave the scan skipping a directory whose
                    // tail no listing has seen.
                    if listingReachedTheEnd {
                        reconciled = dropChildrenNotListed(since: listingStart, syncTimeCorrection: syncTimeCorrection, isCancelled: isCancelled)
                            && !isCancelled()
                            && reconcileEnumeratedDirectory(stateAtListingStart: listingState)
                    } else {
                        logger.error(
                            "Concluding no deletion: the listing stopped before the end the server reported.",
                            [
                                .url: serverUrl,
                                .name: pageSummary
                            ]
                        )
                    }
                }
            }

            if visitsForTheFirstTime, !reconciled {
                forgetReconciledAncestors()
            }

            // A paged write returns the rows as stored; a depth-1 one returns the server's listing, so
            // the local state the write merged in is read back before the page reaches the system.
            let handedOver = pageSettings == nil
                ? await dbManager.perform { Self.storedRows(for: items, dbManager: $0) }
                : items
            let children = if pageSettings != nil {
                handedOver.filter { !$0.isPendingConflictCopy }
            } else if expectedParentIdentifier != nil, handedOver.first?.directory == true {
                Array(handedOver.dropFirst())
            } else {
                handedOver
            }

            completeEnumerationObserver(
                observer,
                nextPage: rawNextPage,
                itemMetadatas: cursor.conflictCopyScope == nil ? children : children.filter { !$0.isPendingConflictCopy },
                handleInvalidParent: expectedParentIdentifier == nil,
                expectedParentIdentifier: expectedParentIdentifier,
                isCancelled: isCancelled
            )
        }
    }

    private var conflictCopyPageScope: Data {
        let locator = "conflict-copy-prefix\0\(enumeratedItemIdentifier.rawValue)\0\(serverUrl)"
        return Data(SHA256.hash(data: Data(locator.utf8)))
    }

    private func conflictCopyPage(after ocId: String?, listingStartedAt: Date, generation: UUID) throws -> NSFileProviderPage {
        let cursor = EnumeratorPageResponse(
            conflictCopiesAfter: ocId,
            scope: conflictCopyPageScope,
            listingStartedAt: listingStartedAt,
            generation: generation
        )
        return try NSFileProviderPage(JSONEncoder().encode(cursor))
    }

    /// Read a local conflict-copy page. The database rejects it if a live copy changed since `listingStartedAt`.
    private func localConflictCopies(after ocId: String, listingStartedAt: Date, limit: Int) async throws -> [SendableItemMetadata] {
        let directoryOcId = enumeratedItemIdentifier.rawValue
        let path = serverUrl
        let result = await dbManager.perform { manager in
            Result {
                try manager.pendingConflictCopiesForEnumeration(
                    of: directoryOcId,
                    at: path,
                    after: ocId,
                    listingStartedAt: listingStartedAt,
                    limit: limit
                )
            }
        }
        return try result.get()
    }

    private func itemListingError(_ error: any Error, isCancelled: Bool) -> NSFileProviderError {
        NSFileProviderError(isCancelled || (error as? NKError) == .staleRemoteRead ? .pageExpired : .cannotSynchronize)
    }

    /// Report local conflict-copy pages before the server children so replacements can take their old names.
    ///
    /// - Parameters:
    ///   - observer: The observer that receives the page or its error.
    ///   - ocId: The last conflict-copy ID already reported, or `nil` to start the prefix.
    ///   - listingStartedAt: When the listing began, used to detect a live copy updated since then.
    ///   - generation: The generation carried into the next page.
    ///   - isCancelled: Whether this request has been cancelled or superseded.
    /// - Returns: `true` if this method handles the observer, including on error. `false` lets the caller report the first server page.
    private func enumerateLocalConflictCopies(
        for observer: NSFileProviderEnumerationObserver,
        after ocId: String?,
        listingStartedAt: Date,
        generation: UUID,
        isCancelled: @Sendable @escaping () -> Bool
    ) async -> Bool {
        let listingEnded: @Sendable () -> Bool = { isCancelled() || !self.storesDirectoryAtListedPath() }
        guard !listingEnded() else {
            observer.finishEnumeratingWithError(NSFileProviderError(.pageExpired))
            return true
        }
        do {
            let pageSize = max(1, min(pageItemCount, effectiveBatchSize(suggested: observer.suggestedPageSize)))
            let copies = try await localConflictCopies(after: ocId ?? "", listingStartedAt: listingStartedAt, limit: pageSize + 1)
            guard !copies.isEmpty || ocId != nil else { return false }
            let pageItems = Array(copies.prefix(pageSize))
            let nextCopy = copies.count > pageSize ? pageItems.last?.ocId : nil
            let nextPage = try conflictCopyPage(after: nextCopy, listingStartedAt: listingStartedAt, generation: generation)
            completeEnumerationObserver(
                observer,
                nextPage: nextPage,
                itemMetadatas: pageItems,
                handleInvalidParent: false,
                expectedParentIdentifier: enumeratedItemIdentifier,
                isCancelled: listingEnded
            )
        } catch {
            observer.finishEnumeratingWithError(itemListingError(error, isCancelled: listingEnded()))
        }
        return true
    }

    ///
    /// Decode the Nextcloud pagination cursor carried by an `NSFileProviderPage`.
    ///
    /// The framework's default initial pages are not valid Nextcloud pagination tokens, so they —
    /// and any page that fails to decode — map to a fresh first-page cursor `(index: 0, total: nil,
    /// page: nil, startedAt: nil, token: nil)`. A decoded continuation returns what it stored, the token
    /// the server issued among it, alongside the original page.
    ///
    private func paginationCursor(
        from page: NSFileProviderPage
    ) -> (
        index: Int,
        total: Int?,
        page: NSFileProviderPage?,
        startedAt: Date?,
        listedAgainAt: Date?,
        remoteState: String?,
        token: String?,
        generation: UUID?,
        hasDeferredRemoteChanges: Bool,
        syncTimeCorrection: UUID?,
        conflictCopyListingStartedAt: Date?,
        conflictCopiesAfter: String?,
        conflictCopyScope: Data?
    ) {
        guard page != NSFileProviderPage.initialPageSortedByName as NSFileProviderPage,
              page != NSFileProviderPage.initialPageSortedByDate as NSFileProviderPage
        else {
            return (0, nil, nil, nil, nil, nil, nil, nil, false, nil, nil, nil, nil)
        }

        guard let response = try? JSONDecoder().decode(EnumeratorPageResponse.self, from: page.rawValue) else {
            logger.error("Could not parse page")
            return (0, nil, nil, nil, nil, nil, nil, nil, false, nil, nil, nil, nil)
        }

        return (
            response.index,
            response.total,
            page,
            response.startedAt,
            response.listedAgainAt,
            response.remoteState,
            response.token,
            response.generation,
            response.hasDeferredRemoteChanges == true,
            response.syncTimeCorrection,
            response.conflictCopyListingStartedAt,
            response.conflictCopiesAfter,
            response.conflictCopyScope
        )
    }

    ///
    /// Record the enumerated directory as reconciled for the working-set scan when nothing below it is left for the scan to descend into.
    ///
    /// The listing the system asked for compared the directory's children with the stored rows, like a scan listing does. Deeper levels are covered by their own state and by the server's etag propagation, so the scan can skip the directory until its etag moves. Without this, every directory the system visits stays unreconciled until a change under its parent makes a pass list all of them at once.
    ///
    /// Only the directory listed is recorded, never an ancestor: an ancestor's stored etag may have been refreshed by a listing of its own parent without its children having been compared, and recording it would hide a change below it for good. Left to the scan as well: the root container, which is listed on every pass; a mount point, whose state the scan keeps as the parent lists it, with the permissions the server rewrites there; a directory whose stored state, ETag and permissions, is not the state its listing reported; and a directory with a child the scan would still descend into, that is a child which is visited or holds something materialised and whose state differs from its own reconciled state, or which has an external storage at or below it.
    ///
    /// - Parameter stateAtListingStart: The directory's state as the listing's first page reported it; `nil` for a continuation from a build which did not record it.
    /// - Returns: Whether the directory was recorded as reconciled.
    ///
    private func reconcileEnumeratedDirectory(stateAtListingStart: String?) -> Bool {
        guard !enumeratingSystemIdentifier,
              let directory = dbManager.itemMetadata(enumeratedItemIdentifier), directory.directory, !directory.deleted,
              let parent = storedParent(of: directory)
        else {
            return false
        }

        guard let stateAtListingStart, FilesDatabaseManager.scanRemoteState(of: directory) == stateAtListingStart else {
            logger.debug("Leaving a directory whose stored state is not the one its pages listed to the working-set scan.", [.item: directory.ocId, .url: serverUrl])
            return false
        }

        return reconcile(directory, listedBy: parent)
    }

    ///
    /// Forget the reconciled states of the ancestors of a directory visited for the first time, unless its own listing reconciled it.
    ///
    /// The visit brings the directory's subtree into the scope of the working-set scan, so an ancestor reconciled while the subtree was out of it no longer covers everything below. A listing which stops after its first page, as when the system does not ask for the next one, would otherwise leave the scan skipping the ancestors and never reading the rest.
    ///
    /// - Parameter includingDirectory: Also forget the listed directory when a page leaves changes for a complete listing.
    private func forgetReconciledAncestors(includingDirectory: Bool = false) {
        guard !enumeratingSystemIdentifier, let directory = dbManager.itemMetadata(enumeratedItemIdentifier) else {
            return
        }

        var ancestorOcIds: Set<String> = includingDirectory ? [directory.ocId] : []
        var ancestor = storedParent(of: directory)

        while let current = ancestor, current.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue, ancestorOcIds.insert(current.ocId).inserted {
            ancestor = storedParent(of: current)
        }

        dbManager.recordScannedRemoteStates([:], forgetting: ancestorOcIds)
    }

    ///
    /// Whether the directory is still stored at the path its pages were read from.
    ///
    /// Every page of the listing is requested at the enumerator's path, and a server answers the pages after the first from the cache of the listing the first one started. A directory moved meanwhile is stored elsewhere while its later pages still list its children at the old path, so neither the cleanup nor the reconciliation is about the children the store holds for it.
    ///
    private func storesDirectoryAtListedPath() -> Bool {
        if enumeratingSystemIdentifier {
            return true
        }
        guard let directory = dbManager.itemMetadata(enumeratedItemIdentifier),
              directory.directory,
              !directory.deleted,
              directory.hasSameRemotePath(as: serverUrl)
        else {
            logger.info("Concluding nothing: the directory moved while its pages were read.", [.item: enumeratedItemIdentifier, .url: serverUrl])
            return false
        }

        return true
    }

    ///
    /// Whether every child of a depth-1 listing is stored in the remote state listed.
    ///
    /// The depth-1 write leaves a child with a transfer in progress as it is, so its listed state reaches the store only with a later listing, which the scan has to make should the transfer end without it.
    ///
    /// - Parameter listing: The listing, the directory read first.
    ///
    private func storesListedChildren(_ listing: [SendableItemMetadata]) -> Bool {
        guard let stored = dbManager.itemMetadatas(ocIds: listing.map(\.ocId)) else {
            return false
        }

        guard listing.dropFirst().allSatisfy({ stored[$0.ocId]?.isInSameDatabaseStoreableRemoteState($0) == true }) else {
            logger.debug("Leaving a directory with a child its listing did not store to the working-set scan.", [.item: enumeratedItemIdentifier, .url: serverUrl])
            return false
        }

        return true
    }

    private func storedParent(of directory: SendableItemMetadata) -> SendableItemMetadata? {
        // The root container row is not addressed by its URL.
        if directory.serverUrl == account.davFilesUrl {
            return dbManager.itemMetadata(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue)
        }

        return dbManager.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: directory.serverUrl)
    }

    private func reconcile(_ directory: SendableItemMetadata, listedBy parent: SendableItemMetadata) -> Bool {
        guard parent.mountType == directory.mountType else {
            logger.debug("Leaving a mount point to the working-set scan.", [.item: directory.ocId, .url: directory.remotePath()])
            return false
        }

        let children = dbManager.immediateChildItems(directoryMetadata: directory).filter { $0.directory && !$0.deleted && !isLockFileName($0.fileName) }

        guard let reconciledStates = dbManager.scannedRemoteStates(ocIds: children.map(\.ocId)) else {
            return false
        }

        for child in children {
            let childPath = child.remotePath()
            let decision = ScanDescentDecision(
                child: child,
                holdsMaterialisedItem: dbManager.hasMaterialisedItem(below: childPath) ?? true,
                holdsExternalStorage: dbManager.hasExternalStorage(below: childPath) ?? true,
                reconciledState: reconciledStates[child.ocId]
            )

            if decision == .descend {
                logger.debug("Leaving a directory with a child the working-set scan has to list to the scan.", [.item: directory.ocId, .url: childPath])
                return false
            }
        }

        return dbManager.recordEnumeratedDirectoryState(FilesDatabaseManager.scanRemoteState(of: directory), of: directory)
    }

    ///
    /// Whether the server answers a follow-up page from the result set it cached for the first one with its folders still marked as collections.
    ///
    /// Releases before 31.0.11 and 32.0.2 drop the mark from cached pages, so their folders would be taken for files (nextcloud/server#53674, fixed by nextcloud/server#56035 and its backports nextcloud/server#56180 and nextcloud/server#56181).
    ///
    static func servesIntactCachedPages(_ capabilities: Capabilities) -> Bool {
        switch capabilities.major {
            case 31: (capabilities.minor, capabilities.patch) >= (0, 11)
            case 32: (capabilities.minor, capabilities.patch) >= (0, 2)
            default: capabilities.major > 32
        }
    }

    ///
    /// Tombstone the stored children a complete paginated listing did not return.
    ///
    /// A paginated listing writes each page as it arrives and cannot compare a page with the stored rows, unlike the depth-1 write of the other paths. The system drops the items the listing did not return from the container, and so does the store now, which otherwise would keep them as live, materialised rows.
    ///
    /// - Parameter syncTimeCorrection: The store's ``FilesDatabaseManager/syncTimeCorrection`` read before the listing started, `nil` for a continuation which did not record it.
    /// - Parameter isCancelled: Returns `true` when the listing was cancelled or superseded and deletion must stop.
    /// - Returns: Whether the stale children were tombstoned. Returns `false` if the write fails or is cancelled, the listing started later than now, or the store may have set stamps back since it started.
    private func dropChildrenNotListed(since listingStart: Date, syncTimeCorrection: UUID?, isCancelled: @Sendable @escaping () -> Bool) -> Bool {
        guard let dropped = dbManager.deleteChildrenNotListed(
            of: serverUrl,
            account: account.ncKitAccount,
            since: listingStart,
            syncTimeCorrection: syncTimeCorrection,
            expectedDirectoryOcId: enumeratedItemIdentifier.rawValue,
            isCancelled: isCancelled
        ) else {
            return false
        }

        if !dropped.isEmpty {
            logger.info("Tombstoned the children a paginated listing no longer returned.", [.url: serverUrl, .name: "\(dropped.count)"])
        }

        return true
    }

    ///
    /// The offset a client-paginated item enumeration should resume from.
    ///
    /// Used by the item paths that read the whole listing into memory and page over it locally (the
    /// working set; see ``enumerateWorkingSetItems(for:startingAt:)``). The cursor is the decimal offset
    /// encoded as UTF-8 — tiny (well under the 500-byte page limit) and never failing to encode. The
    /// framework's opaque initial pages, and anything that is not a non-negative decimal, map to offset `0`.
    ///
    static func itemPageOffset(from page: NSFileProviderPage) -> Int {
        guard page != NSFileProviderPage.initialPageSortedByName as NSFileProviderPage,
              page != NSFileProviderPage.initialPageSortedByDate as NSFileProviderPage,
              let text = String(data: page.rawValue, encoding: .utf8),
              let offset = Int(text), offset >= 0
        else {
            return 0
        }
        return offset
    }

    ///
    /// Encode a continuation page for a client-paginated item enumeration. Encoding a decimal offset
    /// cannot fail, so this never silently truncates the enumeration.
    ///
    static func itemPage(forOffset offset: Int) -> NSFileProviderPage {
        NSFileProviderPage(Data(String(offset).utf8))
    }
}
