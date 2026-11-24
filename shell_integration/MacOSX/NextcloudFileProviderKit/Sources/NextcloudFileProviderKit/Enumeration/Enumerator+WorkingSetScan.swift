//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation

///
/// How many working-set scan reads, and separately how many stored-path checks of one listing, may be in flight at once, equal to NextcloudKit's default per-host connection limit on the data session that downloads and uploads share.
///
let workingSetScanConcurrency = 6

///
/// Working-set change derivation. Because a change notification only ever signals `.workingSet`,
/// this is the path that drives remote changes into the framework for items the system tracks
/// (visited folders and downloaded files) and the subtrees they reach.
///
extension Enumerator {
    ///
    /// Derive and report the working-set changes since `date`.
    ///
    /// Combines the changes discovered by scanning the materialised items directly against the
    /// server (``scanMaterialisedItemsForRemoteChanges()``) with the pending local changes
    /// re-derived from the database (``FilesDatabaseManager/pendingWorkingSetChanges(since:)``). The
    /// server scan is what surfaces remote changes the database-only reconstruction misses:
    /// non-materialised items, and items whose own parent directory did not itself change.
    ///
    func enumerateWorkingSetChanges(
        for observer: NSFileProviderChangeObserver, since date: Date, anchor: NSFileProviderSyncAnchor
    ) {
        logger.debug("Enumerating changes in working set.", [.account: account])

        let anchorKey = String(data: anchor.rawValue, encoding: .utf8) ?? ""

        Task {
            // Derive the change set once per drain sequence. The scan is destructive — it persists its
            // discoveries to the database as it recurses — so on the framework's moreComing
            // re-invocations we must drain the buffer rather than re-derive, or every change beyond the
            // first batch is silently dropped.
            let isPrimed = readDeliveryState(reportingTo: observer) {
                try changeBuffer.isPrimed(forKey: anchorKey)
            }

            guard let isPrimed else {
                return
            }

            if !isPrimed {
                // A re-invocation under a *different* anchor is a fresh enumeration; drop any stale
                // remainder before deriving anew.
                changeBuffer.reset()
                logger.debug("Working-set change buffer not primed for anchor \(anchorKey); deriving changes.", [.account: account])

                let serverChanges = await scanMaterialisedItemsForRemoteChanges()
                // A failed local read is treated like a failed server scan: the incoming anchor is kept so the changes are retried on the next signal.
                let localChanges = dbManager.pendingWorkingSetChanges(since: date)
                let pendingLocalChanges = localChanges ?? ([], [])
                let hadFailure = serverChanges.hadFailure || localChanges == nil

                let changes = ChangeSet(
                    mergingUpdated: [serverChanges.updated, pendingLocalChanges.updated],
                    deleted: [serverChanges.deleted, pendingLocalChanges.deleted]
                )

                // Sort created+updated by remote-path length (ascending) so parent directories are
                // reported before their children. Draining the single combined list front-to-back
                // preserves this across batches; without it macOS may create a rename-destination folder
                // to house a child before it processes the parent rename, briefly leaving both the old
                // and new folder names on disk.
                // Paths of equal length are ordered by path, so the order does not depend on which scan read finished first.
                let sortedUpdated = changes.createdAndUpdated
                    .sorted { ($0.remotePath().count, $0.remotePath()) < ($1.remotePath().count, $1.remotePath()) }

                let finalAnchor = hadFailure ? anchor : currentAnchor
                changeBuffer.prime(
                    key: anchorKey,
                    finalAnchorRawValue: finalAnchor.rawValue,
                    updated: sortedUpdated,
                    deleted: changes.deleted,
                    incomplete: hadFailure
                )
            }

            // Intermediate batches use continuation anchors. If the scan was incomplete, keep the
            // incoming anchor for the final batch so missed changes are retried on the next signal.
            let incomplete = readDeliveryState(reportingTo: observer) {
                try changeBuffer.isPrimedIncomplete()
            }

            guard let incomplete else {
                return
            }

            let finalAnchor = incomplete ? anchor : currentAnchor
            drainChangeBuffer(
                for: observer,
                finalAnchor: finalAnchor,
                suggested: observer.suggestedBatchSize
            )
        }
    }

