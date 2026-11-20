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

        let trackedItems = storedItems.filter {
            !$0.deleted && !$0.isTrashed && !isLockFileName($0.fileName)
        }
        let pendingUploads = trackedItems.filter(\.hasPendingUpload)
        let trackedFolders = trackedItems.filter(\.directory)
        let trackedFoldersByPath = Dictionary(
            trackedFolders.map { ($0.remotePath(), $0) },
            uniquingKeysWith: { first, _ in first }
        )

        func pathDepth(_ path: String) -> Int {
            path.count(where: { $0 == "/" })
        }

        var sourceMetadataByPath = trackedFoldersByPath
        for item in trackedItems where !item.directory {
            if sourceMetadataByPath[item.serverUrl] == nil {
                sourceMetadataByPath[item.serverUrl] = item
            }
        }
        var queue = Dictionary(grouping: sourceMetadataByPath.keys, by: pathDepth)

        var listings = [(serverUrl: String, metadatas: [SendableItemMetadata], readStartedAt: Date)]()
        var missingFolders = [SendableItemMetadata]()
        var observedIds = Set<String>()
        var failedPaths = Set<String>()
        var pinnedPaths = Set(trackedFolders.filter(\.keepDownloaded).map { $0.remotePath() })

        while let depth = queue.keys.min() {
            let wave = queue.removeValue(forKey: depth) ?? []
            let reads = wave.sorted().map { ($0, sourceMetadataByPath[$0]) }
            await concurrentlyReadForWorkingSetScan(reads) { path, result in
                if result.error?.errorCode == 404 {
                    if let folder = trackedFoldersByPath[path] {
                        missingFolders.append(folder)
                    }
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
                    missingFolders.append(oldTarget)
                }

                let parentIsPinned = pinnedPaths.contains(path)
                for child in items.dropFirst() where child.directory {
                    let childPath = child.remotePath()
                    let cachedChild = dbManager.itemMetadata(ocId: child.ocId)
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
        }

        guard !Task.isCancelled else { return ([], [], true, [:]) }

        let saved: (changes: [ChangeSet], blockedPaths: Set<String>, predecessors: [String: Set<String>])
        do {
            saved = try await dbManager.perform { [listings] dbManager in
                Result { try dbManager.saveWorkingSetListings(listings, isCancelled: { Task.isCancelled }) }
            }.get()
        } catch {
            logger.error("Could not save the working-set folders.", [.error: error])
            return ([], [], true, [:])
        }
        failedPaths.formUnion(saved.blockedPaths)

        var updated = [String: SendableItemMetadata]()
        for changes in saved.changes {
            for item in changes.createdAndUpdated {
                updated[item.ocId] = item
            }
        }

        var reportedDeletions = [SendableItemMetadata]()
        var checkedDeletions = Set<String>()
        let readPaths = Set(listings.map(\.serverUrl))
        let hasUnreadUploadFolder = pendingUploads.contains { !readPaths.contains($0.serverUrl) }
        if hasUnreadUploadFolder {
            failedPaths.formUnion(missingFolders.map { $0.remotePath() })
        }
        let deletionCandidates = (hasUnreadUploadFolder ? [] : missingFolders) + saved.changes.flatMap(\.deleted)
        for candidate in deletionCandidates where !observedIds.contains(candidate.ocId) && updated[candidate.ocId] == nil {
            guard checkedDeletions.insert(candidate.ocId).inserted else { continue }
            if candidate.directory, pendingUploads.contains(where: { $0.isDescendant(of: candidate.remotePath()) }) {
                failedPaths.insert(candidate.remotePath())
                continue
            }
            do {
                if let deleted = try dbManager.markWorkingSetDeletion(candidate) {
                    reportedDeletions.append(deleted)
                }
            } catch {
                logger.error("Could not record a working-set deletion.", [.item: candidate.ocId, .error: error])
                failedPaths.insert(candidate.remotePath())
            }
        }

        return (Array(updated.values), reportedDeletions, !failedPaths.isEmpty, saved.predecessors)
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
