//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

///
/// Everything one working-set scan pass accumulates while it walks the directory tree.
///
/// Passed `inout` through the recursion. The children of one listing are walked together, each with a state
/// of its own seeded by ``forSubtree()``, and what they accumulated is taken over by ``merge(_:)`` in the order
/// the children were listed, so what a pass reports does not depend on which subtree finished first.
///
struct WorkingSetScanState {
    /// The remote state at which each directory was reconciled by an earlier pass, keyed by identifier.
    var scannedRemoteStates: [String: String]

    /// After this moment no listing is started any more; see ``WorkingSetScanLimits``.
    let deadline: ContinuousClock.Instant

    /// Whether the pass stopped starting listings at its deadline, with directories left to list.
    var stoppedAtDeadline = false

    /// The number of this pass; see ``WorkingSetScanProgress``.
    var pass = 0

    /// Per directory, the pass since which earlier passes covered its subtree. Children are walked least recently covered first, so every pass moves on.
    var coveredBefore: [String: Int] = [:]

    /// Per directory this pass listed, the pass since which its subtree is covered: this one, or an earlier one for a part below it this pass did not list.
    var coverage: [String: Int] = [:]

    /// Per item an earlier pass which stopped early found missing but could not decide about, the pass which first found it missing.
    var deletionCandidates: [String: Int] = [:]

    /// The deletion candidates whose tombstones could not be revived. A listing does not take them for deletions concluded earlier.
    var unrevivedCandidates: Set<String> = []

    /// The directories whose listings tombstoned a live row, and their ancestors. A pass which stopped early cannot tell a deletion from a move into a part it did not reach, so it revives the tombstones and forgets these, and a later pass decides.
    var tombstoningChains: Set<String> = []

    /// Rows of ``missing`` which were tombstones before this pass listed them. Their deletion was concluded earlier, so a pass which stopped early reports it instead of reviving the row.
    var alreadyDeletedOcIds: Set<String> = []

    /// The canonical path and remote state at which each directory was first reached before this subtree began, keyed by identifier, shared with its siblings and never changed.
    private(set) var reachedBefore: [String: (path: String, remoteState: String)] = [:]

    /// The canonical path and remote state at which each directory this state's own walk reached was first reached, keyed by identifier, so a directory reached twice is considered once.
    private(set) var reachedDirectories: [String: (path: String, remoteState: String)] = [:]

    /// Rows the listings reported as created or updated, in listing order.
    var createdAndUpdated: [SendableItemMetadata] = []

    /// Identifiers a listing of this pass returned; a tombstone with one of these was a move, not a deletion.
    var survivingOcIds: Set<String> = []

    /// Tombstones the listings wrote.
    var missing: [SendableItemMetadata] = []

    /// Directories reconciled in this pass with the state to remember, committed together after the pass.
    var reconciled: [String: String] = [:]

    /// Directories whose listing failed or did not show them, and their ancestors: forgotten so the next pass descends there again.
    var forgotten: Set<String> = []

    /// Pending edits present when the pass began. Their related listings are merged together.
    var pendingUploads: [SendableItemMetadata] = []
    var pendingSearchKeys: Set<WorkingSetPendingUploadSearchKey> = []
    var pendingSearchIds: Set<String> = []
    var pendingSourceParents: [String: String] = [:]
    var pendingSearchSourcePaths: Set<String> = []
    var pendingCoverageBefore: [String: WorkingSetScanProgress.CoveredDirectory] = [:]
    var pendingCoverage: [String: WorkingSetScanProgress.CoveredDirectory] = [:]
    var pendingCoverageIncludesExternalStorage = false
    var pendingHierarchyIncomplete = false
    var pendingSearchScheduled = false
    var searchOnlySubtree = false
    var searchOnlyListingPaths: Set<String> = []
    var filteredMountPaths: [String: Set<String>] = [:]
    var pendingListings: [WorkingSetPendingListing] = []
    var pendingListingChains: [String: [String]] = [:]
    var pendingReconciledStates: [String: String] = [:]
    var unavailablePendingPaths: Set<String> = []
    var missingPendingPaths: Set<String> = []
    var predecessors: [String: Set<String>] = [:]

    private var pendingPathsReachedBefore: Set<String> = []
    private var pendingPathsReached: Set<String> = []

    /// Pending reconciliation can need both mounted addresses of the same identifier.
    mutating func markPendingPathReached(_ path: String) -> Bool {
        !pendingPathsReachedBefore.contains(path) && pendingPathsReached.insert(path).inserted
    }

