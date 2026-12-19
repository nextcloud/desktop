//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
import XCTest

/// Regression coverage for https://github.com/nextcloud/desktop/issues/10053.
///
/// When the main app connects on launch, the extension must report its *current* state — even when
/// it is idle — so the app starts from an accurate status instead of falling back to the misleading
/// "Some files could not be synced!" message. The connect-time report previously went through the
/// edge-triggered `updatedSyncStateReporting(oldActions:)`, which deliberately bails when sync
/// activity has not changed; an idle extension therefore reported nothing at all. `reportCurrentSyncState()`
/// must instead always emit a report.
final class ReportCurrentSyncStateTests: NextcloudFileProviderKitTestCase {
    private let itemA = NSFileProviderItemIdentifier("item-a")
    private let itemB = NSFileProviderItemIdentifier("item-b")
    private let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("test-domain-10053"), displayName: "Test")
    private var databaseDirectory: URL!

    override func setUp() {
        super.setUp()
        databaseDirectory = makeDatabaseDirectory()
    }

    /// The domain's database as a new process opens it, so failures stored by an earlier one are in it.
    private func openDatabase() throws -> FilesDatabaseManager {
        try FilesDatabaseManager(
            account: Account(user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd"),
            databaseDirectory: databaseDirectory,
            fileProviderDomainIdentifier: domain.identifier,
            log: FileProviderLogMock()
        )
    }

    /// An extension after account setup, for the same domain each time, as after a restart. `lookUpItem` stands in for File Provider's lookup.
    private func makeExtension(
        restored: Bool = true,
        lookUpItem: @escaping @Sendable (NSFileProviderItemIdentifier) async throws -> Void = { _ in }
    ) -> FileProviderExtension {
        let ext = FileProviderExtension(domain: domain, ncKit: .shared, lookUpItem: lookUpItem)
        if restored {
            let database = try! openDatabase()
            ext.dbManager = database
            ext.restoreStoredFailures(from: database)
        }
        return ext
    }

    /// An extension whose lookup reports `vanished` as gone.
    private func makeExtension(vanished: Set<NSFileProviderItemIdentifier>) -> FileProviderExtension {
        makeExtension { identifier in
            if vanished.contains(identifier) {
                throw NSFileProviderError(.noSuchItem)
            }
        }
    }

    private func complete(_ ext: FileProviderExtension, item: NSFileProviderItemIdentifier, error: Error?) {
        let actionId = UUID()
        ext.insertSyncAction(actionId)
        ext.completeSyncAction(actionId, item: item, error: error) { ("/Folder/\(item.rawValue)", item.rawValue) }
    }

    /// The fresh-launch case from the bug report: no sync activity, so the resting state is "all good".
    func testReportsFinishedWhenIdle() {
        let ext = makeExtension()
        let proxy = SyncStatusCapturingAppProxy()
        ext.app = proxy

        ext.reportCurrentSyncState()

        XCTAssertEqual(proxy.reportedSyncStatuses, ["SYNC_FINISHED"])
    }

    func testCompletedOrCancelledActionReportsFinished() {
        let errors: [Error?] = [nil, CocoaError(.userCancelled), NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)]
        for error in errors {
            let ext = makeExtension()
            let proxy = SyncStatusCapturingAppProxy()
            ext.app = proxy

            complete(ext, item: itemA, error: error)

            XCTAssertEqual(proxy.reportedSyncStatuses, ["SYNC_STARTED", "SYNC_FINISHED"])
            XCTAssertTrue(ext.syncActions.isEmpty)
            XCTAssertTrue(ext.failedItems.isEmpty)
            XCTAssertTrue(proxy.reportedFailures.isEmpty)
        }
    }

    func testFailedActionReportsItemBeforeFailure() {
        let ext = makeExtension()
        let proxy = SyncStatusCapturingAppProxy()
        ext.app = proxy

        complete(ext, item: itemA, error: NSFileProviderError(.serverUnreachable))

        XCTAssertEqual(proxy.events, ["status:SYNC_STARTED", "failed:\(itemA.rawValue)", "status:SYNC_FAILED"])
        XCTAssertTrue(ext.syncActions.isEmpty)
        XCTAssertEqual(proxy.reportedFailures, [
            .init(
                itemIdentifier: itemA.rawValue,
                relativePath: "/Folder/item-a",
                fileName: "item-a",
                reason: ItemFailureReporter.reason(for: NSFileProviderError(.serverUnreachable))
            )
        ])
    }

    /// A setup that succeeds after a failed one ends the failure it reported.
    func testSuccessfulSetupClearsFailedSetup() throws {
        let ext = makeExtension(restored: false)
        let proxy = SyncStatusCapturingAppProxy()
        ext.app = proxy
        ext.setupFailed = true

        try ext.restoreStoredFailures(from: openDatabase())

        XCTAssertEqual(proxy.reportedSyncStatuses, ["SYNC_FINISHED"])
    }

    /// The red and green flip from https://github.com/nextcloud/desktop/issues/11102: other work finishing must not hide an item that still fails.
    func testOtherItemSucceedingKeepsFailure() {
        let ext = makeExtension()
        let proxy = SyncStatusCapturingAppProxy()
        ext.app = proxy

        complete(ext, item: itemA, error: NSFileProviderError(.serverUnreachable))
        complete(ext, item: itemB, error: nil)

        XCTAssertEqual(proxy.reportedSyncStatuses, ["SYNC_STARTED", "SYNC_FAILED", "SYNC_STARTED", "SYNC_FAILED"])
        XCTAssertEqual(Array(ext.failedItems.keys), [itemA])
        XCTAssertTrue(proxy.resolvedItemIdentifiers.isEmpty)

        complete(ext, item: itemA, error: nil)

        XCTAssertEqual(proxy.reportedSyncStatuses.last, "SYNC_FINISHED")
        XCTAssertEqual(proxy.resolvedItemIdentifiers, [itemA.rawValue])
        XCTAssertTrue(ext.failedItems.isEmpty)
    }

    /// macOS restarts the extension process at will; the new process must not report the account as synchronized while an item still fails.
    func testRestartedExtensionKeepsFailures() throws {
        complete(makeExtension(), item: itemA, error: NSFileProviderError(.serverUnreachable))
        complete(makeExtension(), item: itemB, error: NSFileProviderError(.serverUnreachable))
        let restarted = makeExtension(restored: false)
        let proxy = SyncStatusCapturingAppProxy()
        restarted.app = proxy

        // The app asks for the state before it sends the account, so the database is not open yet.
        restarted.reportCurrentSyncState()
        XCTAssertEqual(proxy.reportedSyncStatuses, ["SYNC_STARTED"])

        let database = try openDatabase()
        restarted.dbManager = database
        restarted.restoreStoredFailures(from: database)

        XCTAssertEqual(proxy.reportedSyncStatuses, ["SYNC_STARTED", "SYNC_FAILED"])
        XCTAssertEqual(Set(proxy.reportedFailures.map(\.itemIdentifier)), [itemA.rawValue, itemB.rawValue])

        complete(restarted, item: itemA, error: nil)
        XCTAssertEqual(Array(makeExtension().failedItems.keys), [itemB])
    }

    /// Work refused while the account is not set up yet must not report the account as synchronized either.
    func testDrainedWorkBeforeRestoringReportsNoFinish() {
        let ext = makeExtension(restored: false)
        let proxy = SyncStatusCapturingAppProxy()
        ext.app = proxy

        let actionId = UUID()
        ext.insertSyncAction(actionId)
        ext.removeSyncAction(actionId)

        XCTAssertEqual(proxy.reportedSyncStatuses, ["SYNC_STARTED", "SYNC_STARTED"])
    }

    /// An item that never reached the server is deleted without a `deleteItem` call, so only a lookup notices.
    func testVanishedFailureIsForgotten() async {
        let ext = makeExtension(vanished: [itemA])
        let proxy = SyncStatusCapturingAppProxy()
        ext.app = proxy
        complete(ext, item: itemA, error: NSFileProviderError(.serverUnreachable))
        complete(ext, item: itemB, error: NSFileProviderError(.serverUnreachable))

        await ext.forgetVanishedFailures()

        XCTAssertEqual(proxy.resolvedItemIdentifiers, [itemA.rawValue])
        XCTAssertEqual(Array(ext.failedItems.keys), [itemB])
        XCTAssertEqual(Array(makeExtension().failedItems.keys), [itemB])
        XCTAssertEqual(proxy.reportedSyncStatuses.last, "SYNC_FAILED")

        let last = makeExtension(vanished: [itemB])
        last.app = proxy
        await last.forgetVanishedFailures()

        XCTAssertEqual(proxy.reportedSyncStatuses.last, "SYNC_FINISHED")
        XCTAssertTrue(makeExtension().failedItems.isEmpty)
    }

    /// Every failure signals the working set, so during an outage the requests overlap; each must not look up every failed item again.
    func testOverlappingChecksLookUpOnce() async {
        let lookups = LookupCounter()
        let ext = makeExtension { _ in
            await lookups.increment()
            try await Task.sleep(for: .milliseconds(200))
        }
        complete(ext, item: itemA, error: NSFileProviderError(.serverUnreachable))

        async let first: Void = ext.forgetVanishedFailures()
        async let second: Void = ext.forgetVanishedFailures()
        _ = await (first, second)
        let overlapping = await lookups.count
        await ext.forgetVanishedFailures()

        XCTAssertEqual(overlapping, 1)
        let afterwards = await lookups.count
        XCTAssertEqual(afterwards, 2)
    }

    /// A failed change or deletion of an item the database knows is reported by its next attempt, and a pending deletion may have no user-visible URL.
    func testKnownItemIsNotLookedUp() async throws {
        // Both would count as vanished if looked up; only `itemB`, which has no metadata, is.
        let ext = makeExtension(vanished: [itemA, itemB])
        let database = try XCTUnwrap(ext.dbManager)
        database.addItemMetadata(SendableItemMetadata(ocId: itemA.rawValue, fileName: "item-a", account: database.account))
        complete(ext, item: itemA, error: NSFileProviderError(.serverUnreachable))
        complete(ext, item: itemB, error: NSFileProviderError(.serverUnreachable))

        await ext.forgetVanishedFailures()

        XCTAssertEqual(Array(ext.failedItems.keys), [itemA])
    }

    /// "Sync now" reaches the extension as a request for the working set's enumerator, which starts the check.
    func testWorkingSetRequestForgetsVanishedFailures() async {
        let ext = makeExtension(vanished: [itemA])
        complete(ext, item: itemA, error: NSFileProviderError(.serverUnreachable))

        // Without an account the request is refused, but the check has started.
        _ = try? ext.enumerator(for: .workingSet, request: NSFileProviderRequest())

        for _ in 0 ..< 100 where !ext.actionsLock.withLock({ ext.failedItems.isEmpty }) {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(ext.actionsLock.withLock { ext.failedItems.isEmpty })
    }

    /// A failure recorded while the lookup ran comes from a newer attempt, which found the item.
    func testFailureDuringLookupIsKept() async {
        final class ExtensionBox: @unchecked Sendable {
            weak var ext: FileProviderExtension?
        }
        let box = ExtensionBox()
        let ext = makeExtension { [itemA] _ in
            box.ext?.completeSyncAction(UUID(), item: itemA, error: NSFileProviderError(.filenameCollision)) { ("/Folder/item-a", "item-a") }
            throw NSFileProviderError(.noSuchItem)
        }
        box.ext = ext
        let proxy = SyncStatusCapturingAppProxy()
        ext.app = proxy
        complete(ext, item: itemA, error: NSFileProviderError(.serverUnreachable))

        await ext.forgetVanishedFailures()

        XCTAssertEqual(ext.failedItems[itemA]?.reason, ItemFailureReporter.reason(for: NSFileProviderError(.filenameCollision)))
        XCTAssertTrue(proxy.resolvedItemIdentifiers.isEmpty)
    }

    /// Any other lookup error, such as a domain that is not reachable right now, says nothing about the item.
    func testFailedLookupKeepsFailure() async {
        let ext = makeExtension { _ in
            throw NSFileProviderError(.serverUnreachable)
        }
        complete(ext, item: itemA, error: NSFileProviderError(.serverUnreachable))

        await ext.forgetVanishedFailures()

        XCTAssertEqual(Array(ext.failedItems.keys), [itemA])
    }

    private actor LookupCounter {
        private(set) var count = 0

        func increment() {
            count += 1
        }
    }

    func testRetryFailingTheSameWayIsReportedOnce() {
        let ext = makeExtension()
        let proxy = SyncStatusCapturingAppProxy()
        ext.app = proxy

        complete(ext, item: itemA, error: NSFileProviderError(.serverUnreachable))
        complete(ext, item: itemA, error: NSFileProviderError(.serverUnreachable))
        XCTAssertEqual(proxy.reportedFailures.count, 1)

        complete(ext, item: itemA, error: NSFileProviderError(.filenameCollision))
        XCTAssertEqual(proxy.reportedFailures.map(\.reason), [
            ItemFailureReporter.reason(for: NSFileProviderError(.serverUnreachable)),
            ItemFailureReporter.reason(for: NSFileProviderError(.filenameCollision))
        ])
    }

    func testCancelledRetryKeepsFailure() {
        let ext = makeExtension()
        let proxy = SyncStatusCapturingAppProxy()
        ext.app = proxy

        complete(ext, item: itemA, error: NSFileProviderError(.serverUnreachable))
        complete(ext, item: itemA, error: CocoaError(.userCancelled))

        XCTAssertEqual(Array(ext.failedItems.keys), [itemA])
        XCTAssertEqual(proxy.reportedSyncStatuses.last, "SYNC_FAILED")
        XCTAssertTrue(proxy.resolvedItemIdentifiers.isEmpty)
    }

    /// For `noSuchItem` the system deletes the item or creates it again under a new identifier, so the user has nothing to act on.
    func testExcludedOrUnknownItemNoLongerFails() {
        for code in [NSFileProviderError.Code.excludedFromSync, .noSuchItem] {
            let ext = makeExtension()
            let proxy = SyncStatusCapturingAppProxy()
            ext.app = proxy

            complete(ext, item: itemA, error: NSFileProviderError(.serverUnreachable))
            complete(ext, item: itemA, error: NSFileProviderError(code))

            XCTAssertTrue(ext.failedItems.isEmpty)
            XCTAssertEqual(proxy.resolvedItemIdentifiers, [itemA.rawValue])
            XCTAssertEqual(proxy.reportedSyncStatuses.last, "SYNC_FINISHED")
        }
    }

    /// macOS does not retry an item over quota by itself, so the item is listed like any other failure until it syncs.
    func testQuotaFailureIsListedUntilResolved() {
        let ext = makeExtension()
        let proxy = SyncStatusCapturingAppProxy()
        ext.app = proxy

        complete(ext, item: itemA, error: NSFileProviderError(.serverUnreachable))
        complete(ext, item: itemA, error: NSFileProviderError(.insufficientQuota))

        XCTAssertEqual(proxy.reportedFailures.map(\.reason), [
            ItemFailureReporter.reason(for: NSFileProviderError(.serverUnreachable)),
            ItemFailureReporter.reason(for: NSFileProviderError(.insufficientQuota))
        ])
        XCTAssertTrue(proxy.resolvedItemIdentifiers.isEmpty)
        XCTAssertEqual(proxy.reportedSyncStatuses.last, "SYNC_FAILED")

        complete(ext, item: itemA, error: nil)

        XCTAssertEqual(proxy.resolvedItemIdentifiers, [itemA.rawValue])
        XCTAssertEqual(proxy.reportedSyncStatuses.last, "SYNC_FINISHED")
    }

    func testCancelledActionPreservesOtherActionsAndFailures() {
        let ext = makeExtension()
        let proxy = SyncStatusCapturingAppProxy()
        ext.app = proxy
        let cancelledId = UUID()
        let runningId = UUID()
        let failedId = UUID()
        ext.insertSyncAction(cancelledId)
        ext.insertSyncAction(runningId)
        ext.insertSyncAction(failedId)
        ext.completeSyncAction(failedId, item: itemA, error: NSFileProviderError(.serverUnreachable)) { ("/item-a", "item-a") }

        ext.completeSyncAction(cancelledId, item: itemB, error: CocoaError(.userCancelled)) { ("/item-b", "item-b") }

        XCTAssertEqual(ext.syncActions, [runningId])
        XCTAssertEqual(Array(ext.failedItems.keys), [itemA])
        XCTAssertEqual(proxy.reportedSyncStatuses, ["SYNC_STARTED"])
        ext.completeSyncAction(runningId, item: itemB, error: nil) { ("/item-b", "item-b") }
        XCTAssertEqual(proxy.reportedSyncStatuses, ["SYNC_STARTED", "SYNC_FAILED"])
    }

    func testReportsStartedWhileSyncing() {
        let ext = makeExtension()
        let proxy = SyncStatusCapturingAppProxy()
        ext.app = proxy
        ext.syncActions.insert(UUID())

        ext.reportCurrentSyncState()

        XCTAssertEqual(proxy.reportedSyncStatuses, ["SYNC_STARTED"])
    }

    /// An app that connects after the failure still learns which item fails.
    func testReportsFailedItemsWhenOnlyFailuresPending() {
        let ext = makeExtension()
        let proxy = SyncStatusCapturingAppProxy()
        ext.app = proxy
        ext.failedItems[itemA] = .init(relativePath: "/Folder/item-a", fileName: "item-a", reason: "Reason")

        ext.reportCurrentSyncState()

        XCTAssertEqual(proxy.reportedFailures, [.init(itemIdentifier: itemA.rawValue, relativePath: "/Folder/item-a", fileName: "item-a", reason: "Reason")])
        XCTAssertEqual(proxy.events, ["failed:\(itemA.rawValue)", "status:SYNC_FAILED"])
    }

    /// A missing app proxy (main app not running) must be a silent no-op, never a crash.
    func testWithoutProxyDoesNotCrash() {
        let ext = makeExtension()
        complete(ext, item: itemA, error: NSFileProviderError(.serverUnreachable))
        ext.reportCurrentSyncState()
    }
}
