//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation

extension Enumerator {
    /// Preserve the listed path for the walk while pending listings are still uncommitted.
    func workingSetTraversalRows(
        _ rows: [SendableItemMetadata],
        usesPendingListings: Bool
    ) -> [SendableItemMetadata] {
        guard usesPendingListings else { return Self.storedRows(for: rows, dbManager: dbManager) }
        let storedDirectories = dbManager.itemMetadatas(ocIds: rows.filter(\.directory).map(\.ocId)) ?? [:]
        return rows.map { listed in
            guard let stored = storedDirectories[listed.ocId], !stored.deleted, stored.account == listed.account else {
                return listed
            }
            var directory = listed
            directory.visitedDirectory = stored.visitedDirectory
            directory.keepDownloaded = stored.keepDownloaded
            directory.status = stored.status
            return directory
        }
    }

    /// Commit the pass's related listings before deriving tombstones or recording scan coverage.
    func reconcilePendingWorkingSet(
        coveredTree: Bool,
        readLimiter: ScanReadLimiter,
        state: inout WorkingSetScanState
    ) async -> Bool {
        guard !state.pendingListings.isEmpty, !Task.isCancelled else { return false }
        let allListings = state.pendingListings
        let observedPaths = Set(allListings.flatMap { $0.metadatas.dropFirst().map { $0.remotePath() } })
        let observedIds = Set(allListings.flatMap { $0.metadatas.dropFirst().map(\.ocId) })
        let verifiedDirectories = Dictionary(
            allListings.compactMap { listing in listing.metadatas.first.map { (listing.serverUrl, $0.ocId) } },
            uniquingKeysWith: { first, _ in first }
        )
        let coveredMounts = state.filteredMountPaths.allSatisfy { path, ids in
            ids.allSatisfy { verifiedDirectories[path] == $0 }
        }
        let unresolvedMountIds = Set(allListings.flatMap(\.unresolvedMountOcIds))
        let complete = coveredTree
            && coveredMounts
            && unresolvedMountIds.isEmpty
            && !state.stoppedAtDeadline
            && !state.pendingHierarchyIncomplete
        let missing = state.pendingUploads.filter { upload in
            guard !upload.directory, !upload.isUpload, !observedIds.contains(upload.ocId) else { return false }
            return observedPaths.contains(upload.remotePath())
                || upload.status == Status.uploadAwaitingReconciliation.rawValue
                || state.pendingSourceParents[upload.ocId].map { !state.survivingOcIds.contains($0) } == true
        }
        var confirmedMissingSourceFolders: [String: String] = [:]
        if complete {
            for upload in missing {
                if let parentId = state.pendingSourceParents[upload.ocId], !state.survivingOcIds.contains(parentId) {
                    confirmedMissingSourceFolders[upload.ocId] = parentId
                }
            }
        }
        var confirmedMissingUploadIds = Set(missing.compactMap { upload -> String? in
            if confirmedMissingSourceFolders[upload.ocId] != nil {
                return upload.ocId
            }
            // An unsubmitted conflict copy has no server identity to find.
            let unsubmittedCopy = upload.isPendingConflictCopy && !upload.awaitsUploadVerification
            guard complete || unsubmittedCopy,
                  let parentOcId = verifiedDirectories[upload.serverUrl],
                  dbManager.parentDirectoryMetadataForItem(upload)?.ocId == parentOcId
            else { return nil }
            return upload.ocId
        })
        let newSearchKeys = missing.filter { !confirmedMissingUploadIds.contains($0.ocId) }.map {
            WorkingSetPendingUploadSearchKey($0, sourceParentId: state.pendingSourceParents[$0.ocId])
        }
        let searchKeys = state.pendingSearchKeys.union(newSearchKeys)
        state.pendingSearchScheduled = !searchKeys.isSubset(of: state.pendingSearchKeys)
        let coverage = state.stoppedAtDeadline && searchKeys == state.pendingSearchKeys
            ? state.pendingCoverageBefore.merging(state.pendingCoverage) { _, latest in latest }
            : [:]
        dbManager.workingSetScanProgress.recordPendingUploadCoverage(coverage, for: searchKeys, pass: state.pass)

        // Search-only branches are evidence. Publish the destination and its ancestors only when they contain an edit.
        let trackedIds = Set(state.pendingUploads.map { WorkingSetPendingUploadSearchKey($0).ocId })
        let destinationChains = Set(allListings.flatMap { listing -> [String] in
            guard listing.metadatas.dropFirst().contains(where: { trackedIds.contains($0.ocId) }) else { return [] }
            return state.pendingListingChains[listing.serverUrl] ?? []
        })
        state.pendingListings = allListings.filter { listing in
            !state.searchOnlyListingPaths.contains(listing.serverUrl)
                || listing.metadatas.first.map { destinationChains.contains($0.ocId) } == true
        }

        let fileReplacements = await verifyPendingSourcePaths(readLimiter: readLimiter, state: &state)
        guard !Task.isCancelled else { return false }
        let directories = state.pendingListings.lazy.flatMap(\.metadatas).filter(\.directory)
        let hasDuplicateDirectory = Dictionary(grouping: directories, by: \.ocId).values.contains { observations in
            Set(observations.map { $0.remotePath() }).count > 1
        }
        let deadline = state.deadline
        let confirmedMounts = await Self.confirmDirectoryMounts(
            among: Array(directories),
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            width: scanLimits.concurrentListings,
            canStartProbe: { ContinuousClock.now < deadline }
        )
        if hasDuplicateDirectory, confirmedMounts.isEmpty, ContinuousClock.now >= deadline {
            state.stoppedAtDeadline = true
            confirmedMissingUploadIds.removeAll()
            confirmedMissingSourceFolders.removeAll()
        }
        guard !Task.isCancelled else { return false }
        let listings = state.pendingListings
        state.survivingOcIds.formUnion(listings.flatMap(\.confirmedSiblingMountOcIds))
        state.survivingOcIds.formUnion(unresolvedMountIds)
        let missingDirectoryPaths = state.missingPendingPaths
        let result = await dbManager.perform { [confirmedMissingUploadIds, confirmedMissingSourceFolders, unresolvedMountIds] manager in
            Result {
                try manager.saveWorkingSetListings(
                    listings,
                    confirmedMissingUploadIds: confirmedMissingUploadIds,
                    missingDirectoryPaths: missingDirectoryPaths,
                    fileReplacements: fileReplacements,
                    confirmedMounts: confirmedMounts,
                    confirmedMissingSourceFolders: confirmedMissingSourceFolders,
                    unresolvedSearchMountOcIds: unresolvedMountIds,
                    isCancelled: { Task.isCancelled }
                )
            }
        }
        guard !Task.isCancelled else { return false }
        guard case let .success(saved) = result else {
            for listing in listings {
                forgetPendingListing(listing, state: &state)
            }
            return true
        }

        state.predecessors = saved.predecessors
        for (listing, changes) in zip(listings, saved.changes) {
            if let changes, let target = listing.metadatas.first {
                let chain = state.pendingListingChains[listing.serverUrl] ?? [target.ocId]
                let ancestors = Array(chain.dropLast())
                recordWorkingSetChanges(changes, ocId: target.ocId, ancestors: ancestors, state: &state)
                if changes.updated.contains(where: { $0.isPendingConflictCopy && confirmedMissingSourceFolders[$0.ocId] != nil }) {
                    state.pendingSearchScheduled = true
                }
                if changes.hasDeferredRemoteChanges || !listing.unresolvedMountOcIds.isEmpty {
                    forgetPendingListing(listing, state: &state)
                } else if let reconciledState = state.pendingReconciledStates[listing.serverUrl] {
                    state.reconciled[target.ocId] = reconciledState
                }
            } else if saved.blockedPaths.contains(listing.serverUrl) {
                forgetPendingListing(listing, state: &state)
            }
        }

        return false
    }

