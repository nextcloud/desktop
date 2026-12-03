//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

///
/// The directories a working-set pass which stopped at its listing budget did not start; see ``WorkingSetScanLimits``.
///
/// Like ``ResumeRequest`` it lives with the domain, so the next pass uses it whichever enumerator runs it. After a restart of the extension the next pass walks in listing order.
///
final class PostponedListings: @unchecked Sendable {
    private let lock = NSLock()
    private var identifiers: Set<String> = []

    /// Replace the recorded directories with those of the pass which just ended.
    func store(_ postponed: Set<String>) {
        lock.withLock { identifiers = postponed }
    }

    /// The recorded directories; clears them.
    func take() -> Set<String> {
        lock.withLock {
            defer { identifiers = [] }
            return identifiers
        }
    }
}
