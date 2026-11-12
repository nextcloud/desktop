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
            // The scan saves the changes once. Use the buffer to report any remaining batches.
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
                guard dbManager.isForCurrentDAVAccount() else {
                    observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
                    return
                }
                // A failed local read is treated like a failed server scan: the incoming anchor is kept so the changes are retried on the next signal.
                let localChanges = dbManager.pendingWorkingSetChanges(since: date)
                let pendingLocalChanges = localChanges ?? ([], [])
                let hadFailure = serverChanges.hadFailure || localChanges == nil

                let changes = ChangeSet(
                    mergingUpdated: [serverChanges.updated, pendingLocalChanges.updated],
                    deleted: [serverChanges.deleted, pendingLocalChanges.deleted]
                )
                let orderedUpdates = orderWorkingSetUpdates(
                    changes.updatesInDeliveryOrder.filter { $0.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue },
                    after: serverChanges.predecessors
                )

                let finalAnchor = hadFailure ? anchor : currentAnchor
                changeBuffer.prime(
                    key: anchorKey,
                    finalAnchorRawValue: finalAnchor.rawValue,
                    updated: orderedUpdates,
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

    /// Read the folders in the working set before applying any of their changes.
    func scanMaterialisedItemsForRemoteChanges() async -> (
        updated: [SendableItemMetadata],
        deleted: [SendableItemMetadata],
        hadFailure: Bool,
        predecessors: [String: Set<String>]
    ) {
        guard let storedItems = dbManager.workingSetScanMetadatas() else {
            return ([], [], true, [:])
        }

        let eligibleItems = storedItems.filter {
            !$0.deleted && !$0.isTrashed && !isLockFileName($0.fileName)
        }
        let pendingUploads = eligibleItems.filter(\.hasPendingUpload)
        let trackedItems = eligibleItems.filter { !$0.isAtHoldingPath }
        let trackedFolders = trackedItems.filter(\.directory)
        let trackedFilesByParent = Dictionary(grouping: trackedItems.filter { !$0.directory }, by: \.serverUrl)
        let trackedFoldersByPath = Dictionary(
            trackedFolders.map { ($0.remotePath(), $0) },
            uniquingKeysWith: { first, _ in first }
        )

        func pathDepth(_ path: String) -> Int {
            path.count(where: { $0 == "/" })
        }

        var sourceMetadataByPath = trackedFoldersByPath
        for (parent, files) in trackedFilesByParent where sourceMetadataByPath[parent] == nil {
            sourceMetadataByPath[parent] = files.first
        }
        var queue = Dictionary(grouping: sourceMetadataByPath.keys, by: pathDepth)

        typealias Listing = (serverUrl: String, metadatas: [SendableItemMetadata], readStartedAt: Date)
        var deferredListings = [Listing]()
        var readPaths = Set<String>()
        var missingItems = [SendableItemMetadata]()
        var observedIds = Set<String>()
        var failedPaths = Set<String>()
        var pinnedPaths = Set(trackedFolders.filter(\.keepDownloaded).map { $0.remotePath() })
        var observedStoredFolders = Set<String>()
        var savedChanges = [(parentOcId: String?, changes: ChangeSet)]()
        var predecessors = [String: Set<String>]()

        func saveListings(_ listings: [Listing]) async {
            do {
                let saved = try await dbManager.perform { [listings] manager in
                    Result {
                        try manager.saveWorkingSetListings(
                            listings,
                            isCancelled: { Task.isCancelled }
                        )
                    }
                }.get()
                savedChanges += zip(listings, saved.changes).map { listing, changes in
                    (listing.metadatas.first?.ocId, changes)
                }
                failedPaths.formUnion(saved.blockedPaths)
                predecessors.merge(saved.predecessors) { $0.union($1) }
            } catch {
                logger.error("Could not save the working-set folders.", [.error: error])
                failedPaths.formUnion(listings.map(\.serverUrl))
            }
        }

        while let depth = queue.keys.min() {
            let wave = queue.removeValue(forKey: depth) ?? []
            let reads = wave.sorted().map { ($0, sourceMetadataByPath[$0]) }
            var listings = [Listing]()
            await concurrentlyReadForWorkingSetScan(reads) { path, result in
                if result.error?.errorCode == 404 {
                    if let folder = trackedFoldersByPath[path] {
                        missingItems.append(folder)
                    }
                    missingItems += trackedFilesByParent[path] ?? []
                    return
                }

                guard result.error == nil,
                      let items = result.metadatas,
                      let target = items.first,
                      target.directory,
                      let readStartedAt = result.readStartedAt
                else {
                    failedPaths.insert(path)
                    logger.error("Could not read a working-set folder.", [.url: path, .error: result.error])
                    return
                }

                listings.append((path, items, readStartedAt))
                observedIds.formUnion(items.map(\.ocId))
                if let oldTarget = trackedFoldersByPath[path], oldTarget.ocId != target.ocId {
                    missingItems.append(oldTarget)
                }
                if dbManager.itemMetadata(ocId: target.ocId) != nil {
                    observedStoredFolders.insert(target.ocId)
                }

                let parentIsPinned = pinnedPaths.contains(path)
                for child in items.dropFirst() where child.directory {
                    let childPath = child.remotePath()
                    let cachedChild = dbManager.itemMetadata(ocId: child.ocId)
                    if cachedChild != nil {
                        observedStoredFolders.insert(child.ocId)
                    }
                    // A newly listed folder inherits its parent's pin when the batch is saved.
                    let childIsPinned = parentIsPinned || cachedChild?.keepDownloaded == true
                    if childIsPinned {
                        pinnedPaths.insert(childPath)
                    }
                    guard sourceMetadataByPath[childPath] == nil else { continue }

                    // If a tracked folder moved, read its new path as well as its old one.
                    let previousPath = cachedChild?.remotePath() ?? childPath
                    let tracksChild = trackedItems.contains {
                        $0.ocId == child.ocId || $0.isDescendant(of: childPath) || $0.isDescendant(of: previousPath)
                    }
                    if tracksChild || childIsPinned {
                        sourceMetadataByPath[childPath] = child
                        queue[pathDepth(childPath), default: []].append(childPath)
                    }
                }
            }

            guard !Task.isCancelled else { return ([], [], true, [:]) }
            if pendingUploads.isEmpty {
                // Later waves use the locations assigned by their parents. Pending uploads need
                // all listings together to prove where a file moved before replacing its old name.
                await saveListings(listings)
                readPaths.formUnion(listings.map(\.serverUrl))
            } else {
                deferredListings += listings
            }
        }

        if !deferredListings.isEmpty, !observedStoredFolders.isEmpty {
            // A later read can outlive a folder that another enumeration removed after it was observed.
            guard let stored = dbManager.itemMetadatas(ocIds: Array(observedStoredFolders)) else {
                return ([], [], true, [:])
            }
            let removedFolders = observedStoredFolders.subtracting(stored.keys)
            deferredListings = deferredListings.compactMap { listing in
                let remaining = listing.metadatas.filter { !removedFolders.contains($0.ocId) }
                if remaining.count != listing.metadatas.count {
                    failedPaths.insert(listing.serverUrl)
                }
                guard remaining.first?.ocId == listing.metadatas.first?.ocId else { return nil }
                return (listing.serverUrl, remaining, listing.readStartedAt)
            }
        }

        if !deferredListings.isEmpty {
            await saveListings(deferredListings)
            readPaths.formUnion(deferredListings.map(\.serverUrl))
        }

        let updates = savedChanges.flatMap(\.changes.createdAndUpdated)
        let deletions = savedChanges.flatMap { saved in
            saved.changes.deleted.map { (item: $0, parentOcId: saved.parentOcId) }
        }
        let changedIds = Set(updates.map(\.ocId) + deletions.map(\.item.ocId))
        guard let stored = dbManager.itemMetadatas(ocIds: Array(changedIds)) else {
            return ([], [], true, [:])
        }
        for item in updates where stored[item.ocId] == nil {
            failedPaths.insert(item.remotePath())
        }
        let updated = Set(updates.map(\.ocId)).compactMap { stored[$0] }.filter { !$0.deleted }

        var reportedDeletions = [SendableItemMetadata]()
        var checkedDeletions = Set<String>()
        let hasUnreadUploadFolder = pendingUploads.contains { !readPaths.contains($0.serverUrl) }
        if hasUnreadUploadFolder {
            failedPaths.formUnion(missingItems.map { $0.remotePath() })
        }
        let deletionCandidates = deletions + (hasUnreadUploadFolder ? [] : missingItems.map { ($0, nil) })
        for (original, parentOcId) in deletionCandidates {
            let persistedDeletion = stored[original.ocId].flatMap { $0.deleted ? $0 : nil }
            guard persistedDeletion != nil || !observedIds.contains(original.ocId),
                  checkedDeletions.insert(original.ocId).inserted
            else { continue }
            let candidate = persistedDeletion ?? original
            if candidate.directory, pendingUploads.contains(where: { $0.isDescendant(of: candidate.remotePath()) }) {
                failedPaths.insert(candidate.remotePath())
                continue
            }
            do {
                if let deleted = try dbManager.markWorkingSetDeletion(candidate, listedParentOcId: parentOcId) {
                    reportedDeletions.append(deleted)
                }
            } catch {
                logger.error("Could not record a working-set deletion.", [.item: candidate.ocId, .error: error])
                failedPaths.insert(candidate.remotePath())
            }
            var deleteMarked = deletedMetadata
            deleteMarked.deleted = true
            deleteMarked.syncTime = Date()
            guard dbManager.deleteItemMetadata(ocId: deleteMarked.ocId, syncTime: deleteMarked.syncTime) else {
                hadReadFailure = true
                continue
            }
            reportedDeletions.append(deleteMarked)
        }

        let reportedDeletionIds = Set(reportedDeletions.map(\.ocId))
        return (updated.filter { !reportedDeletionIds.contains($0.ocId) }, reportedDeletions, !failedPaths.isEmpty, predecessors)
    }

    /// Read up to ``workingSetScanConcurrency`` folders at a time.
    private func concurrentlyReadForWorkingSetScan(
        _ reads: [(path: String, sourceMetadata: SendableItemMetadata?)],
        merge: (String, RemoteReadResult) -> Void
    ) async {
        await withTaskGroup(of: (String, RemoteReadResult).self) { group in
            for (index, read) in reads.enumerated() {
                if index >= workingSetScanConcurrency, let (readPath, result) = await group.next() {
                    merge(readPath, result)
                }
                group.addTask {
                    let result = await Enumerator.readServerUrl(
                        read.path,
                        account: self.account,
                        sourceMetadata: read.sourceMetadata,
                        remoteInterface: self.remoteInterface,
                        dbManager: self.dbManager,
                        isWorkingSetScan: true,
                        log: self.logger.log
                    )
                    return (read.path, result)
                }
            }

            for await (path, result) in group {
                merge(path, result)
            }
        }
    }

    private func orderWorkingSetUpdates(
        _ updates: [SendableItemMetadata],
        after predecessors: [String: Set<String>]
    ) -> [SendableItemMetadata] {
        guard !predecessors.isEmpty else { return updates }

        let directoryIds = Dictionary(
            updates.filter(\.directory).map { ($0.remotePath(), $0.ocId) },
            uniquingKeysWith: { first, _ in first }
        )
        var remainingIds = Set(updates.map(\.ocId))
        var remaining = updates
        var ordered = [SendableItemMetadata]()

        while !remaining.isEmpty {
            let deferred = remaining.filter { item in
                let waitsForMove = predecessors[item.ocId]?.isDisjoint(with: remainingIds) == false
                let waitsForParent = directoryIds[item.serverUrl].map {
                    $0 != item.ocId && remainingIds.contains($0)
                } ?? false
                guard !waitsForMove, !waitsForParent else { return true }
                ordered.append(item)
                remainingIds.remove(item.ocId)
                return false
            }
            guard deferred.count < remaining.count else { return ordered + deferred }
            remaining = deferred
        }
        return ordered
    }
}