    private func forgetPendingListing(_ listing: WorkingSetPendingListing, state: inout WorkingSetScanState) {
        guard let target = listing.metadatas.first else { return }
        let chain = state.pendingListingChains[listing.serverUrl] ?? [target.ocId]
        state.forget(target.ocId, ancestors: Array(chain.dropLast()))
        for ancestor in chain.dropLast() {
            state.coverage[ancestor] = state.coveredBefore[ancestor] ?? 0
        }
    }

    /// The top-down walk does not visit a disappeared cached address. Check it only when a pending identity was found elsewhere.
    private func verifyPendingSourcePaths(
        readLimiter: ScanReadLimiter,
        state: inout WorkingSetScanState
    ) async -> [String: (ocId: String, readStartedAt: Date)] {
        let directories = Set(state.pendingListings.map(\.serverUrl))
        let listedChildren = Dictionary(grouping: state.pendingListings.flatMap { $0.metadatas.dropFirst() }, by: \.ocId)
        var uploadsBySource = [String: SendableItemMetadata]()
        for upload in state.pendingUploads where !upload.isAtHoldingPath {
            let path = upload.serverUrl
            let observedId = upload.uploadRecovery?.conflictCopyReceipt?.ocId ?? upload.ocId
            guard !directories.contains(path),
                  !state.unavailablePendingPaths.contains(path),
                  !state.missingPendingPaths.contains(path),
                  uploadsBySource[path] == nil,
                  listedChildren[observedId]?.contains(where: { !$0.hasSameLocation(as: upload) }) == true
            else { continue }
            uploadsBySource[path] = upload
        }

        let uploads = uploadsBySource.values.sorted { $0.serverUrl < $1.serverUrl }
        guard !uploads.isEmpty else { return [:] }
        // A slow source can remain unresolved after the next pass, so rotate which source is checked first.
        let firstIndex = (state.pass - 1) % uploads.count
        var fileReplacements = [String: (ocId: String, readStartedAt: Date)]()
        for upload in uploads[firstIndex...] + uploads[..<firstIndex] {
            let path = upload.serverUrl
            let source = dbManager.parentDirectoryMetadataForItem(upload) ?? upload
            guard let probe = await readPendingWorkingSetPath(
                path,
                metadata: source,
                targetOnly: true,
                deadline: state.deadline,
                pass: state.pass,
                readLimiter: readLimiter
            ) else {
                state.stoppedAtDeadline = !Task.isCancelled
                break
            }

            if probe.error?.isNotFoundError == true {
                state.missingPendingPaths.insert(path)
            } else if probe.error == nil, let target = probe.metadatas?.first, let startedAt = probe.readStartedAt {
                if target.directory {
                    guard let read = await readPendingWorkingSetPath(
                        path,
                        metadata: target,
                        deadline: state.deadline,
                        pass: state.pass,
                        readLimiter: readLimiter
                    ) else {
                        state.stoppedAtDeadline = !Task.isCancelled
                        break
                    }
                    if let listing = read.pendingListing {
                        state.pendingListings.append(listing)
                    }
                } else {
                    fileReplacements[path] = (target.ocId, startedAt)
                }
            }
        }
        return fileReplacements
    }

    private func readPendingWorkingSetPath(
        _ path: String,
        metadata: SendableItemMetadata?,
        targetOnly: Bool = false,
        deadline: ContinuousClock.Instant,
        pass: Int,
        readLimiter: ScanReadLimiter
    ) async -> RemoteReadResult? {
        guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
        await readLimiter.acquire()
        guard !Task.isCancelled, ContinuousClock.now < deadline else {
            await readLimiter.release()
            return nil
        }
        let result = await Self.readServerUrl(
            path,
            account: account,
            sourceMetadata: metadata,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            expectedDirectoryOcId: targetOnly ? nil : metadata?.ocId,
            depth: targetOnly ? .target : .targetAndDirectChildren,
            recordVisit: false,
            storedParentChecks: 1,
            mountProbeScan: (deadline, pass),
            isWorkingSetPendingScan: true,
            log: logger.log
        )
        await readLimiter.release()
        return result
    }

    func orderUpdatesAfterMoves(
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
