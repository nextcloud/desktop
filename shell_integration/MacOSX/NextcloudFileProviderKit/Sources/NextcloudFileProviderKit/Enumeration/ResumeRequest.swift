//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

///
/// A working-set pass which stopped at its listing budget with work left asks for the next pass once its last batch is acknowledged; see ``WorkingSetScanLimits``.
///
/// The request lives with the domain, so an enumerator which replaces the one that derived the pass delivers the last batch and asks for the next pass. It lives in memory: after a restart of the extension the rest waits for the next signal from the app.
///
final class ResumeRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var requested = false
    private var askedInARow = 0

    /// Record whether the pass just derived asks for the next one, and return whether it gets it: of the passes which ask in a row, only the first `limit` do. It replaces the request of a pass whose remaining batches were discarded.
    func record(_ asks: Bool, limit: Int) -> Bool {
        lock.withLock {
            askedInARow = asks ? askedInARow + 1 : 0
            requested = asks && askedInARow <= limit
            return requested
        }
    }

    /// Whether a resume was requested; clears it.
    func consume() -> Bool {
        lock.withLock {
            defer { requested = false }
            return requested
        }
    }
}
