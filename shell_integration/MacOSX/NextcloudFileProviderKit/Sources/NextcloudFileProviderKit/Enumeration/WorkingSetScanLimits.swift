//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

///
/// How long one working-set pass may keep starting listings, and when to ask for the next pass after it stopped early.
///
/// The system issues no folder enumeration for a domain while a working-set change enumeration is outstanding, so a long pass freezes every Finder window on the domain for its duration. A pass which runs out of budget still takes the first descent below each directory it just listed, so it completes one chain, but starts no further sibling; it delivers what it found and reports no deletions, and once its last batch is acknowledged it has the working set signalled again after a delay, so the folder enumerations the system queued meanwhile get their turn first. The directories on the unfinished chains keep no reconciled state, so the next pass resumes there and skips what the previous one completed.
///
/// A pass which stopped early asks for the next one only while it and the passes which stopped early right before it have not listed between them every directory the scan descends into, each since its last change, or an item found missing waits for a later pass to decide it; see `WorkingSetScanProgress`. Directories on an external storage and the ones above them are listed on every pass, so when they cannot all be listed within the budget, every pass stops early, and the passes go idle once each of them was listed.
///
public struct WorkingSetScanLimits: Sendable {
    /// How long after the pass began it still starts a listing. The listings in flight at that moment finish on their own, however long they take.
    public let listingBudget: Duration

    /// How long after the last batch of a pass which stopped early is acknowledged the working set is signalled again.
    public let resumeDelay: Duration

    /// How many passes in a row at most have the working set signalled again. It ends a run of passes which cannot list every directory, as when one fails on every pass; a pass which asks for no further pass starts the count anew.
    public let resumeLimit: Int

    ///
    /// How many directories one pass lists at the same time.
    ///
    /// The children of a listing are subtrees of their own, so their listings go out together. The default stays below NextcloudKit's per-host connection limit on the data session, which downloads and uploads share, so against a server speaking HTTP/1.1 a pass leaves connections to the user's own transfers. One makes a pass read one directory after another.
    ///
    public let concurrentListings: Int

    public init(listingBudget: Duration, resumeDelay: Duration, resumeLimit: Int = 10, concurrentListings: Int = workingSetScanConcurrency) {
        self.listingBudget = listingBudget
        self.resumeDelay = resumeDelay
        self.resumeLimit = resumeLimit
        self.concurrentListings = max(1, concurrentListings)
    }

    public static let `default` = WorkingSetScanLimits(listingBudget: .seconds(20), resumeDelay: .seconds(5))
}