    var listedCount = 0
    var skippedCount = 0
    var failedCount = 0

    /// Forget the state of a directory and its ancestors, so the next pass descends to it again from the root. The directory, whose listing did not come through, keeps the coverage of earlier passes.
    mutating func forget(_ ocId: String, ancestors ancestorOcIds: [String]) {
        forgotten.formUnion(ancestorOcIds)
        forgotten.insert(ocId)
        coverage[ocId] = coveredBefore[ocId] ?? 0
    }

    ///
    /// A state for the subtree below one child, carrying what the pass has decided but nothing it accumulated.
    ///
    /// The directories reached so far come along, so a subtree does not consider again what an ancestor or an
    /// earlier sibling of an ancestor already reached. Two subtrees walked at the same time cannot see each
    /// other's listings, so a directory which moved into both of them during the pass is listed by each; the
    /// listings agree, and the pass reports the item once.
    ///
    func forSubtree() -> WorkingSetScanState {
        var subtree = WorkingSetScanState(scannedRemoteStates: scannedRemoteStates, deadline: deadline)
        subtree.pass = pass
        subtree.coveredBefore = coveredBefore
        subtree.deletionCandidates = deletionCandidates
        subtree.unrevivedCandidates = unrevivedCandidates
        subtree.reachedBefore = reachedBefore.merging(reachedDirectories) { earlier, _ in earlier }
        subtree.pendingUploads = pendingUploads
        subtree.pendingSearchKeys = pendingSearchKeys
        subtree.pendingSearchIds = pendingSearchIds
        subtree.pendingSourceParents = pendingSourceParents
        subtree.pendingSearchSourcePaths = pendingSearchSourcePaths
        subtree.pendingCoverageBefore = pendingCoverageBefore
        subtree.pendingPathsReachedBefore = pendingPathsReachedBefore.union(pendingPathsReached)
        return subtree
    }

    /// Record that `ocId` is reached at `path` in `remoteState`. Returns where and in which state it was first reached, when that was earlier in the pass.
    mutating func markReached(_ ocId: String, path: String, remoteState: String) -> (path: String, remoteState: String)? {
        if let earlier = reachedBefore[ocId] ?? reachedDirectories[ocId] {
            return earlier
        }

        reachedDirectories[ocId] = (path, remoteState)
        return nil
    }

    /// Take over what the subtree below one child accumulated.
    mutating func merge(_ subtree: WorkingSetScanState) {
        stoppedAtDeadline = stoppedAtDeadline || subtree.stoppedAtDeadline
        coverage.merge(subtree.coverage) { min($0, $1) }
        tombstoningChains.formUnion(subtree.tombstoningChains)
        alreadyDeletedOcIds.formUnion(subtree.alreadyDeletedOcIds)
        reachedDirectories.merge(subtree.reachedDirectories) { earlier, _ in earlier }
        pendingPathsReached.formUnion(subtree.pendingPathsReached)
        pendingListings.append(contentsOf: subtree.pendingListings)
        pendingCoverage.merge(subtree.pendingCoverage) { earlier, _ in earlier }
        pendingCoverageIncludesExternalStorage = pendingCoverageIncludesExternalStorage || subtree.pendingCoverageIncludesExternalStorage
        pendingHierarchyIncomplete = pendingHierarchyIncomplete || subtree.pendingHierarchyIncomplete
        searchOnlyListingPaths.formUnion(subtree.searchOnlyListingPaths)
        filteredMountPaths.merge(subtree.filteredMountPaths) { $0.union($1) }
        pendingListingChains.merge(subtree.pendingListingChains) { earlier, _ in earlier }
        pendingReconciledStates.merge(subtree.pendingReconciledStates) { earlier, _ in earlier }
        unavailablePendingPaths.formUnion(subtree.unavailablePendingPaths)
        missingPendingPaths.formUnion(subtree.missingPendingPaths)
        createdAndUpdated.append(contentsOf: subtree.createdAndUpdated)
        survivingOcIds.formUnion(subtree.survivingOcIds)
        missing.append(contentsOf: subtree.missing)
        reconciled.merge(subtree.reconciled) { _, fromSubtree in fromSubtree }
        forgotten.formUnion(subtree.forgotten)
        listedCount += subtree.listedCount
        skippedCount += subtree.skippedCount
        failedCount += subtree.failedCount
    }
}
