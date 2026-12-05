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
            !upload.directory && !upload.isUpload && !observedIds.contains(upload.ocId)
                && (observedPaths.contains(upload.remotePath()) || upload.status == Status.uploadAwaitingReconciliation.rawValue)
        }
        var confirmedMissingUploadIds = Set(missing.compactMap { upload -> String? in
            // An unsubmitted conflict copy has no server identity to find.
            let unsubmittedCopy = upload.isPendingConflictCopy && !upload.awaitsUploadVerification
            guard complete || unsubmittedCopy,
                  let parentOcId = verifiedDirectories[upload.serverUrl],
                  dbManager.parentDirectoryMetadataForItem(upload)?.ocId == parentOcId
            else { return nil }
            return upload.ocId
        })
        let newSearchKeys = missing.filter { !confirmedMissingUploadIds.contains($0.ocId) }
            .map(WorkingSetPendingUploadSearchKey.init)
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
        }
        guard !Task.isCancelled else { return false }
        let listings = state.pendingListings
        state.survivingOcIds.formUnion(listings.flatMap(\.confirmedSiblingMountOcIds))
        state.survivingOcIds.formUnion(unresolvedMountIds)
        let result = await dbManager.perform { [confirmedMissingUploadIds, unresolvedMountIds] manager in
            Result {
                try manager.saveWorkingSetListings(
                    listings,
                    confirmedMissingUploadIds: confirmedMissingUploadIds,
                    confirmedMounts: confirmedMounts,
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
