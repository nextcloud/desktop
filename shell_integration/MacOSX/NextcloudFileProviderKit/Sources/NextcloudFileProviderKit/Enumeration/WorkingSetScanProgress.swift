//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

///
/// How far the working-set scan of one domain got over passes which stopped at their listing budget; see ``WorkingSetScanLimits``.
///
/// Passes are numbered. Each directory a pass listed is recorded with the number of the earliest pass since which its subtree, as far as the scan descends, has been listed: the pass which listed it, or an earlier one for a part below it which that pass did not list. A pass walks the children of a directory least recently covered first, so every directory gets its turn even when listings outlast the budget on every pass. A pass which did not stop early leaves nothing to catch up on and clears the record.
///
/// Like ``ResumeRequest`` it lives with the domain, so the next pass uses it whichever enumerator runs it. After a restart of the extension the next pass walks in listing order.
///
final class WorkingSetScanProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var lastPass = 0
    private var coveredSince: [String: Int] = [:]

    /// Number a new pass, and return per directory the pass since which earlier passes covered its subtree.
    func begin() -> (pass: Int, coveredSince: [String: Int]) {
        lock.withLock {
            lastPass += 1
            return (lastPass, coveredSince)
        }
    }

    /// Record the coverage of the directories the pass just ended listed, or clear the record when it did not stop early.
    func end(coverage: [String: Int], stoppedEarly: Bool) {
        lock.withLock {
            coveredSince = stoppedEarly ? coveredSince.merging(coverage) { _, thisPass in thisPass } : [:]
        }
    }
}