    ///
    /// Scan the materialised items (and any changed subtrees they reveal) on the server, persist the
    /// discovered changes to the database, and return them.
    ///
    /// The returned changes are reported to the working-set change observer directly. Relying on
    /// ``FilesDatabaseManager/pendingWorkingSetChanges(since:)`` alone to re-derive the report from
    /// the database loses changes to non-materialised items and to items in subtrees whose own parent
    /// directory did not change, because that reconstruction is gated on the materialised set and
    /// `syncTime`.
    ///
    /// - Returns: The discovered creations and updates (combined into `updated`) and the items that
    ///   were marked deleted.
    ///
    func scanMaterialisedItemsForRemoteChanges() async -> (
        updated: [SendableItemMetadata], deleted: [SendableItemMetadata], hadFailure: Bool
    ) {
        logger.debug("Checking materialised items for changes on the server...")

        defer {
            logger.debug("Completed checking materialised items for changes on the server.")
        }

        // Trashed rows are excluded because trashing moves `serverUrl` to the trashbin without
        // setting `deleted`, and the ordinary DAV path 404s there — which the scan reads as a
        // deletion of the row trash reconciliation needs.
        // Unlike when enumerating items we can't progressively enumerate items as we need to
        // wait to see which items are truly deleted and which have just been moved elsewhere.
        // Visited folders and downloaded files. Sort in terms of their remote URLs.
        // This way we ensure we visit parent folders before their children.
        // A failed read counts as a read failure of the whole scan, so the sync point does not advance past changes this pass could not see.
        let storedMaterialisedItems = dbManager.materialisedItemMetadatas(account: account.ncKitAccount)
        let materialisedItems = (storedMaterialisedItems ?? [])
            .filter { !$0.deleted && !$0.isTrashed && !$0.isAtHoldingPath }
            .sorted { $0.remotePath().count < $1.remotePath().count }

        var accumulatedCreations = [SendableItemMetadata]()
        var accumulatedUpdates = [SendableItemMetadata]()
        var accumulatedDeletions = [SendableItemMetadata]()
        var scannedItemIds = Set<String>()
        // Track read failures so one unreadable folder no longer aborts the whole scan (see the
        // read-error branch below). `hadReadFailure` is returned to the caller so it can avoid
        // advancing the working-set sync point past changes this pass could not discover.
        var hadReadFailure = storedMaterialisedItems == nil
        var failedItemIds = Set<String>()
        var failedDirectories = [SendableItemMetadata]()
        var notFoundOcIds = Set<String>()

        // Reads are issued in waves by remote-path depth, so a directory's read is merged before the deeper items it covers are read.
        func remotePathDepth(_ metadata: SendableItemMetadata) -> Int {
            metadata.remotePath().count(where: { $0 == "/" })
        }

        // Work queue seeded with the materialised items. A changed child directory discovered while
        // scanning is appended ONLY when its subtree actually contains a materialised item or the
        // directory is pinned, so its changed descendants are visited too — otherwise a depth-1 read of
        // a visited folder surfaces the changed subdirectory but never the changed items inside it. A
        // changed, unpinned subdirectory whose subtree holds nothing materialised is NOT enqueued:
        // nothing inside it is part of the working set, so there is nothing to keep in sync, and its
        // contents are read lazily when the user navigates into it. Without that bound a single working-set signal on a sparse / freshly
        // activated domain triggers a full recursive PROPFIND of every changed branch down to its
        // leaves (every never-enumerated descendant looks "new"), hammering the server. Unchanged
        // subtrees are likewise never enqueued, so the "skip unchanged directories" optimisation holds.
        var scanQueue = Dictionary(grouping: materialisedItems, by: remotePathDepth)
        var enqueuedDirectoryIds = Set(materialisedItems.filter(\.directory).map(\.ocId))

        // Items a successful read listed, which exist on the server whatever their own read at an older path returned.
        var listedOcIds = Set<String>()

        while let waveDepth = scanQueue.keys.min() {
            let wave = scanQueue.removeValue(forKey: waveDepth) ?? []

            let toRead = wave.filter { candidate in
                guard !scannedItemIds.contains(candidate.ocId) else { return false }
                guard isLockFileName(candidate.fileName) == false else {
                    // Skip server requests for locally created lock files.
                    // They are not synchronised to the server for real.
                    // Thus they can be expected not to be found there.
                    // That would also cause their local deletion due to synchronisation logic.
                    logger.debug("Skipping materialised item in working set check because the name hints a lock file.", [.item: candidate, .name: candidate.name])
                    return false
                }
                return true
            }

            guard !toRead.isEmpty else { continue }

            await concurrentlyReadForWorkingSetScan(toRead) { itemToScan, readResult in
                // A sibling merged earlier in this wave covers this item when the server moved it into that sibling or onto its path.
                guard !scannedItemIds.contains(itemToScan.ocId) else { return }

                let itemRemoteUrl = itemToScan.remotePath()
                let changes = readResult.changes ?? ChangeSet()

                if readResult.error?.errorCode == 404 {
                    accumulatedDeletions.append(itemToScan)
                    notFoundOcIds.insert(itemToScan.ocId)
                    scannedItemIds.insert(itemToScan.ocId)
                    // Children are not marked deleted here — they may have moved with their parent.
                    logger.debug("Parent returned 404; children will be checked individually.", [.url: itemRemoteUrl])
                } else if let readError = readResult.error, readError != .success {
                    // A single unreadable folder must NOT abort discovery for the rest of the working set.
                    // The queue is sorted parent-first, so the account root and top-level folders (e.g. a
                    // very large "Talk" whose depth-1 PROPFIND times out) are scanned first; a `break` here
                    // meant one early failure silently stalled ALL remote-change propagation for every other
                    // folder — the "files uploaded on the web never appear" bug. Skip only the failing item
                    // (it is retried on the next scan) and keep scanning the remainder.
                    // See nextcloud/desktop#10442.
                    logger.error(
                        "Read of materialised item failed during working-set scan; skipping it and continuing with the rest of the working set.",
                        [.error: readError, .url: itemRemoteUrl]
                    )
                    hadReadFailure = true
                    failedItemIds.insert(itemToScan.ocId)
                    if itemToScan.directory {
                        failedDirectories.append(itemToScan)
                    }
                    scannedItemIds.insert(itemToScan.ocId)
                    return
                } else {
                    accumulatedDeletions += changes.deleted
                    accumulatedUpdates += changes.updated
                    accumulatedCreations += changes.created

                    // Reading a directory's children does not by itself require scanning each child's own
                    // children. Track which children this read has already accounted for.
                    var childrenCoveredByThisRead = Set<String>()

                    if let readItems = readResult.metadatas, let readTarget = readItems.first {
                        listedOcIds.formUnion(readItems.map(\.ocId))
                        scannedItemIds.insert(readTarget.ocId)

                        if readItems.count > 1 {
                            childrenCoveredByThisRead.formUnion(readItems[1...].filter { !$0.directory }.map(\.ocId))
                        }

                        if readItems.count > 1 {
                            let childDirectories = readItems[1...].filter(\.directory)
                            let changedChildOcIds = Set(changes.updated.map(\.ocId))
                                .union(changes.created.map(\.ocId))

                            for childDirectory in childDirectories {
                                // A changed child directory is scanned so its changed descendants are
                                // discovered, even when the directory itself is not materialised — but
                                // only when the working set actually tracks something inside it, i.e. it
                                // has a materialised descendant (a visited subfolder or a downloaded file),
                                // or when it is pinned, because "Always keep downloaded" asks for the whole
                                // subtree. Any other changed-but-unmaterialised subtree is never crawled
                                // here: nothing in it is cached locally, so its contents are read lazily on
                                // navigation rather than walked now (which on a sparse domain would recurse
                                // into entire never-visited subtrees). Its own change is still reported
                                // above via `accumulatedUpdates` / `accumulatedCreations`.
                                if changedChildOcIds.contains(childDirectory.ocId) {
                                    let childPath = childDirectory.remotePath()
                                    let childHasMaterialisedDescendant = materialisedItems.contains {
                                        $0.ocId != childDirectory.ocId
                                            && ($0.hasSameRemotePath(as: childPath)
                                                || $0.isDescendant(of: childPath))
                                    }
                                    // The pin is read from the stored row because the read applies the parent's pin to its own copy.
                                    let childIsPinned = dbManager
                                        .itemMetadata(ocId: childDirectory.ocId)?
                                        .keepDownloaded == true

                                    if childHasMaterialisedDescendant || childIsPinned,
                                       enqueuedDirectoryIds.insert(childDirectory.ocId).inserted
                                    {
                                        scanQueue[remotePathDepth(childDirectory), default: []].append(childDirectory)
                                    }
                                    continue
                                }

                                // Only skip unchanged child directories with no materialised descendants.
                                // Lock changes don't propagate etags, so dirs with visible children must be enumerated.
                                guard let localItem = materialisedItems.first(
                                    where: { $0.ocId == childDirectory.ocId }
                                ), localItem.isInSameDatabaseStoreableRemoteState(childDirectory) else {
                                    continue
                                }

                                let hasMaterialisedDescendants = materialisedItems.contains {
                                    $0.ocId != localItem.ocId
                                        && $0.isDescendant(of: localItem.remotePath())
                                }

                                if !hasMaterialisedDescendants {
                                    childrenCoveredByThisRead.insert(childDirectory.ocId)
                                }
                            }
                        }

                        childrenCoveredByThisRead.formUnion(changes.deleted.map(\.ocId))
                    }

                    scannedItemIds.formUnion(childrenCoveredByThisRead)
                }
            }
        }

        // Catches moves across directories: items found at a new location (updated or new)
        // should not be marked deleted at the old location.
        let survivingOcIds = Set(accumulatedUpdates.map(\.ocId))
            .union(accumulatedCreations.map(\.ocId))
            .union(listedOcIds)

        accumulatedDeletions.removeAll { survivingOcIds.contains($0.ocId) }

        // A failed ancestor listing could have missed a rename. Retry a 404 and its missing descendants together.
        let deferredDirectoryPaths = accumulatedDeletions.compactMap { item -> String? in
            guard item.directory,
                  notFoundOcIds.contains(item.ocId),
                  failedDirectories.contains(where: { item.isDescendant(of: $0.remotePath()) })
            else { return nil }

            return item.remotePath()
        }
        accumulatedDeletions.removeAll { item in
            notFoundOcIds.contains(item.ocId)
                && deferredDirectoryPaths.contains { item.hasSameRemotePath(as: $0) || item.isDescendant(of: $0) }
        }

        var reportedDeletions = [SendableItemMetadata]()
        var reportedDeletionIds = Set<String>()
        for deletedMetadata in accumulatedDeletions {
            guard !reportedDeletionIds.contains(deletedMetadata.ocId) else { continue }

            // Check and write in one transaction, so a move that commits in between is not overwritten.
            let marked = dbManager.write("Could not mark item deleted.", [.item: deletedMetadata.ocId]) { db -> [SendableItemMetadata] in
                let current = try dbManager.itemMetadata(ocId: deletedMetadata.ocId, in: db)?.metadata
                let metadata = current ?? deletedMetadata

                if try dbManager.mustKeepForPendingUpload(metadata, in: db) {
                    logger.info("Skipping deletion because an upload is pending.", [.item: deletedMetadata.ocId])
                    return []
                }

                // A move that reached the database during the scan makes a 404 about the old path, not the item.
                if let current,
                   notFoundOcIds.contains(deletedMetadata.ocId) || !current.deleted,
                   !current.hasSameLocation(as: deletedMetadata)
                {
                    logger.debug("Ignoring deletion of an item that has since moved.", [.item: deletedMetadata.ocId])
                    return []
                }

                // Placeholders have no individual scan. Use their locations after all reads have had a chance to discover moves.
                var deletions = [metadata]
                if metadata.directory {
                    let descendants = try dbManager.deletableDescendants(of: metadata, in: db)
                    let failedSubdirectoryPaths = failedDirectories.filter {
                        $0.isDescendant(of: metadata.remotePath())
                    }.map { $0.remotePath() }
                    deletions += descendants.filter { child in
                        let isMaterialised = child.directory ? child.visitedDirectory : child.downloaded
                        return !isMaterialised
                            && !reportedDeletionIds.contains(child.ocId)
                            && !survivingOcIds.contains(child.ocId)
                            && !failedItemIds.contains(child.ocId)
                            && !failedSubdirectoryPaths.contains { child.isDescendant(of: $0) }
                    }.map(\.metadata)
                }

                let syncTime = Date()
                return try deletions.map { metadata in
                    var deleteMarked = metadata
                    deleteMarked.deleted = true
                    deleteMarked.syncTime = syncTime
                    try dbManager.insertItemMetadata(deleteMarked, in: db)
                    return deleteMarked
                }
            }

            guard let marked else {
                hadReadFailure = true
                continue
            }

            reportedDeletions += marked
            reportedDeletionIds.formUnion(marked.map(\.ocId))
        }

        // Deduplicate the discovered new/updated metadata by ocId, preserving order.
        var seenUpdatedOcIds = Set<String>()
        let firstCopies = (accumulatedCreations + accumulatedUpdates).filter {
            seenUpdatedOcIds.insert($0.ocId).inserted
        }

        // Each read reports rows as stored after it, so a row that a later read moved again or deleted is reported as it is stored now.
        let storedRows = dbManager.itemMetadatas(ocIds: firstCopies.map(\.ocId))
        var discoveredUpdates = [SendableItemMetadata]()
        for copy in firstCopies {
            let stored: SendableItemMetadata

            if let storedRows {
                // A row missing since its read was removed meanwhile or never written, so it is not reported and the scan counts as incomplete.
                guard let row = storedRows[copy.ocId] else {
                    hadReadFailure = true
                    continue
                }

                stored = row
            } else {
                stored = copy
            }

            if stored.deleted {
                reportedDeletions.append(stored)
            } else {
                discoveredUpdates.append(stored)
            }
        }

        if discoveredUpdates.isEmpty, reportedDeletions.isEmpty {
            logger.info("No remote changes found in materialised items.")
        }

        if hadReadFailure {
            logger.error(
                "Working-set remote-change scan was incomplete: \(failedItemIds.count) item(s) could not be read and were skipped; their changes will be retried on the next scan. Not advancing the working-set sync point past the undiscovered changes.",
                [.account: account]
            )
        }

        return (updated: discoveredUpdates, deleted: reportedDeletions, hadFailure: hadReadFailure)
    }

    /// Read `items` from the server, at most ``workingSetScanConcurrency`` at a time, handing each result to `merge` as it arrives.
    private func concurrentlyReadForWorkingSetScan(
        _ items: [SendableItemMetadata],
        merge: (SendableItemMetadata, RemoteReadResult) -> Void
    ) async {
        await withTaskGroup(of: (SendableItemMetadata, RemoteReadResult).self) { group in
            for (index, item) in items.enumerated() {
                if index >= workingSetScanConcurrency, let (readItem, result) = await group.next() {
                    merge(readItem, result)
                }

                group.addTask {
                    let result = await Enumerator.readServerUrl(
                        item.remotePath(),
                        account: self.account,
                        sourceMetadata: item,
                        remoteInterface: self.remoteInterface,
                        dbManager: self.dbManager,
                        depth: item.directory ? .targetAndDirectChildren : .target,
                        log: self.logger.log
                    )
                    return (item, result)
                }
            }

            for await (readItem, result) in group {
                merge(readItem, result)
            }
        }
    }
}
