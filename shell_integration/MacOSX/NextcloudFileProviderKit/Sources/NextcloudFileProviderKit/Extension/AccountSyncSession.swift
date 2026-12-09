//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Darwin
import Foundation

/// Binds File Provider requests to a domain's active account and metadata store.
/// When the account stops, the session rejects new work, requests cancellation where supported, and waits for admitted operations to finish.
/// It holds the domain's lease until those operations finish so a replacement session cannot start while the previous one can still sync.
final class AccountSyncSession: @unchecked Sendable {
    @TaskLocal static var uploadSession: AccountSyncSession?

    let account: Account
    let dbManager: FilesDatabaseManager
    let ancestorRefreshCoalescer = AncestorRefreshCoalescer()

    private let lock = NSLock()
    private var lease: Lease?
    private var acceptsWork = true
    private var operations: [UUID: (@Sendable () -> Void)?] = [:]
    private var drainWaiters: [UUID: AsyncStream<Bool>.Continuation] = [:]

    init(account: Account, dbManager: FilesDatabaseManager, lease: Lease? = nil) {
        self.account = account
        self.dbManager = dbManager
        self.lease = lease
    }

    var isOpen: Bool {
        lock.withLock { acceptsWork }
    }

    func retainLease() -> Lease? {
        lock.withLock { lease }
    }

    func begin(cancellation: (@Sendable () -> Void)? = nil) -> Operation? {
        lock.withLock {
            guard acceptsWork else { return nil }
            let id = UUID()
            operations.updateValue(cancellation, forKey: id)
            return Operation(session: self, id: id)
        }
    }

    /// Revoke admission before requesting cancellation. Operations keep their lease through their final Finder reply.
    func close() {
        let cancellations: [@Sendable () -> Void] = lock.withLock {
            guard acceptsWork else { return [] }
            acceptsWork = false
            finishDrainIfEmpty()
            return operations.values.compactMap(\.self)
        }
        for cancel in cancellations {
            cancel()
        }
    }

    func stop(timeout: Duration = .seconds(5)) async -> Bool {
        close()

        let id = UUID()
        let (drained, continuation) = AsyncStream.makeStream(of: Bool.self)
        lock.withLock {
            if operations.isEmpty {
                continuation.yield(true)
                continuation.finish()
            } else {
                drainWaiters[id] = continuation
            }
        }
        let deadline = Task {
            do {
                try await Task.sleep(for: timeout)
                continuation.finish()
            } catch {}
        }
        defer {
            deadline.cancel()
            lock.withLock { drainWaiters[id] = nil }
        }
        return await drained.first(where: { $0 }) ?? false
    }

    private func finish(_ id: UUID) {
        lock.withLock {
            operations[id] = nil
            finishDrainIfEmpty()
        }
    }

    /// Called with `lock` held.
    private func finishDrainIfEmpty() {
        guard !acceptsWork, operations.isEmpty else { return }
        lease = nil
        for waiter in drainWaiters.values {
            waiter.yield(true)
            waiter.finish()
        }
        drainWaiters.removeAll()
    }

    final class Operation: Sendable {
        private let session: AccountSyncSession
        private let id: UUID

        fileprivate init(session: AccountSyncSession, id: UUID) {
            self.session = session
            self.id = id
        }

        func finish() {
            session.finish(id)
        }

        deinit {
            finish()
        }
    }

    /// Keep this file at a stable location for the lifetime of the domain. Unlinking it can split ownership.
    final class Lease: Sendable {
        private let descriptor: Int32

        init?(at url: URL) {
            let descriptor = url.withUnsafeFileSystemRepresentation { path in
                guard let path else { return Int32(-1) }
                return Darwin.open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
            }
            guard descriptor >= 0 else { return nil }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                Darwin.close(descriptor)
                return nil
            }
            self.descriptor = descriptor
        }

        deinit {
            Darwin.close(descriptor)
        }
    }
}
