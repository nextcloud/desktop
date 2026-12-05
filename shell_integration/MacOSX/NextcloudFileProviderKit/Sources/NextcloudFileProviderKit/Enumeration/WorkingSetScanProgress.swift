//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

///
/// How far the working-set scan of one domain got over passes which stopped at their listing budget; see ``WorkingSetScanLimits``.
///
/// Passes are numbered. Each directory a pass listed is recorded with the number of the earliest pass since which its subtree, as far as the scan descends, has been listed: the pass which listed it, or an earlier one for a part below it which that pass did not list. A pass walks the children of a directory least recently covered first, so every directory gets its turn even when listings outlast the budget on every pass.
///
/// An item which such a pass found missing, and could not tell deleted from moved into a part it did not list, is a deletion candidate, recorded with the pass which first found it missing. A later pass which finds it missing again reports it deleted once the whole tree has been covered since that pass: had it moved, a listing since would have returned it at its new place. A pass which did not stop early decides every deletion itself and clears the record.
///
/// A candidate whose tombstone could not be revived keeps it in the store. Until a revive succeeds, its tombstone is neither delivered as a deletion nor taken by a listing for one concluded earlier. A candidate whose name another item took is not revived at all, as two items would share one path: it is reported deleted at once, and its tombstone stands alike, so a later pass which finds the item moved writes it there with its local state. Acknowledging the deletion of a candidate whose tombstone stands leaves the row.
///
/// Like ``ResumeRequest`` it lives with the domain, so the next pass uses it whichever enumerator runs it. After a restart of the extension the next pass walks in listing order and decides its candidates afresh.
///
final class WorkingSetScanProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var lastPass = 0
    private var coveredSince: [String: Int] = [:]
    private var deletionCandidates: [String: Int] = [:]
    private var unrevivedCandidates: Set<String> = []
    private var uploadSearchKeys: Set<WorkingSetPendingUploadSearchKey> = []
    typealias CoveredDirectory = (ocId: String, remoteState: String)
    private var pendingUploadCoverage: [String: CoveredDirectory] = [:]

    /// The deletion candidates whose tombstones stand in the store.
    var unrevived: Set<String> {
        lock.withLock { unrevivedCandidates }
    }

    /// Number a new pass, and return per directory the pass since which earlier passes covered its subtree, per deletion candidate the pass which first found it missing, and the candidates whose tombstones stand.
    func begin() -> (pass: Int, coveredSince: [String: Int], deletionCandidates: [String: Int], unrevived: Set<String>) {
        lock.withLock {
            lastPass += 1
            return (lastPass, coveredSince, deletionCandidates, unrevivedCandidates)
        }
    }

    var pendingUploadSearchFrontier: Set<WorkingSetPendingUploadSearchKey> {
        lock.withLock { uploadSearchKeys }
    }

    func coverageForPendingUploads(
        _ keys: Set<WorkingSetPendingUploadSearchKey>
    ) -> [String: CoveredDirectory] {
        lock.withLock { uploadSearchKeys == keys ? pendingUploadCoverage : [:] }
    }

    func recordPendingUploadCoverage(
        _ coverage: [String: CoveredDirectory],
        for keys: Set<WorkingSetPendingUploadSearchKey>,
        pass: Int
    ) {
        lock.withLock {
            guard lastPass == pass else { return }
            uploadSearchKeys = keys
            pendingUploadCoverage = coverage
        }
    }

    /// Record the coverage of the directories the pass just ended listed and the deletion candidates it leaves, or clear the record when it did not stop early.
    func end(coverage: [String: Int], deletionCandidates: [String: Int], unrevived: Set<String>, stoppedEarly: Bool) {
        lock.withLock {
            coveredSince = stoppedEarly ? coveredSince.merging(coverage) { _, thisPass in thisPass } : [:]
            self.deletionCandidates = stoppedEarly ? deletionCandidates : [:]
            unrevivedCandidates = stoppedEarly ? unrevived : []
        }
    }
}
