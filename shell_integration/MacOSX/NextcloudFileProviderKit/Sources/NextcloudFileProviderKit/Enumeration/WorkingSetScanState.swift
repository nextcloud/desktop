//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

///
/// Everything one working-set scan pass accumulates while it walks the directory tree.
///
/// Passed `inout` through the recursion, so nothing is captured by a closure and the pass stays one task.
///
struct WorkingSetScanState {
    /// The remote state at which each directory was reconciled by an earlier pass, keyed by identifier.
    var scannedRemoteStates: [String: String]

    /// After this moment no listing is started any more; see ``WorkingSetScanLimits``.
    let deadline: ContinuousClock.Instant

    /// Whether the pass stopped starting listings at its deadline, with directories left to list.
    var stoppedAtDeadline = false

    /// The directories the previous pass did not start at its deadline. They are walked before their siblings, so every pass moves on.
    var listFirst: Set<String> = []

    /// The directories this pass did not start at its deadline.
    var postponed: Set<String> = []

    /// The directories whose listings tombstoned a live row, and their ancestors. A pass which stopped early cannot tell a deletion from a move into a part it did not reach, so it revives the tombstones and forgets these, and the next pass decides.
    var tombstoningChains: Set<String> = []

    /// Rows of ``missing`` which were tombstones before this pass listed them. Their deletion was concluded earlier, so a pass which stopped early reports it instead of reviving the row.
    var alreadyDeletedOcIds: Set<String> = []

    /// The canonical path and remote state at which each directory was first reached in this pass, keyed by identifier, so a directory reached twice is considered once.
    var reachedDirectories: [String: (path: String, remoteState: String)] = [:]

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

    var listedCount = 0
    var skippedCount = 0
    var failedCount = 0

    /// Forget the state of a directory and its ancestors, so the next pass descends to it again from the root.
    mutating func forget(_ ocId: String, ancestors ancestorOcIds: [String]) {
        forgotten.formUnion(ancestorOcIds)
        forgotten.insert(ocId)
    }
}
