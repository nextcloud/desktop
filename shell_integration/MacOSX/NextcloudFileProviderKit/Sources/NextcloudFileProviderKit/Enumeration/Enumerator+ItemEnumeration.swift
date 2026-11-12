//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import NextcloudKit

///
/// Full item enumeration (`NSFileProviderEnumerator.enumerateItems`) for the working set and for a
/// regular directory container. The trash container is handled in ``Enumerator`` (Trash) and remote
/// change derivation in ``Enumerator`` (ChangeEnumeration) / (WorkingSetScan).
///
extension Enumerator {
    ///
    /// Return the working-set snapshot of visited folders and downloaded files from the database.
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
        guard let workingSet = dbManager.materialisedItemMetadatas() else {
            logger.error("Could not read a complete working set. Finishing the enumeration with an error.", [.account: account.ncKitAccount])
            observer.finishEnumeratingWithError(NSFileProviderError(.cannotSynchronize))
            return
        }

        let materialisedItems = workingSet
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

    /// Read the complete directory before reporting any of its items.
    ///
    /// Finder continuations page through the same listing, even if the server changes between calls.
    func enumerateContainerItems(
        for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage
    ) {
        guard !serverUrl.isEmpty else {
            logger.error("Enumerator has empty serverUrl - cannot enumerate that!", [.item: enumeratedItemIdentifier])
            observer.finishEnumeratingWithError(NSError.fileProviderErrorForNonExistentItem(withIdentifier: enumeratedItemIdentifier))
            return
        }

        if page != NSFileProviderPage.initialPageSortedByName as NSFileProviderPage,
           page != NSFileProviderPage.initialPageSortedByDate as NSFileProviderPage
        {
            let fields = String(decoding: page.rawValue, as: UTF8.self).split(separator: "|", omittingEmptySubsequences: false)
            let snapshot = containerItemSnapshot.withLock { $0 }
            guard fields.count == 2,
                  let snapshot,
                  UUID(uuidString: String(fields[0])) == snapshot.id,
                  let offset = Int(fields[1]),
                  offset > 0,
                  offset < snapshot.items.count
            else {
                observer.finishEnumeratingWithError(NSFileProviderError(.pageExpired))
                return
            }

            reportContainerPage(observer, from: snapshot.items, id: snapshot.id, offset: offset)
            return
        }

        let id = UUID()
        containerItemSnapshot.withLock { $0 = (id, []) }
        runEnumerationTask { [self, serverUrl] in
            if let error = enumerationErrorIfStopped(staleAccountError: .cannotSynchronize) {
                observer.finishEnumeratingWithError(error)
                return
            }

            let signposter = EnumerationSignposter.signposter
            let pageWorkState = signposter.beginInterval(
                "EnumeratePageWork",
                id: signposter.makeSignpostID(),
                "serverUrl=\(serverUrl, privacy: .public)"
            )
            defer { signposter.endInterval("EnumeratePageWork", pageWorkState) }
            let start = ContinuousClock().now

            let result: RemoteReadResult = if enumeratedItemMetadata?.directory == false {
                await Self.readServerUrl(
                    serverUrl,
                    sourceMetadata: enumeratedItemMetadata,
                    remoteInterface: remoteInterface,
                    dbManager: dbManager,
                    log: logger.log
                )
            } else {
                await Self.readCompleteDirectory(
                    serverUrl,
                    sourceMetadata: enumeratedItemMetadata,
                    remoteInterface: remoteInterface,
                    dbManager: dbManager,
                    expectedDirectoryOcId: enumeratedItemMetadata?.ocId,
                    log: logger.log
                )
            }

            if let error = enumerationErrorIfStopped(staleAccountError: .cannotSynchronize) {
                observer.finishEnumeratingWithError(error)
                return
            }
            guard result.error == nil, let items = result.metadatas else {
                if result.error == .staleRemoteRead,
                   let directory = enumeratedItemMetadata,
                   directory.directory
                {
                    // A newly opened folder may contain the file the working set needs to find.
                    await dbManager.perform {
                        $0.setMaterializationStates([(ocId: directory.ocId, downloaded: nil, visitedDirectory: true)])
                    }
                    if let domain {
                        NSFileProviderManager(for: domain)?.signalEnumerator(for: .workingSet) { _ in }
                    }
                }
                logger.error("Could not read the enumeration target.", [.error: result.error, .url: serverUrl])
                let error = result.error?.fileProviderError(
                    handlingNoSuchItemErrorUsingItemIdentifier: enumeratedItemIdentifier
                ) ?? NSFileProviderError(.cannotSynchronize)
                observer.finishEnumeratingWithError(error)
                return
            }

            let saved = containerItemSnapshot.withLock { snapshot in
                guard snapshot?.id == id else { return false }
                snapshot = (id, items)
                return true
            }
            guard saved else {
                observer.finishEnumeratingWithError(NSFileProviderError(.pageExpired))
                return
            }

            let elapsed = ContinuousClock().now - start
            logger.performance(
                "PERF EnumeratePageWork items=\(items.count) page_work_s=\(elapsed.fpSeconds)",
                [.url: serverUrl]
            )
            reportContainerPage(observer, from: items, id: id, offset: 0)
        }
    }

    private func reportContainerPage(
        _ observer: NSFileProviderEnumerationObserver,
        from items: [SendableItemMetadata],
        id: UUID,
        offset: Int
    ) {
        let suggestedSize = observer.suggestedPageSize ?? 0
        let pageSize = effectiveBatchSize(suggested: suggestedSize > 0 ? suggestedSize : pageItemCount)
        let end = min(offset + pageSize, items.count)
        let nextPage = end < items.count ? NSFileProviderPage(Data("\(id.uuidString)|\(end)".utf8)) : nil
        completeEnumerationObserver(
            observer,
            nextPage: nextPage,
            itemMetadatas: Array(items[offset ..< end]),
            handleInvalidParent: enumeratedItemMetadata?.directory == false
        )
    }

    ///
    /// The offset a client-paginated item enumeration should resume from.
    ///
    /// Used by the working-set item enumeration, which re-reads the local database on each page.
    /// The cursor is the decimal offset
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
