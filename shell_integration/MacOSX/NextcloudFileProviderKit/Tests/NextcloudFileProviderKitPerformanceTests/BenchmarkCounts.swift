//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Testing
import TestInterface

///
/// What one pass did, in figures which do not depend on the machine.
///
struct BenchmarkCounts: Hashable {
    /// PROPFIND requests sent to the server.
    var requests = 0

    /// Those of the ``requests`` which asked for a whole subtree at once; each costs the server far more than a listing of one folder.
    var deepRequests = 0

    /// Database transactions committed.
    var commits = 0

    /// SQLite rows inserted, updated or deleted.
    var rowChanges = 0

    /// Items reported to the system.
    var reported = 0

    /// Batches or pages the items were reported in; the system handles every one of them separately.
    var batches = 0

    init(requests: Int = 0, deepRequests: Int = 0, commits: Int = 0, rowChanges: Int = 0, reported: Int = 0, batches: Int = 0) {
        self.requests = requests
        self.deepRequests = deepRequests
        self.commits = commits
        self.rowChanges = rowChanges
        self.reported = reported
        self.batches = batches
    }

    ///
    /// The running totals of a fixture's request recorder and database, to subtract from a later reading.
    ///
    init(recorder: EnumeratePathRecorder, writes: DatabaseWriteCounter) {
        self.init(
            requests: recorder.count,
            deepRequests: recorder.depths.count { $0 == .targetAndAllChildren },
            commits: writes.commits,
            rowChanges: writes.rowChanges()
        )
    }

    static func - (lhs: Self, rhs: Self) -> Self {
        Self(
            requests: lhs.requests - rhs.requests,
            deepRequests: lhs.deepRequests - rhs.deepRequests,
            commits: lhs.commits - rhs.commits,
            rowChanges: lhs.rowChanges - rhs.rowChanges,
            reported: lhs.reported - rhs.reported,
            batches: lhs.batches - rhs.batches
        )
    }
}

///
/// What a pass delivered to the system.
///
struct Delivery {
    let reported: Int
    let batches: Int

    init(_ observer: MockChangeObserver) {
        reported = observer.changedItems.count + observer.deletedItemIdentifiers.count
        batches = observer.finishes.count
    }

    init(_ observer: MockEnumerationObserver) {
        reported = observer.items.count
        batches = observer.observedPages.count
    }

    init(reported: Int, batches: Int) {
        self.reported = reported
        self.batches = batches
    }
}
