// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import os

final class CreateUploadJournalCleanup: Sendable {
    typealias Barrier = @Sendable (@escaping @Sendable ((any Error)?) -> Void) -> Void

    private struct State {
        var database: FilesDatabaseManager?
        var barrierID: UUID?
        var activeCreates = 0
        var createRevision = 0
        var invalidated = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let waitForChanges: Barrier

    init(waitForChanges: @escaping Barrier) {
        self.waitForChanges = waitForChanges
    }

    func setDatabase(_ database: FilesDatabaseManager?) {
        state.withLock {
            guard !$0.invalidated, $0.database !== database else { return }
            $0.database = database
            $0.barrierID = nil
        }
    }

    func invalidate() {
        state.withLock {
            $0.invalidated = true
            $0.database = nil
            $0.barrierID = nil
        }
    }

    func createStarted() {
        state.withLock {
            $0.activeCreates += 1
            $0.createRevision += 1
        }
    }

    func createFinished() {
        state.withLock { $0.activeCreates -= 1 }
        schedule()
    }

    func schedule() {
        let snapshot = state.withLock { state -> (id: UUID, revision: Int, attempts: [String])? in
            guard state.barrierID == nil,
                  state.activeCreates == 0,
                  let database = state.database
            else {
                return nil
            }
            let attempts = database.pendingCreateUploadAttemptIdentifiers()
            guard !attempts.isEmpty else { return nil }
            let id = UUID()
            state.barrierID = id
            return (id, state.createRevision, attempts)
        }
        guard let snapshot else { return }

        waitForChanges { [weak self] error in
            guard let self else { return }
            let needsNewSnapshot = state.withLock { state in
                guard state.barrierID == snapshot.id, let database = state.database else { return false }
                state.barrierID = nil
                guard error == nil else { return false }
                // A create can load an attempt or restore its original token while the barrier is outstanding.
                guard state.createRevision == snapshot.revision else { return true }
                database.discardPendingCreateUploads(attemptIdentifiers: snapshot.attempts)
                return false
            }
            if needsNewSnapshot {
                schedule()
            }
        }
    }
}
