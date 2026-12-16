//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

///
/// A pass that ran out of time or failed to confirm a pending parent asks for another pass after its last batch.
///
/// The request lives with the domain, so an enumerator which replaces the one that derived the pass delivers the last batch and asks for the next pass. It lives in memory: after a restart of the extension the rest waits for the next signal from the app.
///
final class ResumeRequest: @unchecked Sendable {
    private static let maximumRetryDelay: Duration = .seconds(300)
    private let lock = NSLock()
    private var retryDelay: Duration?
    private var requestedDelay: Duration?
    private var scheduled: Task<Void, Error>?

    deinit {
        scheduled?.cancel()
    }

    /// A new pass supersedes any scheduled signal. A listing budget must still let other branches make progress.
    func record(stoppedAtDeadline: Bool, retryPendingParents: Bool, resumeDelay: Duration) {
        lock.withLock {
            scheduled?.cancel()
            scheduled = nil
            if retryPendingParents {
                let next = retryDelay.map { $0 * 2 } ?? resumeDelay
                retryDelay = min(next, Self.maximumRetryDelay)
            } else {
                retryDelay = nil
            }
            requestedDelay = stoppedAtDeadline ? resumeDelay : retryDelay
        }
    }

    func consume(_ schedule: (Duration) -> Task<Void, Error>?) {
        lock.withLock {
            guard let delay = requestedDelay else { return }
            requestedDelay = nil
            scheduled = schedule(delay)
        }
    }
}
