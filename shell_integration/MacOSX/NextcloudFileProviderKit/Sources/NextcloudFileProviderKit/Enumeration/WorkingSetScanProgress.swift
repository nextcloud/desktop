//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

///
/// How far the working-set scan of one domain got over passes which stopped at their listing budget; see ``WorkingSetScanLimits``.
///
/// Passes are numbered. Each directory a pass listed is recorded with the number of the earliest pass since which its subtree, as far as the scan descends, has been listed: the pass which listed it, or an earlier one for a part below it which that pass did not list. A pass walks the children of a directory least recently covered first, so every directory gets its turn even when listings outlast the budget on every pass.
///
/// Each directory a pass listed is also recorded with its state as its parent's listing reported it. A directory which a later pass does not list counts as not covered when its parent's listing reports another state: it changed since, so the next pass walks it first.
///
/// An item which such a pass found missing, and could not tell deleted from moved into a part it did not list, is a deletion candidate, recorded with the pass which first found it missing. A later pass which finds it missing again reports it deleted once the whole tree has been covered since that pass: had it moved, a listing since would have returned it at its new place. A pass which neither stopped early nor failed a listing decides every deletion itself and clears the record. A pass with a failed listing reports deleted what it finds missing in a directory it listed, but keeps the record without the candidates it met alive, as one it did not meet may have moved into the part it could not list.
///
/// A candidate whose tombstone could not be revived keeps it in the store. Until a revive succeeds, a listing does not take its tombstone for one concluded earlier, and a pass which does not find the item missing does not deliver it as a deletion. A candidate whose name another item took is not revived at all, as two items would share one path: it is reported deleted at once, and its tombstone stands alike, so a later pass which finds the item moved writes it there with its local state. Acknowledging the deletion of a candidate whose tombstone stands leaves the row.
///
/// Like ``ResumeRequest`` it lives with the domain, so the next pass uses it whichever enumerator runs it. After a restart of the extension the next pass walks in listing order and decides its candidates afresh.
///
final class WorkingSetScanProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var lastPass = 0
    private var coveredSince: [String: Int] = [:]
    private var listedStates: [String: String] = [:]
    private var deletionCandidates: [String: Int] = [:]
    private var unrevivedCandidates: Set<String> = []

    /// The deletion candidates whose tombstones stand in the store.
    var unrevived: Set<String> {
        lock.withLock { unrevivedCandidates }
    }

    /// Number a new pass, and return per directory the pass since which earlier passes covered its subtree and its state when they last listed it, per deletion candidate the pass which first found it missing, and the candidates whose tombstones stand.
    func begin() -> (pass: Int, coveredSince: [String: Int], listedStates: [String: String], deletionCandidates: [String: Int], unrevived: Set<String>) {
        lock.withLock {
            lastPass += 1
            return (lastPass, coveredSince, listedStates, deletionCandidates, unrevivedCandidates)
        }
    }

    /// Record the coverage of the directories the pass just ended listed, their states, and the deletion candidates it leaves, or clear the record when the pass decided every deletion itself.
    func end(coverage: [String: Int], listedStates: [String: String], deletionCandidates: [String: Int], unrevived: Set<String>, keepsRecord: Bool) {
        lock.withLock {
            coveredSince = keepsRecord ? coveredSince.merging(coverage) { _, thisPass in thisPass } : [:]
            self.listedStates = keepsRecord ? self.listedStates.merging(listedStates) { _, thisPass in thisPass } : [:]
            self.deletionCandidates = keepsRecord ? deletionCandidates : [:]
            unrevivedCandidates = keepsRecord ? unrevived : []
        }
    }
}
