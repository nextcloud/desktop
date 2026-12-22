//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import Testing

///
/// Coverage for `awaitAccount`, which waits for account setup instead of failing the requests the
/// framework makes before the main app has handed the account over.
///
@Suite(.timeLimit(.minutes(1)))
struct AwaitAccountTests {
    private static let account = Account(
        user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd"
    )

    ///
    /// Opening a database blocks, so it runs on a dispatch queue rather than the cooperative pool these tests wait on.
    ///
    private static func makeDatabase() async -> FilesDatabaseManager {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: DatabaseTestSuites.makeManager(account: account))
            }
        }
    }

    private func makeExtension() -> FileProviderExtension {
        let domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier("test-domain-await-account"),
            displayName: "Test"
        )
        return FileProviderExtension(domain: domain)
    }

    @Test func progressCancellationReleasesTheAccountWaiter() async throws {
        let ext = makeExtension()
        let progress = Progress()
        let (waiting, continuation) = AsyncStream<Void>.makeStream()
        let task = Task<Bool, Never> {
            await NetworkOperationCancellation(log: ext.log).run(progress: progress) { _ in
                do {
                    _ = try await ext.awaitAccount(timeoutNanoseconds: UInt64.max) {
                        continuation.yield(())
                    }
                    return false
                } catch {
                    return error is CancellationError
                }
            }
        }
        defer {
            task.cancel()
            ext.signalAccountReady()
            ext.invalidate()
            continuation.finish()
        }
        try #require(try await nextTestValue(from: waiting, timeout: progressCancellationTimeout) != nil)
        progress.cancel()
        #expect(try await testTaskValue(of: task, timeout: progressCancellationTimeout))
        #expect(progress.cancellationHandler == nil)
        #expect(ext.accountReadyLock.withLock { ext.accountReadyWaiters.isEmpty })
    }

    @Test func sharingWaitsForTheDatabaseUntilCancelled() async throws {
        let ext = makeExtension()
        defer { ext.invalidate() }
        ext.app = SyncStatusCapturingAppProxy()
        ext.ncAccount = Self.account
        let (completion, reply) = AsyncStream<Bool>.makeStream()
        let progress = ext.performAction(identifier: .share, onItemsWithIdentifiers: [.init("42oc")]) { error in
            reply.yield(error is CancellationError)
            reply.finish()
        }

        let deadline = ContinuousClock.now + progressCancellationTimeout
        while !progress.isFinished, ext.accountReadyLock.withLock({ ext.accountReadyWaiters.isEmpty }) {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            await Task.yield()
        }
        progress.cancel()
        #expect(try await nextTestValue(from: completion, timeout: progressCancellationTimeout) == true)
        #expect(ext.accountReadyLock.withLock { ext.accountReadyWaiters.isEmpty })
    }

    @Test func cancelledContentFetchFinishesBeforeAccountSetup() async throws {
        let ext = makeExtension()
        defer {
            // Release a stranded waiter if the cancellation bridge regresses.
            ext.signalAccountReady()
            ext.invalidate()
        }
        let (completion, completionContinuation) = AsyncStream<Error?>.makeStream()
        defer { completionContinuation.finish() }

        try await confirmation("Content fetch completes once", expectedCount: 1) { completed in
            let progress = ext.fetchContents(for: .rootContainer, version: nil, request: NSFileProviderRequest()) { url, item, error in
                #expect(url == nil)
                #expect(item == nil)
                completed()
                completionContinuation.yield(error)
                completionContinuation.finish()
            }
            progress.cancel()

            let error = try #require(try await nextTestValue(from: completion, timeout: progressCancellationTimeout))
            #expect((error as? CocoaError)?.code == .userCancelled)
            #expect(ext.ncAccount == nil)
            #expect(progress.cancellationHandler == nil)
            #expect(ext.accountReadyLock.withLock { ext.accountReadyWaiters.isEmpty })
            #expect(ext.actionsLock.withLock { ext.syncActions.isEmpty && ext.errorActions.isEmpty })
        }
    }

    ///
    /// An account already in place with its database is returned without waiting at all.
    ///
    @Test func returnsImmediatelyWhenAccountIsAlreadySetUp() async throws {
        let ext = makeExtension()
        ext.ncAccount = Self.account
        ext.dbManager = await Self.makeDatabase()

        let account = try await ext.awaitAccount(timeoutNanoseconds: 0)

        #expect(account == Self.account)
    }

    ///
    /// Setup publishes the account before its database, so a request arriving in between waits for the database too.
    ///
    @Test func waitsForTheDatabaseOfAPublishedAccount() async throws {
        let ext = makeExtension()
        defer { ext.invalidate() }
        ext.ncAccount = Self.account
        let (waiting, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let task = Task {
            try? await ext.awaitAccount(timeoutNanoseconds: UInt64.max) {
                continuation.yield(())
            }
        }
        defer { task.cancel() }

        try #require(try await nextTestValue(from: waiting) != nil)
        ext.dbManager = await Self.makeDatabase()
        ext.signalAccountReady()

        #expect(try await testTaskValue(of: task) == Self.account)
    }

    ///
    /// The waiting case: a request arrives first, the account lands while it is parked, and the
    /// request proceeds instead of failing.
    ///
    @Test func waitsForAnAccountThatArrivesLater() async throws {
        let ext = makeExtension()

        async let awaited = ext.awaitAccount(timeoutNanoseconds: 10_000_000_000)

        try await Task.sleep(for: .milliseconds(200))
        ext.ncAccount = Self.account
        ext.dbManager = await Self.makeDatabase()
        ext.signalAccountReady()

        let account = try await awaited

        #expect(account == Self.account, "A request parked before setup must proceed once the account lands.")
    }

    ///
    /// A domain that never gets an account fails after the timeout rather than hanging forever.
    ///
    @Test func givesUpAfterTheTimeoutWhenNoAccountArrives() async {
        let ext = makeExtension()
        let timeout = Duration.milliseconds(300)

        let started = ContinuousClock().now

        await #expect(throws: NSFileProviderError(.notAuthenticated)) {
            try await ext.awaitAccount(timeoutNanoseconds: 300_000_000)
        }

        #expect(ContinuousClock().now - started >= timeout)
    }

    ///
    /// Several parked requests are all released by the single setup completion.
    ///
    @Test func releasesEveryParkedWaiter() async throws {
        let ext = makeExtension()

        async let first = ext.awaitAccount(timeoutNanoseconds: 10_000_000_000)
        async let second = ext.awaitAccount(timeoutNanoseconds: 10_000_000_000)
        async let third = ext.awaitAccount(timeoutNanoseconds: 10_000_000_000)

        try await Task.sleep(for: .milliseconds(200))
        ext.ncAccount = Self.account
        ext.dbManager = await Self.makeDatabase()
        ext.signalAccountReady()

        let results = try await [first, second, third]

        #expect(results == [Self.account, Self.account, Self.account])
    }
}
