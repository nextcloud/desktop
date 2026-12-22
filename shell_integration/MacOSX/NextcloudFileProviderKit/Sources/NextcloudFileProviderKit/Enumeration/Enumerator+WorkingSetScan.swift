//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation

/// How many reads of one kind run at a time, so a sweep over many directories does not open one connection per directory.
public let workingSetScanConcurrency = 4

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
    /// re-derived from the database (``FilesDatabaseManager/pendingWorkingSetChanges(since:)``), which
    /// leaves out state the system already received through an item page or an action reply. The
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
                let resumes = dbManager.workingSetResumeRequest.record(serverChanges.asksForNextPass, limit: scanLimits.resumeLimit)
                if serverChanges.asksForNextPass, !resumes {
                    logger.info("The pass stopped at its listing budget with work left, but as many passes in a row as allowed asked for the next one; the rest waits for the next signal.", [.name: "\(scanLimits.resumeLimit)"])
                }
                let localChanges = dbManager.pendingWorkingSetChanges(since: date)
                // A tombstone which a pass that stopped early could not revive is not a deletion.
                let unrevived = dbManager.workingSetScanProgress.unrevived
                let pendingLocalChanges = localChanges.map { changes in
                    (updated: changes.updated, deleted: changes.deleted.filter { !unrevived.contains($0.ocId) })
                } ?? (updated: [], deleted: [])
                // Only a failed local read keeps the incoming anchor: the pending local changes are derived from the anchor date, so advancing past a read which failed would lose them. A failed remote read does not hold the anchor back. Remote changes are found by comparing the server with the stored rows, not by date, and a directory whose listing failed is forgotten by the scan, so it is listed again on the next pass either way. Keeping the anchor made the next pass re-derive and re-deliver everything since the old date.
                let hadFailure = serverChanges.storeUnreadable || localChanges == nil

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
                let sortedUpdated = orderUpdatesAfterMoves(
                    changes.createdAndUpdated.sorted {
                        ($0.remotePath().count, $0.remotePath()) < ($1.remotePath().count, $1.remotePath())
                    },
                    after: serverChanges.predecessors
                )

                let finalAnchor = hadFailure ? anchor : currentAnchor
                let stored = changeBuffer.prime(
                    key: anchorKey,
                    finalAnchorRawValue: finalAnchor.rawValue,
                    updated: sortedUpdated,
                    deleted: changes.deleted,
                    incomplete: hadFailure
                )

                // A tombstone whose batch is lost is collected again only by another listing of its directory, which a directory counted as reconciled does not get.
                if stored {
                    dbManager.recordScannedRemoteStates(serverChanges.reconciled, forgetting: serverChanges.forgotten)
                }
            }

            // Intermediate batches use continuation anchors. If the local changes could not be read,
            // keep the incoming anchor for the final batch so they are derived again on the next signal.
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
    /// Find the remote changes to the working set by walking the directory tree from the account
    /// root, persist them, and return them with the directory states to record.
    ///
    /// The server bumps the etag of every ancestor when something changes below it, so one listing of
    /// the root shows which top-level directories changed, and the walk descends only into directories
    /// whose remote state (etag and permissions) differs from the state at which the scan last
    /// reconciled them, and which hold a materialized item. Unchanged subtrees cost nothing; an idle
    /// domain costs one request. A pending upload forces a listing of its ancestors. If the source
    /// folder disappears, a file-ID search can direct the walk to an unopened destination. Only a
    /// fresh directory listing can reconcile the upload.
    ///
    /// The reconciled state is remembered per directory in `scannedRemoteState`, as the parent's
    /// listing reports it (the server rewrites a mount point's permissions there), and only for
    /// directories whose descended children all succeeded. A listing which fails, answers 404 or lacks
    /// the directory forgets the state of the directory and its ancestors, so the next pass descends
    /// there again from the root. The scan
    /// returns these states instead of writing them; the caller records them with
    /// ``FilesDatabaseManager/recordScannedRemoteStates(_:forgetting:)`` once the batch carrying the
    /// changes is stored. Directories on external storages are listed on every pass, with everything
    /// above and below them, because the server notices changes made behind its back only when the
    /// directory is read. See ``ScanDescentDecision``.
    ///
    /// A pass starts no further sibling after its budget is spent (``WorkingSetScanLimits``): the
    /// system issues no folder enumeration while a change enumeration is outstanding, so a long pass
    /// freezes Finder. The chain of first descents down from the root is still taken, so each
    /// pass completes one chain and the set of unreconciled directories shrinks. The
    /// unfinished chains are not recorded, so the next pass, which this one asks for while work
    /// is left, resumes there. Such a pass cannot tell a deletion from a move into a part it did
    /// not reach, so it revives the tombstones it wrote and forgets the directories which wrote them,
    /// and a later pass decides. It reports deleted an item whose row was a tombstone before the
    /// listing, because its deletion was concluded earlier, and an item missing since a pass before
    /// the one since which the whole tree is covered (``WorkingSetScanProgress``), because a move
    /// would have shown since. It also reports deleted an item whose name a live item with another
    /// identifier took, because reviving it would leave two items at one path, but keeps its row
    /// for a later pass to decide, so the item keeps its local state should it turn up elsewhere.
    ///
    /// The returned changes are reported to the working-set change observer directly. Relying on
    /// ``FilesDatabaseManager/pendingWorkingSetChanges(since:)`` alone to re-derive the report from
    /// the database loses changes to non-materialised items and to items in subtrees whose own parent
    /// directory did not change, because that reconstruction is gated on the materialised set and
    /// `syncTime`.
    ///
    /// - Returns: The discovered creations and updates (combined into `updated`), the items that
    ///   were marked deleted, whether any required database rows could not be read, how many
    ///   directories could not be listed, whether the pass asks for the next one, and which
    ///   directory states to record or forget. For each item ID, `predecessors` lists the item IDs
    ///   to report first so File Provider sees the move or conflict-copy rename that frees the destination.
    ///
    func scanMaterialisedItemsForRemoteChanges() async -> (
        updated: [SendableItemMetadata],
        deleted: [SendableItemMetadata],
        storeUnreadable: Bool,
        failedListingCount: Int,
        asksForNextPass: Bool,
        reconciled: [String: String],
        forgotten: Set<String>,
        predecessors: [String: Set<String>]
    ) {
        logger.debug("Checking materialised items for changes on the server...")

        defer {
            logger.debug("Completed checking materialised items for changes on the server.")
        }

        // Trashing moves `serverUrl` to the trashbin, so a trashed row does not count.
        guard let somethingIsMaterialised = dbManager.hasMaterialisedItem(of: account),
              let pendingUploads = dbManager.workingSetPendingUploads()
        else {
            return ([], [], true, 0, false, [:], [], [:])
        }

        guard somethingIsMaterialised || !pendingUploads.isEmpty else {
            logger.info("Nothing is materialised, so there is nothing to check on the server.")
            return ([], [], false, 0, false, [:], [], [:])
        }

        var state = WorkingSetScanState(
            scannedRemoteStates: dbManager.scannedRemoteStates() ?? [:],
            deadline: ContinuousClock.now + scanLimits.listingBudget
        )
        (state.pass, state.coveredBefore, state.listedStatesBefore, state.deletionCandidates, state.unrevivedCandidates) = dbManager.workingSetScanProgress.begin()
        state.pendingUploads = pendingUploads

        let rootMetadata = dbManager.itemMetadata(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue)
        let readLimiter = ScanReadLimiter(limit: scanLimits.concurrentListings)
        _ = await listDirectory(
            at: account.davFilesUrl,
            ocId: NSFileProviderItemIdentifier.rootContainer.rawValue,
            metadata: rootMetadata,
            remoteStateAsListed: nil,
            ancestorOcIds: [],
            startsChainBelowParent: true,
            readLimiter: readLimiter,
            state: &state
        )

        await findMovedUploads(readLimiter: readLimiter, state: &state)

        var deletionCandidates: [String: Int] = [:]
        var unrevived = state.unrevivedCandidates
        var asksForNextPass = false

        if state.stoppedAtDeadline {
            // A tombstone missing since before the pass since which the whole tree is covered is decided: had it moved, a listing since would have returned it.
            let treeCoveredSince = state.coverage[NSFileProviderItemIdentifier.rootContainer.rawValue] ?? 0
            let settledOcIds = Set(state.missing.map(\.ocId).filter { (state.deletionCandidates[$0] ?? state.pass) < treeCoveredSince })
            let decidedOcIds = state.alreadyDeletedOcIds.union(settledOcIds)
            let undecided = state.missing.filter { !decidedOcIds.contains($0.ocId) }

            // Report the original item as deleted when another ID occupies its path.
            // For a parked folder, check the name it had before parking.
            let replacedOcIds = Set(undecided.filter { missing in
                !state.survivingOcIds.contains(missing.ocId)
                    && dbManager.liveItemOccupies(serverUrl: missing.serverUrl, fileName: missing.fileNameBeforeParking, otherThan: missing.ocId) == true
            }.map(\.ocId))

            if !undecided.isEmpty {
                // If the replacement also disappears, both rows can be marked deleted at the same path.
                // Excluding `unrevived` restores only the replacement and keeps the original marked deleted.
                let revivableOcIds = Set(undecided.map(\.ocId)).subtracting(replacedOcIds).subtracting(unrevived)
                logger.info("Restoring items missing from an incomplete scan.", [.name: "\(revivableOcIds.count)"])
                if !dbManager.reviveTombstones(ocIds: Array(revivableOcIds)) {
                    unrevived.formUnion(revivableOcIds)
                }
                unrevived.formUnion(replacedOcIds)
                state.forgotten.formUnion(state.tombstoningChains)
            }

            state.missing.removeAll { !decidedOcIds.contains($0.ocId) && !replacedOcIds.contains($0.ocId) }

            // A candidate stays one from the pass which first found it missing until a pass decides it or meets it alive.
            deletionCandidates = state.deletionCandidates.filter { !decidedOcIds.contains($0.key) && !state.survivingOcIds.contains($0.key) }
            for missing in undecided where !state.survivingOcIds.contains(missing.ocId) {
                deletionCandidates[missing.ocId] = state.deletionCandidates[missing.ocId] ?? state.pass
            }
            unrevived.formIntersection(deletionCandidates.keys)
            // Some directories are listed on every pass, as on an external storage, so a pass can stop early with nothing left for the next. It asks for one while the tree is not covered, or a candidate waits for a later pass to decide it: its row is live or its tombstone stands. Any other candidate was settled elsewhere, as when its folder was deleted; an unreadable store counts as waiting.
            if treeCoveredSince == 0 {
                asksForNextPass = true
            } else if !deletionCandidates.isEmpty {
                let candidateRows = dbManager.itemMetadatas(ocIds: Array(deletionCandidates.keys))
                asksForNextPass = deletionCandidates.keys.contains { ocId in
                    unrevived.contains(ocId) || (candidateRows.map { $0[ocId]?.deleted == false } ?? true)
                }
            }
        } else if state.failedCount > 0 {
            // A candidate may have moved into the part a failed listing left out, so the pass keeps the record for a pass which decides, without the candidates it met alive.
            deletionCandidates = state.deletionCandidates.filter { !state.survivingOcIds.contains($0.key) }
            unrevived.formIntersection(deletionCandidates.keys)
        }

        var deletions = expandMissingDirectories(state: &state)
        dbManager.workingSetScanProgress.end(
            coverage: state.coverage, listedStates: state.listedStates, deletionCandidates: deletionCandidates, unrevived: unrevived, keepsRecord: state.stoppedAtDeadline || state.failedCount > 0
        )

        // Deduplicate the discovered new/updated metadata by ocId, preserving order; the root row is the system's, not ours to report.
        var seenUpdatedOcIds = Set<String>()
        let firstCopies = state.createdAndUpdated.filter {
            $0.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue && seenUpdatedOcIds.insert($0.ocId).inserted
        }

        // A row which a later listing of the same pass moved again, or deleted, is reported as it is stored now.
        var storeUnreadable = false
        let storedRows = dbManager.itemMetadatas(ocIds: firstCopies.map(\.ocId))
        var discoveredUpdates = [SendableItemMetadata]()

        for copy in firstCopies {
            guard let storedRows else {
                discoveredUpdates.append(copy)
                continue
            }

            // A row gone since its listing was removed meanwhile or never written, so it is not reported and the pass counts as incomplete.
            guard let stored = storedRows[copy.ocId] else {
                storeUnreadable = true
                continue
            }

            if stored.deleted {
                deletions.append(stored)
            } else {
                discoveredUpdates.append(stored)
            }
        }

        if discoveredUpdates.isEmpty, deletions.isEmpty {
            logger.info("No remote changes found in materialised items.")
        }

        logger.info(
            "Working-set scan finished.",
            [.name: "\(state.listedCount) listed, \(state.skippedCount) skipped, \(state.failedCount) failed\(state.stoppedAtDeadline ? ", stopped at the listing budget" : "")"]
        )

        return (
            updated: discoveredUpdates,
            deleted: deletions,
            storeUnreadable: storeUnreadable,
            failedListingCount: state.failedCount,
            asksForNextPass: asksForNextPass,
            reconciled: state.reconciled,
            forgotten: state.forgotten,
            predecessors: state.predecessors
        )
    }

    ///
    /// Ask for the next pass, once this one's last batch is acknowledged and after the folder enumerations the system queued meanwhile had their turn.
    ///
    func resumeAfterDelay() {
        guard let changeNotificationInterface else {
            logger.info("The pass stopped at its listing budget; without a domain the rest waits for the next signal.")
            return
        }

        logger.info("The pass stopped at its listing budget; the working set is signalled again for the rest.", [.name: "\(scanLimits.resumeDelay)"])
        Task { [resumeDelay = scanLimits.resumeDelay] in
            try? await Task.sleep(for: resumeDelay)
            changeNotificationInterface.notifyChange()
        }
    }

    private func findMovedUploads(readLimiter: ScanReadLimiter, state: inout WorkingSetScanState) async {
        guard !state.unresolvedUploadIds.isEmpty else { return }

        // A conflict copy's numeric ID can still belong to the original file.
        let uploads = state.pendingUploads.filter { upload in
            state.unresolvedUploadIds.contains(upload.ocId)
                && !state.survivingOcIds.contains(upload.ocId)
                && !upload.directory
                && !upload.isUpload
                && !upload.isPendingConflictCopy
                && !upload.isAtHoldingPath
                && UInt64(upload.fileId) != nil
        }.sorted { $0.ocId < $1.ocId }
        guard !uploads.isEmpty else { return }

        // Rotate the first lookup so a slow request cannot always consume the remaining budget.
        let start = (state.pass - 1) % uploads.count
        for offset in 0 ..< min(uploads.count, scanLimits.concurrentListings) {
            guard !Task.isCancelled, !invalidation.isSet, ContinuousClock.now < state.deadline else { return }
            let upload = uploads[(start + offset) % uploads.count]
            guard !state.survivingOcIds.contains(upload.ocId),
                  let destination = await searchDestination(for: upload),
                  !Task.isCancelled,
                  !invalidation.isSet,
                  ContinuousClock.now < state.deadline,
                  dbManager.itemMetadata(ocId: upload.ocId) == upload
            else { continue }

            // Follow paths from DAV listings. SEARCH only suggests which unopened directory to list.
            let reached = state.reachedDirectories.filter { destination.isDescendant(of: $0.value.path) }
            guard let (id, location) = reached.max(by: { $0.value.path.utf8.count < $1.value.path.utf8.count }),
                  state.coverage[id] == nil,
                  let directory = dbManager.directoryMetadata(ocId: id),
                  !directory.deleted,
                  directory.hasSameRemotePath(as: location.path)
            else { continue }

            state.pendingDestination = destination
            _ = await listDirectory(
                at: directory.remotePath(),
                ocId: id,
                metadata: directory,
                remoteStateAsListed: location.remoteState,
                ancestorOcIds: reached.keys.filter { $0 != id },
                startsChainBelowParent: false,
                readLimiter: readLimiter,
                state: &state
            )
            state.pendingDestination = nil
        }
    }

    private func searchDestination(for upload: SendableItemMetadata) async -> SendableItemMetadata? {
        let cancellation = NetworkOperationCancellation(log: logger.log)
        let search = await withTaskCancellationHandler {
            try? await remoteInterface.searchForPendingEdit(fileId: upload.fileId, account: account, cancellation: cancellation)
        } onCancel: {
            cancellation.cancel()
        }
        guard let candidate = search?.file?.toItemMetadata(),
              !candidate.directory,
              candidate.account == account.ncKitAccount,
              candidate.ocId == upload.ocId,
              candidate.fileId == upload.fileId,
              !candidate.fileName.isEmpty,
              !candidate.fileName.contains("/"),
              !candidate.hasSameLocation(as: upload),
              !candidate.isAtHoldingPath,
              !isLockFileName(candidate.fileName),
              account.filesRootRelativePath(for: candidate.remotePath(), sourceMetadata: candidate) != nil
        else { return nil }
        return candidate
    }

    ///
    /// List one directory, descend into the changed directories below it which hold something
    /// materialized, and remember the directory's state when everything below it succeeded.
    ///
    /// - Parameters:
    ///   - remoteStateAsListed: The directory's state as its parent's listing reported it, the state
    ///     the next pass compares against; `nil` for the root, which is listed on every pass.
    /// - Returns: Whether this directory and every directory it descended into were listed.
    ///
    private func listDirectory(
        at remotePath: String,
        ocId: String,
        metadata: SendableItemMetadata?,
        remoteStateAsListed: String?,
        ancestorOcIds: [String],
        startsChainBelowParent: Bool,
        readLimiter: ScanReadLimiter,
        state: inout WorkingSetScanState
    ) async -> Bool {
        // Past the deadline only the chain of first directories down from the root is still read, so every pass
        // completes one chain; everything else waits for the next pass. The chain up to here keeps no reconciled state, so the
        // next pass descends to this point again and skips what this one completed. The budget is checked before
        // waiting for a slot and again once it is granted, which can be long after, when the listings ahead of this
        // one in the whole pass are done.
        let budgetIsSpent = { [deadline = state.deadline] in !startsChainBelowParent && ContinuousClock.now >= deadline }
        var spent = budgetIsSpent()
        if !spent {
            await readLimiter.acquire()
            spent = budgetIsSpent()
            if spent {
                await readLimiter.release()
            }
        }

        guard !spent else {
            logger.debug("Not starting another listing in this pass; the listing budget is spent.", [.url: remotePath])
            state.stoppedAtDeadline = true
            state.keepEarlierCoverage(of: ocId, remoteStateAsListed: remoteStateAsListed)
            return false
        }

        logger.debug("Listing a directory for working-set changes.", [.url: remotePath])
        state.listedCount += 1

        let isRoot = ocId == NSFileProviderItemIdentifier.rootContainer.rawValue
        let destination = state.pendingDestination

        // Another directory can take the path between the parent's listing and this one; its listing says nothing about this directory.
        func readListing() async -> RemoteReadResult {
            await Self.readServerUrl(
                remotePath,
                account: account,
                sourceMetadata: metadata,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                expectedDirectoryOcId: isRoot ? nil : ocId,
                pendingDestination: destination,
                depth: .targetAndDirectChildren,
                isCancelled: { [invalidation] in Task.isCancelled || (destination != nil && invalidation.isSet) },
                recordVisit: false,
                storedParentChecks: 1,
                log: logger.log
            )
        }

        var readResult = await readListing()
        await readLimiter.release()
        let firstReadWasStale = readResult.error == .staleRemoteRead
        if firstReadWasStale, !Task.isCancelled {
            // A sibling may have tombstoned a moved file since this listing started.
            // A fresh snapshot can revive that identity before the pass reports a deletion.
            if ContinuousClock.now < state.deadline {
                await readLimiter.acquire()
                if !Task.isCancelled, ContinuousClock.now < state.deadline {
                    readResult = await readListing()
                }
                await readLimiter.release()
            }
            if readResult.error == .staleRemoteRead, ContinuousClock.now >= state.deadline {
                state.stoppedAtDeadline = true
            }
        }

        if !isRoot,
           let error = readResult.error,
           error.isNotFoundError || error == .invalidData
        {
            for upload in state.pendingUploads where upload.isDescendant(of: remotePath) {
                state.unresolvedUploadIds.insert(upload.ocId)
            }
        }

        if readResult.error?.isNotFoundError == true, !isRoot {
            // The parent listed the directory in this pass, so the answer is not taken for a deletion: the next pass lists the parent again, which settles whether the directory is gone.
            logger.debug("Directory listed by its parent is not found; the directory and its ancestors are scanned again on the next pass.", [.url: remotePath])
            state.forget(ocId, remoteStateAsListed: remoteStateAsListed, ancestors: ancestorOcIds)
            return false
        }

        if let readError = readResult.error, readError != .success {
            // The rest of the working set is still scanned. This directory and its ancestors forget
            // their reconciled state, so the next pass descends here again whatever else changed.
            // See nextcloud/desktop#10442.
            logger.error(
                "Directory listing failed; the directory and its ancestors are scanned again on the next pass.",
                [.error: readError, .url: remotePath]
            )
            state.failedCount += 1
            state.forget(ocId, remoteStateAsListed: remoteStateAsListed, ancestors: ancestorOcIds)
            return false
        }

        state.coverage[ocId] = state.pass
        let changes = readResult.changes ?? ChangeSet()
        state.predecessors.merge(changes.pendingMovePredecessors) { $0.union($1) }
        state.createdAndUpdated.append(contentsOf: changes.created + changes.updated)
        state.missing.append(contentsOf: changes.deleted)
        // A tombstone which a pass that stopped early could not revive is that pass's, not a deletion concluded earlier.
        let alreadyDeletedOcIds = changes.alreadyDeletedOcIds.subtracting(state.unrevivedCandidates)
        state.alreadyDeletedOcIds.formUnion(alreadyDeletedOcIds)
        if changes.deleted.contains(where: { !alreadyDeletedOcIds.contains($0.ocId) }) {
            state.tombstoningChains.formUnion(ancestorOcIds + [ocId])
        }

        // The listing carries the server's state; the walk decides by the local state the store holds,
        // where a visit, a pin and a download are recorded.
        guard let rows = readResult.metadatas,
              case let listedRows = Enumerator.storedRows(for: rows, dbManager: dbManager),
              let listedTarget = listedRows.first
        else {
            logger.error("Directory listing did not return the directory; the directory and its ancestors are scanned again on the next pass.", [.url: remotePath])
            state.failedCount += 1
            state.forget(ocId, remoteStateAsListed: remoteStateAsListed, ancestors: ancestorOcIds)
            return false
        }

        // An item any successful listing returned exists on the server, whatever a read of it at an
        // older path answers later in the pass. The descendants a moved directory took along are not
        // among them: the listing did not look below the directory.
        state.survivingOcIds.formUnion(listedRows.map(\.ocId))

        var subtreeReconciled = !firstReadWasStale && !changes.hasDeferredRemoteChanges
        if !subtreeReconciled {
            state.forget(ocId, remoteStateAsListed: remoteStateAsListed, ancestors: ancestorOcIds)
        }

        var toDescend: [SendableItemMetadata] = []
        // Least recently covered first, so listings which outlast the budget on every pass do not keep their siblings waiting; ties keep the listing order.
        let children = listedRows.dropFirst().enumerated().sorted {
            (state.coveredBefore[$0.element.ocId] ?? 0, $0.offset) < (state.coveredBefore[$1.element.ocId] ?? 0, $1.offset)
        }.map(\.element)

        for child in children where child.directory && !isLockFileName(child.fileName) {
            let childPath = child.remotePath()
            let canonicalChildPath = childPath.precomposedStringWithCanonicalMapping
            let remoteState = FilesDatabaseManager.scanRemoteState(of: child)

            // A directory is considered once per pass. Reached again at another path or in another state, it moved or changed meanwhile, so this directory is left unreconciled and the next pass lists it again.
            if let reached = state.markReached(child.ocId, path: canonicalChildPath, remoteState: remoteState) {
                subtreeReconciled = subtreeReconciled && reached == (canonicalChildPath, remoteState)
                continue
            }

            // A pending edit can need a complete listing of its parent even if Finder last saw a paged result.
            let holdsPendingUpload = state.pendingUploads.contains { $0.isDescendant(of: childPath) }
                || state.pendingDestination?.isDescendant(of: childPath) == true
            let decision = ScanDescentDecision(
                child: child,
                holdsMaterialisedItem: holdsPendingUpload || (dbManager.hasMaterialisedItem(below: childPath) ?? true),
                holdsExternalStorage: dbManager.hasExternalStorage(below: childPath) ?? true,
                reconciledState: holdsPendingUpload ? nil : state.scannedRemoteStates[child.ocId]
            )

            switch decision {
                case .nothingTracked:
                    continue
                case .unchanged:
                    logger.debug("Skipping a directory whose subtree is unchanged since the last scan.", [.url: childPath, .eTag: child.etag])
                    state.skippedCount += 1
                    continue
                case .descend:
                    toDescend.append(child)
            }
        }

        if !toDescend.isEmpty {
            let descents = await descend(
                into: toDescend,
                below: ocId,
                ancestorOcIds: ancestorOcIds,
                continuingChain: startsChainBelowParent,
                readLimiter: readLimiter,
                state: &state
            )
            subtreeReconciled = subtreeReconciled && descents
        }

        // A descended child not covered in this pass leaves its parent covered no more recently than that child.
        state.coverage[ocId] = toDescend.reduce(state.pass) { min($0, state.coverage[$1.ocId] ?? 0) }
        state.listedStates[ocId] = remoteStateAsListed

        if subtreeReconciled, let remoteStateAsListed {
            state.reconciled[ocId] = remoteStateAsListed
        }

        return subtreeReconciled
    }

    ///
    /// Walk the subtrees below the children of one listing, several at a time.
    ///
    /// The children of one listing are subtrees of their own: nothing one of them finds decides what another
    /// descends into, so their listings go out together. Each walks a state of its own, and what they
    /// accumulated is taken over in the order the children were listed, so the pass reports the same thing
    /// however the subtrees interleave. `readLimiter` keeps the listings of the whole pass within
    /// `concurrentListings`, however deep it has recursed, and the window below keeps the number of subtrees
    /// being walked at once from growing with the tree.
    ///
    /// The listing budget is decided by the listing itself, not here: a listing which gets its slot after
    /// the deadline reads nothing, unless it continues the chain from the root, and reports its subtree as
    /// unfinished, so adding the tasks ahead of time does not spend budget the pass no longer has. Only the
    /// first child below a listing on that chain continues it.
    ///
    /// - Returns: Whether every subtree was walked to its end.
    ///
    private func descend(
        into children: [SendableItemMetadata],
        below ocId: String,
        ancestorOcIds: [String],
        continuingChain: Bool,
        readLimiter: ScanReadLimiter,
        state: inout WorkingSetScanState
    ) async -> Bool {
        let seed = state.forSubtree()
        let ancestors = ancestorOcIds + [ocId]
        var started = 0
        var results: [Int: (succeeded: Bool, state: WorkingSetScanState)] = [:]

        await withTaskGroup(of: (offset: Int, succeeded: Bool, state: WorkingSetScanState).self) { group in
            for (offset, child) in children.enumerated() {
                if started >= scanLimits.concurrentListings, let finished = await group.next() {
                    results[finished.offset] = (finished.succeeded, finished.state)
                }

                started += 1
                group.addTask { [self] in
                    var subtree = seed
                    let succeeded = await listDirectory(
                        at: child.remotePath(),
                        ocId: child.ocId,
                        metadata: child,
                        remoteStateAsListed: FilesDatabaseManager.scanRemoteState(of: child),
                        ancestorOcIds: ancestors,
                        startsChainBelowParent: continuingChain && offset == 0,
                        readLimiter: readLimiter,
                        state: &subtree
                    )
                    return (offset, succeeded, subtree)
                }
            }

            for await finished in group {
                results[finished.offset] = (finished.succeeded, finished.state)
            }
        }

        var allDescentsSucceeded = true

        for offset in results.keys.sorted() {
            guard let result = results[offset] else {
                continue
            }

            state.merge(result.state)
            allDescentsSucceeded = allDescentsSucceeded && result.succeeded
        }

        return allDescentsSucceeded
    }

    ///
    /// Turn the tombstones a pass collected into the deletions to report, expanding deleted directories
    /// to everything below them now that moves are known.
    ///
    /// A directory which reappeared anywhere in the pass was moved, not deleted, and is dropped. A
    /// deleted directory whose name is taken by a live directory with another identifier is reported
    /// alone: the new directory's own listing reconciles the children.
    ///
    private func expandMissingDirectories(state: inout WorkingSetScanState) -> [SendableItemMetadata] {
        var deletions: [SendableItemMetadata] = []
        var reportedOcIds = Set<String>()
        let now = Date()

        for missing in state.missing where !state.survivingOcIds.contains(missing.ocId) {
            guard reportedOcIds.insert(missing.ocId).inserted else {
                continue
            }

            // The listing concluded about the path it read. A row which moved away from that path
            // since, or which the user has started uploading to, is not what the listing concluded about.
            let current = dbManager.itemMetadata(ocId: missing.ocId)
            if missing.directory, state.pendingUploads.contains(where: { $0.isDescendant(of: missing.remotePath()) }) {
                // Leave the directory available to the pending edit until its source is reconciled.
                if let current, !current.isAtHoldingPath {
                    revive(current)
                }
                continue
            }

            // A listing's conclusion is about the children the server returned, which an ancestor
            // renamed meanwhile does not put in doubt; a rename of the row itself does, because the
            // listing did not look for that name.
            let movedSince = current.map { $0.fileName != missing.fileName }

            if movedSince == true, let current {
                logger.debug("Ignoring the deletion of an item which has since moved.", [.item: missing.ocId, .url: missing.remotePath()])
                revive(current)
                continue
            }

            if (current ?? missing).status >= Status.inUpload.rawValue {
                logger.info("Skipping deletion of item with pending upload.", [.item: missing.ocId])
                current.map(revive)
                continue
            }

            var tombstone = current ?? missing
            tombstone.deleted = true

            guard missing.directory else {
                deletions.append(tombstone)
                continue
            }

            // A folder parked at a holding path kept its children for the placement which is to come.
            if (current ?? missing).isAtHoldingPath {
                logger.debug("A folder waiting at a holding path is reported alone.", [.item: missing.ocId])
                deletions.append(tombstone)
                continue
            }

            let recreated = dbManager.liveDirectoryOccupies(serverUrl: missing.serverUrl, fileName: missing.fileName, otherThan: missing.ocId) ?? false
            if recreated {
                logger.debug("A deleted directory was recreated under its name; only the old directory is reported.", [.item: missing.ocId, .url: missing.remotePath()])
                if dbManager.itemMetadata(ocId: missing.ocId)?.deleted != true {
                    dbManager.deleteItemMetadata(ocId: missing.ocId)
                }
                deletions.append(tombstone)
                continue
            }

            guard let subtree = dbManager.deleteDirectoryAndSubdirectoriesMetadata(ocId: missing.ocId, stampingSyncTime: now) else {
                deletions.append(tombstone)
                continue
            }

            for var row in subtree {
                let isTheDirectory = row.ocId == missing.ocId
                guard isTheDirectory || (!state.survivingOcIds.contains(row.ocId) && reportedOcIds.insert(row.ocId).inserted) else {
                    continue
                }
                row.deleted = true
                row.syncTime = now
                deletions.append(row)
            }
        }

        return deletions
    }

    ///
    /// Put a row back which a listing tombstoned although the pass decided not to report its deletion.
    ///
    /// The listing writes its conclusion as it goes, while the pass decides about the deletion once every
    /// listing is in. A row left tombstoned would reach the system as a deletion through the local
    /// derivation, which reports what the store holds, whatever this pass reports.
    ///
    private func revive(_ row: SendableItemMetadata) {
        guard row.deleted else {
            return
        }

        var alive = row
        alive.deleted = false
        alive.syncTime = Date()
        dbManager.addItemMetadata(alive)
    }

    /// Order updates so a rename frees its name before File Provider receives the replacement.
    ///
    /// A batch can include conflict copies saved by an earlier listing. Ordinary updates wait for
    /// pending conflict copies in the same directory that have no prerequisites of their own.
    ///
    /// - Parameters:
    ///   - updates: Metadata in the preferred delivery order before applying dependencies.
    ///   - predecessors: Item IDs that must be delivered before each dependent item ID.
    /// - Returns: Updates in delivery order. If dependencies form a cycle, the remaining updates keep their input order.
    func orderUpdatesAfterMoves(
        _ updates: [SendableItemMetadata],
        after predecessors: [String: Set<String>]
    ) -> [SendableItemMetadata] {
        // A complete read may have stored a conflict copy before the working set reports it.
        // On replay there is no move plan, but the unreported copy still has to vacate its old name.
        let pendingCopies = updates.filter { $0.isPendingConflictCopy && predecessors[$0.ocId] == nil }
        guard !predecessors.isEmpty || !pendingCopies.isEmpty else { return updates }
        let copiesByFolder = Dictionary(grouping: pendingCopies, by: \.serverUrl)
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
                let waitsForCopy = !item.isPendingConflictCopy
                    && copiesByFolder[item.serverUrl]?.contains { remainingIds.contains($0.ocId) } == true
                guard !waitsForMove, !waitsForParent, !waitsForCopy else { return true }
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
