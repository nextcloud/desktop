//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

///
/// A working-set pass which stopped at its listing budget asks for the next pass once its last batch is acknowledged; see ``WorkingSetScanLimits``.
///
/// The request lives with the domain, so an enumerator which replaces the one that derived the pass delivers the last batch and asks for the next pass. It lives in memory: after a restart of the extension the rest waits for the next signal from the app.
///
final class ResumeRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var requested = false

    /// Record whether the pass just derived asks for the next one. It replaces the request of a pass whose remaining batches were discarded.
    func record(_ requested: Bool) {
        lock.withLock { self.requested = requested }
    }

    /// Whether a resume was requested; clears it.
    func consume() -> Bool {
        lock.withLock {
            defer { requested = false }
            return requested
        }
    }
}
