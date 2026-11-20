//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

//
//  Reproducing tests for "server-side changes intermittently do not surface in the
//  macOS File Provider domain". See the investigation plan
//  (i-frequently-receive-reports-clever-karp).
//
//  Background
//  ----------
//  When the main app learns of a remote change (notify_push fileId / files signal, or
//  root-ETag polling) it ultimately calls `notifyChange()`, which signals ONLY the
//  `.workingSet` enumerator. So the working-set change path is the only extension code a
//  push/poll signal drives. That path is:
//
//      enumerateChanges(.workingSet)
//        -> scanMaterialisedItemsForRemoteChanges()  // PROPFINDs every *materialized* item,
//                                                    // writes fresh metadata + syncTime to the DB
//        -> pendingWorkingSetChanges(since: anchor)  // re-derives the report from the DB by
//                                                    // `syncTime > anchorDate` (+ a child scan)
//        -> observer.didUpdate / didDeleteItems
//
//  These tests mutate the mock "server" and then run the *real* working-set path, asserting
//  the change reaches `MockChangeObserver`. The header comment of each test records which
//  suspect (S1/S2/S4) it probes.
//
//  Three of them reproduced real silent-drops in the enumerator/DB change-derivation logic and
//  now pass after the fixes (see inline "Regression guard (Sx)" notes):
//    - S1/S2: `scanMaterialisedItemsForRemoteChanges` now returns the changes it discovers (reported
//      directly) and recurses into changed subdirectories, instead of relying on the lossy
//      `syncTime`-based reconstruction in `pendingWorkingSetChanges`.
//    - S4: `isInSameDatabaseStoreableRemoteState` now also compares `size`.
//
//  None of these tests require any test-only mock changes.
//

@preconcurrency import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
@testable import TestInterface
import XCTest

final class RemoteChangePropagationTests: NextcloudFileProviderKitTestCase {
    static let account = Account(
        user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd"
    )

    static let dbManager = try! FilesDatabaseManager(
        account: account,
        databaseDirectory: makeDatabaseDirectory(),
        fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"),
        log: FileProviderLogMock()
    )

    // Seeded rows are stamped well before the anchor so they do not spuriously match the
    // `syncTime > anchorDate` window; the working-set scan stamps fresh rows at "now".
    let oldSyncTime = Date(timeIntervalSinceNow: -600) // 10 minutes ago
    let anchorDate = Date(timeIntervalSinceNow: -300) // 5 minutes ago

    var rootItem: MockRemoteItem!

    override func setUp() {
        super.setUp()
        try! Self.dbManager.removeAllRowsForTesting()
        rootItem = MockRemoteItem.rootItem(account: Self.account)
    }

    // MARK: - Helpers

    /// Seed a DB row from `item`'s *current* state, with explicit materialization flags and a
    /// pre-anchor `syncTime`. Call this BEFORE mutating the mock item's `versionIdentifier`, so the
    /// DB holds the "old" state and the mock returns the "new" state on the next PROPFIND.
    @discardableResult
    private func seed(
        _ item: MockRemoteItem,
        downloaded: Bool = false,
        visitedDirectory: Bool = false,
        keepDownloaded: Bool = false,
        syncTime: Date? = nil
    ) -> SendableItemMetadata {
        var metadata = item.toItemMetadata(account: Self.account)
        metadata.downloaded = downloaded
        metadata.visitedDirectory = visitedDirectory
        metadata.keepDownloaded = keepDownloaded
        metadata.syncTime = syncTime ?? oldSyncTime
        Self.dbManager.addItemMetadata(metadata)
        return metadata
    }

    private func makeFolder(name: String, parent: MockRemoteItem, etag: String) -> MockRemoteItem {
        let folder = MockRemoteItem(
            identifier: name,
            versionIdentifier: etag,
            name: name,
            remotePath: parent.remotePath + "/" + name,
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        folder.parent = parent
        parent.children.append(folder)
        return folder
    }

    private func makeFile(
        name: String, parent: MockRemoteItem, etag: String, data: Data = Data([1, 2, 3])
    ) -> MockRemoteItem {
        let file = MockRemoteItem(
            identifier: name,
            versionIdentifier: etag,
            name: name,
            remotePath: parent.remotePath + "/" + name,
            data: data,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        file.parent = parent
        parent.children.append(file)
        return file
    }

    private func runWorkingSetChanges(
        _ remoteInterface: MockRemoteInterface,
        from anchor: NSFileProviderSyncAnchor? = nil,
        manager: FilesDatabaseManager? = nil
    ) async throws -> MockChangeObserver {
        let manager = manager ?? Self.dbManager
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: manager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges(from: anchor ?? Enumerator.syncAnchor(at: anchorDate, storeIdentity: manager.storeIdentity))
        return observer
    }

    private func reportedIds(_ observer: MockChangeObserver) -> Set<String> {
        Set(observer.changedItems.map(\.itemIdentifier.rawValue))
    }

    // MARK: - Tests

    private func crossFolderUploadMove() -> (
        source: MockRemoteItem,
        destination: MockRemoteItem,
        original: MockRemoteItem,
        replacement: MockRemoteItem
    ) {
        let outer = makeFolder(name: "outer", parent: rootItem, etag: "outer-v1")
        let source = makeFolder(name: "source", parent: outer, etag: "source-v1")
        let middle = makeFolder(name: "middle", parent: outer, etag: "middle-v1")
        let destination = makeFolder(name: "destination", parent: middle, etag: "destination-v1")
        let original = makeFile(name: "report.txt", parent: source, etag: "original-v1")
        let tracked = makeFile(name: "tracked.txt", parent: destination, etag: "tracked-v1")
        for folder in [outer, source, middle, destination] {
            seed(folder, visitedDirectory: true)
        }
        seed(tracked, downloaded: true)
        var pending = seed(original, downloaded: true)
        pending.status = Status.uploadError.rawValue
        pending.uploaded = false
        Self.dbManager.addItemMetadata(pending)

        let originalPath = original.remotePath
        source.children.removeAll()
        original.parent = destination
        original.remotePath = destination.remotePath + "/" + original.name
        destination.children.append(original)

        let replacement = makeFile(name: "replacement.txt", parent: source, etag: "replacement-v1")
        replacement.name = original.name
        replacement.remotePath = originalPath
        return (source, destination, original, replacement)
    }

    func testOpeningAnUnvisitedDestinationIncludesItInTheNextScan() async throws {
        let (source, destination, original, replacement) = crossFolderUploadMove()
        let trackedFile = try XCTUnwrap(destination.children.first { $0.identifier != original.identifier })
        Self.dbManager.setMaterializationStates([
            (ocId: destination.identifier, downloaded: nil, visitedDirectory: false),
            (ocId: trackedFile.identifier, downloaded: false, visitedDirectory: nil)
        ])
        let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(destination.identifier),
            account: Self.account,
            remoteInterface: remote,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let items = MockEnumerationObserver(enumerator: enumerator)

        do {
            try await items.enumerateItems()
            XCTFail("The folder cannot be published until the upload's old parent has been read.")
        } catch {
            XCTAssertEqual((error as NSError).code, NSFileProviderError.cannotSynchronize.rawValue)
        }
        XCTAssertTrue(items.items.isEmpty)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: original.identifier)?.serverUrl, source.remotePath)

        let changes = try await runWorkingSetChanges(remote)

        XCTAssertTrue(reportedIds(changes).contains(original.identifier))
        XCTAssertTrue(reportedIds(changes).contains(replacement.identifier))
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: original.identifier)?.serverUrl, destination.remotePath)
        XCTAssertTrue(changes.deletedItemIdentifiers.isEmpty)
    }

    func testWorkingSetKeepsBothMovedFilesWhenTheirOldNamesAreReused() async throws {
        let (source, destination, original, replacement) = crossFolderUploadMove()
        let otherFolder = makeFolder(name: "other", parent: rootItem, etag: "other-v1")
        let thirdFile = makeFile(name: "vacated.txt", parent: otherFolder, etag: "third-v1")
        seed(otherFolder, visitedDirectory: false)

        var oldReplacement = replacement.toItemMetadata(account: Self.account)
        oldReplacement.serverUrl = otherFolder.remotePath
        oldReplacement.apply(fileName: thirdFile.name)
        oldReplacement.downloaded = true
        oldReplacement.keepDownloaded = true
        Self.dbManager.addItemMetadata(oldReplacement)

        let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let pending = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: original.identifier))
        let attempted = try XCTUnwrap(Self.dbManager.setStatusForItemMetadata(pending, status: .uploading))

        let blocked = try await runWorkingSetChanges(remote)
        await MainActor.run {}
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: replacement.identifier), oldReplacement)
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: thirdFile.identifier))
        XCTAssertTrue(blocked.deletedItemIdentifiers.isEmpty)

        Self.dbManager.recordUploadFailure(
            attempted,
            errorDescription: "Precondition Failed",
            staleLockToken: nil,
            serverVersionConflict: false
        )
        let reads = EnumeratePathRecorder()
        remote.enumerateCallHandler = { path, depth, _, _, _, _, _, _ in
            XCTAssertEqual(depth, .targetAndDirectChildren)
            reads.add(path)
        }

        let observer = try await runWorkingSetChanges(remote, from: blocked.finishes.last?.anchor)

        for folder in [source, destination, otherFolder] {
            XCTAssertEqual(reads.paths.filter { $0 == folder.remotePath }.count, 1)
        }
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: original.identifier)?.serverUrl, destination.remotePath)
        let movedReplacement = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: replacement.identifier))
        XCTAssertEqual(movedReplacement.serverUrl, source.remotePath)
        XCTAssertTrue(movedReplacement.keepDownloaded)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: thirdFile.identifier)?.serverUrl, otherFolder.remotePath)
        let ids = observer.changedItems.map(\.itemIdentifier.rawValue)
        let originalIndex = try XCTUnwrap(ids.firstIndex(of: original.identifier))
        let replacementIndex = try XCTUnwrap(ids.firstIndex(of: replacement.identifier))
        let thirdIndex = try XCTUnwrap(ids.firstIndex(of: thirdFile.identifier))
        XCTAssertLessThan(originalIndex, replacementIndex)
        XCTAssertLessThan(replacementIndex, thirdIndex)
        XCTAssertTrue(observer.deletedItemIdentifiers.isEmpty)
    }

    func testWorkingSetRetriesFailedSourceListingAfterReopeningDatabase() async throws {
        let (source, destination, original, replacement) = crossFolderUploadMove()
        let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let reads = EnumeratePathRecorder()
        remote.enumerateErrorBySuffix = [source.remotePath: NKError(statusCode: 503, fallbackDescription: "Unavailable")]
        remote.enumerateCallHandler = { path, _, _, _, _, _, _, _ in
            guard path == source.remotePath else { return }
            reads.add(path)
        }

        let first = try await runWorkingSetChanges(remote)
        await MainActor.run {} // The final delivery acknowledgement follows the observer callback on the main actor.
        XCTAssertEqual(reads.paths.count, 1)
        XCTAssertEqual(first.finishes.last?.anchor, Enumerator.syncAnchor(at: anchorDate, storeIdentity: Self.dbManager.storeIdentity))
        XCTAssertFalse(reportedIds(first).contains(original.identifier))
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: original.identifier)?.serverUrl, source.remotePath)
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: replacement.identifier))

        let database = try XCTUnwrap(Self.dbManager.databaseURL)
        let reopened = try FilesDatabaseManager(
            account: Self.account,
            databaseDirectory: database.deletingLastPathComponent(),
            fileProviderDomainIdentifier: .init(database.deletingPathExtension().lastPathComponent),
            log: FileProviderLogMock()
        )
        remote.enumerateErrorBySuffix = [:]
        let second = try await runWorkingSetChanges(remote, from: first.finishes.last?.anchor, manager: reopened)
        await MainActor.run {}

        XCTAssertEqual(reads.paths.count, 2)
        XCTAssertTrue(reportedIds(second).contains(original.identifier))
        XCTAssertTrue(reportedIds(second).contains(replacement.identifier))
        XCTAssertEqual(reopened.itemMetadata(ocId: original.identifier)?.serverUrl, destination.remotePath)
        XCTAssertEqual(reopened.itemMetadata(ocId: replacement.identifier)?.serverUrl, source.remotePath)
        XCTAssertTrue(second.deletedItemIdentifiers.isEmpty)
    }

    func testMaterializedFileChangeIsReported() async throws {
        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        let file = makeFile(name: "itemA", parent: folder, etag: "itemA-v1")

        seed(folder, visitedDirectory: true)
        seed(file, downloaded: true) // materialized

        // Server-side change to the materialized file.
        file.versionIdentifier = "itemA-v2"
        file.modificationDate = Date()

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertNil(observer.error)
        XCTAssertTrue(
            reportedIds(observer).contains(file.identifier),
            "A materialized file changed on the server must be reported as updated."
        )
    }

    /// Regression for ticket 96101301: an app "safe save" (create -> delete -> recreate) rotates the
    /// ocId, so one logical path ends up with a stale ghost row (gone from the server) beside the live,
    /// recreated file. During the working-set scan the parent depth-1 read reconciles the stale ocId as
    /// gone and the scan persists that tombstone via `addItemMetadata`. Before the fix, the tombstone's
    /// `evictLogicalDuplicates` soft-deleted the LIVE sibling, and both ocIds were reported deleted — so
    /// the freshly saved file vanished from Finder even though it was live on the server. The live row
    /// must survive and be reported updated (not deleted); the genuinely-gone ghost must still be
    /// reported deleted.
    func testAtomicSaveRecreateDoesNotDeleteLiveItemFromWorkingSet() async throws {
        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        // The live, recreated file that currently exists on the server at this path.
        let liveFile = makeFile(name: "TEST 1.pdf", parent: folder, etag: "pdf-v1")

        seed(folder, visitedDirectory: true)
        seed(liveFile, downloaded: true) // materialized live file

        // Seed a stale ghost row at the SAME logical address (same serverUrl + fileName) but a
        // different ocId, NOT present on the mock server. `uploaded == true` so the depth-1 read's
        // delete reconciliation considers it. This stands in for the first "safe save" write whose
        // ocId the server rotated away.
        let storedLive = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: liveFile.identifier))
        var ghost = SendableItemMetadata.rawRow(ocId: "staleGhost")
        ghost.account = Self.account.ncKitAccount
        ghost.serverUrl = storedLive.serverUrl
        ghost.fileName = storedLive.fileName
        ghost.uploaded = true
        ghost.syncTime = oldSyncTime
        try Self.dbManager.insertForTesting(ghost)

        // The live file also changed on the server (the recreate), so it is a genuine update.
        liveFile.versionIdentifier = "pdf-v2"
        liveFile.modificationDate = Date()

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertNil(observer.error)

        // The live row must NOT be soft-deleted by the ghost's eviction (primary regression guard).
        let liveAfter = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: liveFile.identifier))
        XCTAssertFalse(
            liveAfter.deleted,
            "The live recreated file must not be soft-deleted when the stale ghost's tombstone is persisted."
        )

        let deletedIds = Set(observer.deletedItemIdentifiers.map(\.rawValue))
        XCTAssertFalse(
            deletedIds.contains(liveFile.identifier),
            "The live recreated file must not be reported deleted to the framework."
        )
        XCTAssertTrue(
            reportedIds(observer).contains(liveFile.identifier),
            "The live recreated file must be reported as an update."
        )
        XCTAssertTrue(
            deletedIds.contains("staleGhost"),
            "The genuinely-gone stale ocId must still be reported deleted."
        )
    }

    /// A delivered deletion must remain durable until the framework acknowledges the finished batch.
    /// The first observer is paused immediately before its finish callback returns; a second
    /// enumerator using the original anchor must then receive the same downloaded and placeholder
    /// deletions instead of seeing an already-consumed queue.
    func testWorkingSetDeletionIsReplayedUntilObserverAcknowledges() async throws {
        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        let downloaded = makeFile(name: "downloaded", parent: folder, etag: "downloaded-v1")
        let placeholder = makeFile(name: "placeholder", parent: folder, etag: "placeholder-v1")

        seed(folder, visitedDirectory: true)
        seed(downloaded, downloaded: true)
        seed(placeholder)

        folder.children = []

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let inputAnchor = Enumerator.syncAnchor(at: anchorDate, storeIdentity: Self.dbManager.storeIdentity)
        let firstEnumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let firstObserver = MockChangeObserver(enumerator: firstEnumerator)
        let finishEntered = expectation(description: "First observer reaches the acknowledgement boundary")
        let releaseFinish = DispatchSemaphore(value: 0)
        firstObserver.beforeFinishEnumeratingChanges = {
            finishEntered.fulfill()
            _ = releaseFinish.wait(timeout: .distantFuture)
        }
        defer { releaseFinish.signal() }

        firstEnumerator.enumerateChanges(for: firstObserver, from: inputAnchor)

        await fulfillment(of: [finishEntered], timeout: 5)
        XCTAssertEqual(
            Set(firstObserver.deletedItemIdentifiers.map(\.rawValue)),
            Set([downloaded.identifier, placeholder.identifier])
        )

        let secondEnumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let secondObserver = MockChangeObserver(enumerator: secondEnumerator)
        let expectedDeletedIds = Set([downloaded.identifier, placeholder.identifier])
        let replayExpectation = expectation(description: "Second observer receives the replayed deletions")
        let secondFinishExpectation = expectation(description: "Second observer finishes the replayed batch")
        secondObserver.didDeleteItemsHandler = { identifiers in
            if Set(identifiers.map(\.rawValue)) == expectedDeletedIds {
                replayExpectation.fulfill()
            }
        }
        secondObserver.beforeFinishEnumeratingChanges = {
            secondFinishExpectation.fulfill()
        }
        // The first observer deliberately blocks the main actor until its acknowledgement is released.
        // Start the replacement enumerator from a background queue so it can observe the durable pending
        // batch while that callback is still blocked, matching File Provider's independent callbacks.
        DispatchQueue.global().async {
            secondEnumerator.enumerateChanges(for: secondObserver, from: inputAnchor)
        }

        await fulfillment(of: [replayExpectation], timeout: 5)

        XCTAssertNil(secondObserver.error)
        XCTAssertEqual(
            Set(secondObserver.deletedItemIdentifiers.map(\.rawValue)),
            Set([downloaded.identifier, placeholder.identifier]),
            "An interrupted delivery must be replayed from the original anchor."
        )

        let cleanupExpectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                Self.dbManager.itemMetadata(ocId: downloaded.identifier) == nil
                    && Self.dbManager.itemMetadata(ocId: placeholder.identifier) == nil
            },
            object: NSObject()
        )
        releaseFinish.signal()

        await fulfillment(of: [cleanupExpectation, secondFinishExpectation], timeout: 5)
        XCTAssertNil(firstObserver.error)
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: downloaded.identifier))
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: placeholder.identifier))
    }

    /// Scenario A (S1/S2 control): a NON-materialized file changed inside a visited (materialized)
    /// folder, AND the folder's ETag is bumped too (a well-behaved server propagates child changes
    /// up to the parent's ETag). Expected to PASS — the parent's bumped `syncTime` lets the child
    /// scan in `pendingWorkingSetChanges` pick up the changed child.
    func testChangedChildSurfacesWhenParentEtagAlsoBumped() async throws {
        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        let file = makeFile(name: "itemA", parent: folder, etag: "itemA-v1")

        seed(folder, visitedDirectory: true)
        seed(file, downloaded: false) // NOT materialized

        // Child changed; parent ETag bumped to reflect it (well-behaved server).
        file.versionIdentifier = "itemA-v2"
        file.modificationDate = Date()
        folder.versionIdentifier = "folder-v2"

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertNil(observer.error)
        XCTAssertTrue(
            reportedIds(observer).contains(file.identifier),
            "A changed child in a visited folder should be reported when the parent ETag is bumped."
        )
    }

    /// Scenario B (S1/S2): same as A but the parent folder's ETag is NOT bumped. This probes how
    /// strongly the working-set report depends on the parent directory's `syncTime` being advanced.
    /// The change is written to the DB by `scanMaterialisedItemsForRemoteChanges` but
    /// `pendingWorkingSetChanges` only scans children of directories that are themselves in the
    /// materialized-and-changed set — so a non-materialized child whose parent did not change may be
    /// dropped. Asserts the desired behaviour (child reported); a FAILURE documents the dependency.
    func testChangedChildSurfacesWhenParentEtagUnchanged() async throws {
        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        let file = makeFile(name: "itemA", parent: folder, etag: "itemA-v1")

        seed(folder, visitedDirectory: true)
        seed(file, downloaded: false) // NOT materialized

        // Child changed; parent ETag deliberately left unchanged.
        file.versionIdentifier = "itemA-v2"
        file.modificationDate = Date()

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertNil(observer.error)
        // Regression guard (S1/S2): the changed child is now reported because
        // scanMaterialisedItemsForRemoteChanges returns it directly, rather than being gated on the
        // parent folder's syncTime via pendingWorkingSetChanges.
        XCTAssertTrue(
            reportedIds(observer).contains(file.identifier),
            "A changed non-materialized child should surface even if the parent folder ETag did not change."
        )
    }

    /// Scenario C (S1 headline — bounded recursion): a change to a grandchild file under a NON-visited
    /// subdirectory of a visited folder. `scanMaterialisedItemsForRemoteChanges` reads the visited
    /// folder only at depth 1, so it sees the changed subdirectory but not the grandchild. The fix
    /// enqueues the changed subdirectory and scans it — BUT only because the subtree contains a
    /// materialised item (a downloaded sibling `anchor`), which is what makes the working set care
    /// about it. So the grandchild's change is discovered, persisted and reported rather than dropped
    /// behind the depth-1 read. The companion test below proves the complementary bound: a changed
    /// subtree with NOTHING materialised inside is deliberately NOT crawled.
    func testDeepChangeUnderNonVisitedSubfolderWithMaterializedDescendantIsReported() async throws {
        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        let childFolder = makeFolder(name: "childFolder", parent: folder, etag: "child-v1")
        let grandchild = makeFile(name: "itemX", parent: childFolder, etag: "itemX-v1")
        // A downloaded (materialized) sibling makes `childFolder`'s subtree part of the working set,
        // so the scan is allowed to descend into the changed `childFolder`.
        let anchor = makeFile(name: "anchor", parent: childFolder, etag: "anchor-v1")

        seed(folder, visitedDirectory: true) // materialized
        seed(childFolder, visitedDirectory: false) // NOT materialized, but known in DB
        seed(grandchild, downloaded: false) // NOT materialized, but known in DB
        seed(anchor, downloaded: true) // materialized descendant — justifies descent

        // Well-behaved server: every ancestor ETag bumped along with the grandchild's change.
        grandchild.versionIdentifier = "itemX-v2"
        grandchild.modificationDate = Date()
        childFolder.versionIdentifier = "child-v2"
        folder.versionIdentifier = "folder-v2"

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertNil(observer.error)
        // Regression guard (S1 headline): scanMaterialisedItemsForRemoteChanges enqueues the changed
        // subfolder (its subtree holds a materialised item) and scans it, so the grandchild surfaces.
        XCTAssertTrue(
            reportedIds(observer).contains(grandchild.identifier),
            "A change to a grandchild under a non-visited subfolder with a materialized descendant should surface."
        )
    }

    /// Scenario D (PROPFIND-storm guard): a sibling subtree that the server reports as changed (its
    /// ETag bubbled up) but which the user NEVER opened — nothing inside it is materialised, and its
    /// children are brand new on the server. `scanMaterialisedItemsForRemoteChanges` must report the
    /// sibling directory's own change but must NOT recurse into it; otherwise a single working-set
    /// signal on a freshly activated / sparse domain walks entire never-visited subtrees (observed:
    /// ~1700 PROPFINDs to depth 7 from one push). Verifies no enumerate call is ever issued into the
    /// sibling subtree and that its never-enumerated descendants are not reported.
    func testChangedUnmaterializedSiblingSubtreeIsNotCrawled() async throws {
        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")

        // A `Talk`-like sibling: known in the DB (it was listed when `folder`'s parent was enumerated)
        // but never visited, so nothing under it is materialized.
        let siblingFolder = makeFolder(name: "SiblingFolder", parent: folder, etag: "sibling-v1")
        // Children that exist on the server but have never been enumerated -> no DB rows -> classified
        // NEW; these are exactly what the old code crawled into.
        let newSub = makeFolder(name: "NewSub", parent: siblingFolder, etag: "newsub-v1")
        let newLeaf = makeFile(name: "newLeaf", parent: newSub, etag: "newleaf-v1")

        seed(folder, visitedDirectory: true) // materialized -> seeds the scan
        seed(siblingFolder, visitedDirectory: false) // known but NOT materialized
        // newSub / newLeaf intentionally NOT seeded -> NEW on the next read.

        // Server bumps the sibling's ETag (a change happened somewhere inside it).
        siblingFolder.versionIdentifier = "sibling-v2"
        folder.versionIdentifier = "folder-v2"

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        // Record every path the scan issues a PROPFIND for.
        let recorder = EnumeratePathRecorder()
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            recorder.add(remotePath)
        }

        let observer = try await runWorkingSetChanges(remoteInterface)
        let enumeratedPaths = recorder.paths

        XCTAssertNil(observer.error)

        // Sanity: the materialized folder itself is scanned at depth 1.
        XCTAssertTrue(
            enumeratedPaths.contains { $0.hasSuffix("/folder") },
            "The materialized folder should be read."
        )
        // The bound: the unmaterialized sibling subtree is never crawled.
        XCTAssertFalse(
            enumeratedPaths.contains { $0.contains("/SiblingFolder") },
            "A changed-but-unmaterialized sibling subtree must not be PROPFIND'd (storm guard)."
        )
        // Its never-enumerated descendants are therefore not reported.
        XCTAssertFalse(
            reportedIds(observer).contains(newSub.identifier),
            "A never-visited NEW subdirectory must not surface in the working set."
        )
        XCTAssertFalse(
            reportedIds(observer).contains(newLeaf.identifier),
            "A never-visited NEW leaf must not surface in the working set."
        )
        // The sibling directory's OWN change is still reported — we report the change to the known
        // item, we just do not crawl its contents.
        XCTAssertTrue(
            reportedIds(observer).contains(siblingFolder.identifier),
            "The changed (known) sibling directory's own update should still be reported."
        )
    }

    /// Run one working-set scan after a folder with a file in it was created on the server inside a visited folder, pinned or not.
    private func scanAfterNewFolder(underPinnedParent parentIsPinned: Bool) async throws -> (observer: MockChangeObserver, enumeratedPaths: [String], newFolder: MockRemoteItem, newLeaf: MockRemoteItem) {
        let parentFolder = makeFolder(name: "parentFolder", parent: rootItem, etag: "parent-v1")

        // Brand new on the server, so nothing inside it is materialised to justify descending.
        let newFolder = makeFolder(name: "NewFolder", parent: parentFolder, etag: "newfolder-v1")
        let newLeaf = makeFile(name: "newLeaf", parent: newFolder, etag: "newleaf-v1")

        seed(parentFolder, visitedDirectory: true, keepDownloaded: parentIsPinned)

        parentFolder.versionIdentifier = "parent-v2"

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        let recorder = EnumeratePathRecorder()
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            recorder.add(remotePath)
        }

        let observer = try await runWorkingSetChanges(remoteInterface)
        return (observer, recorder.paths, newFolder, newLeaf)
    }

    /// A folder created on the server inside a pinned folder should be read in the same working-set scan.
    func testNewFolderUnderAPinnedFolderIsCrawled() async throws {
        let (observer, enumeratedPaths, _, newLeaf) = try await scanAfterNewFolder(underPinnedParent: true)

        XCTAssertNil(observer.error)
        XCTAssertTrue(
            enumeratedPaths.contains { $0.hasSuffix("/NewFolder") },
            "A new directory inside a pinned folder should be read in the same working-set scan."
        )
        XCTAssertTrue(
            reportedIds(observer).contains(newLeaf.identifier),
            "A file created on the server inside a new folder under a pinned folder should surface."
        )
    }

    /// A folder created on the server inside an unpinned folder is reported but not read, because nothing inside it is part of the working set.
    func testNewFolderUnderAnUnpinnedFolderIsNotCrawled() async throws {
        let (observer, enumeratedPaths, newFolder, newLeaf) = try await scanAfterNewFolder(underPinnedParent: false)

        XCTAssertNil(observer.error)
        XCTAssertFalse(
            enumeratedPaths.contains { $0.hasSuffix("/NewFolder") },
            "A new directory inside an unpinned folder should not be read by the working-set scan."
        )
        XCTAssertFalse(
            reportedIds(observer).contains(newLeaf.identifier),
            "A file inside a new folder under an unpinned folder should not be reported by the working-set scan."
        )
        XCTAssertTrue(
            reportedIds(observer).contains(newFolder.identifier),
            "The new folder itself should still be reported."
        )
    }

    /// A rename landing while the scan's read of the old path is in flight must not turn that read's 404 into a deletion.
    func testA404ForAPathTheItemHasMovedAwayFromIsNotADeletion() async throws {
        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        let seeded = seed(folder, visitedDirectory: true)

        // The server has already accepted the rename, so the path the scan holds 404s.
        rootItem.children.removeAll { $0 === folder }

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        // The rename reaches the database while the read of the old path is in flight.
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            guard remotePath.hasSuffix("/folder") else { return }

            var renamed = seeded
            renamed.fileName = "renamedFolder"
            renamed.fileNameView = "renamedFolder"
            Self.dbManager.addItemMetadata(renamed)
        }

        let observer = try await runWorkingSetChanges(remoteInterface)
        let deletedIds = Set(observer.deletedItemIdentifiers.map(\.rawValue))

        XCTAssertNil(observer.error)
        XCTAssertFalse(
            deletedIds.contains(folder.identifier),
            "A 404 for a path the item has since been renamed away from must not be reported as a deletion."
        )
        XCTAssertEqual(
            Self.dbManager.itemMetadata(ocId: folder.identifier)?.deleted, false,
            "The stale 404 must not mark the moved item's row deleted."
        )
        XCTAssertEqual(
            Self.dbManager.itemMetadata(ocId: folder.identifier)?.fileName, "renamedFolder",
            "The stale 404 must not rewrite the row back to its pre-rename name."
        )
    }

    /// A rename whose MOVE response is handled after the 404 for the old path, while the scan reads a later wave, must not turn that 404 into a deletion.
    func testA404WhoseRenameLandsDuringALaterReadIsNotADeletion() async throws {
        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        let other = makeFolder(name: "other", parent: rootItem, etag: "other-v1")
        let laterFolder = makeFolder(name: "later", parent: other, etag: "later-v1")
        let seeded = seed(folder, visitedDirectory: true)
        seed(laterFolder, visitedDirectory: true)
        rootItem.children.removeAll { $0 === folder }

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            guard remotePath.hasSuffix("/other/later") else { return }

            var renamed = seeded
            renamed.fileName = "renamedFolder"
            renamed.fileNameView = "renamedFolder"
            Self.dbManager.addItemMetadata(renamed)
        }

        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertFalse(observer.deletedItemIdentifiers.map(\.rawValue).contains(folder.identifier))
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: folder.identifier)?.fileName, "renamedFolder")
    }

    /// A child that a folder's depth-1 read found deleted stays deleted when a folder above it is renamed in a later wave of the scan.
    func testADepth1DeletionIsReportedWhenAParentIsRenamedDuringTheScan() async throws {
        let folderA = makeFolder(name: "A", parent: rootItem, etag: "a-v1")
        let folderP = makeFolder(name: "P", parent: folderA, etag: "p-v1")
        let child = makeFile(name: "c", parent: folderP, etag: "c-v1")
        let other = makeFolder(name: "other", parent: rootItem, etag: "other-v1")
        let sub = makeFolder(name: "sub", parent: other, etag: "sub-v1")
        let laterFolder = makeFolder(name: "later", parent: sub, etag: "later-v1")
        seed(folderA, visitedDirectory: true)
        seed(folderP, visitedDirectory: true)
        seed(child)
        seed(laterFolder, visitedDirectory: true)

        // A collaborator deletes c, which changes the ETags above it.
        folderP.children.removeAll { $0 === child }
        folderP.versionIdentifier = "p-v2"
        folderA.versionIdentifier = "a-v2"

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let rootUrl = Self.account.davFilesUrl

        // The user's rename of A lands while the scan reads a deeper wave, after /A/P was merged.
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            guard remotePath.hasSuffix("/other/sub/later") else { return }
            _ = Self.dbManager.renameDirectoryAndPropagateToChildren(ocId: folderA.identifier, newServerUrl: rootUrl, newFileName: "A2")
        }

        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertTrue(observer.deletedItemIdentifiers.map(\.rawValue).contains(child.identifier))
    }

    /// An upload that starts during the scan keeps a file whose read returned 404 from being deleted.
    func testAnUploadStartedDuringTheScanBlocksTheDeletion() async throws {
        let file = makeFile(name: "f", parent: rootItem, etag: "f-v1")
        let laterFolder = makeFolder(name: "zzLaterFolder", parent: rootItem, etag: "later-v1")
        let seededFile = seed(file, downloaded: true)
        seed(laterFolder, visitedDirectory: true)

        rootItem.children.removeAll { $0 === file }

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        // The user saves f in an editor while the scan reads a later item.
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            guard remotePath.hasSuffix("/zzLaterFolder") else { return }
            _ = Self.dbManager.setStatusForItemMetadata(seededFile, status: .uploading)
        }

        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertFalse(observer.deletedItemIdentifiers.map(\.rawValue).contains(file.identifier))
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: file.identifier)?.deleted, false)
    }

    /// A downloaded file moved into a folder the scan does not read must not be reported deleted by the 404 at its old path.
    func testAFileMovedIntoAnUnvisitedFolderIsNotADeletion() async throws {
        seed(rootItem, visitedDirectory: true)
        let source = makeFolder(name: "source", parent: rootItem, etag: "source-v1")
        let target = makeFolder(name: "target", parent: rootItem, etag: "target-v1")
        let file = makeFile(name: "f", parent: source, etag: "f-v1")
        seed(source, visitedDirectory: true)
        seed(target)
        seed(file, downloaded: true)

        // The server has already accepted the move.
        source.children.removeAll { $0 === file }
        target.children.append(file)
        file.parent = target
        file.remotePath = target.remotePath + "/f"
        source.versionIdentifier = "source-v2"
        target.versionIdentifier = "target-v2"
        rootItem.versionIdentifier = "root-v2"

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let targetUrl = Self.account.davFilesUrl + "/target"

        // The MOVE response is handled while the scan reads the old folder.
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            guard remotePath.hasSuffix("/source") else { return }
            Self.dbManager.renameItemMetadata(ocId: file.identifier, newServerUrl: targetUrl, newFileName: "f")
        }

        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertFalse(observer.deletedItemIdentifiers.map(\.rawValue).contains(file.identifier))
    }

    /// S4: the change-detection predicate `isInSameDatabaseStoreableRemoteState` keys on ETag (+ a
    /// fixed field set). If a file's content changes but its ETag is unchanged, the predicate treats
    /// it as unchanged and the update is skipped. Real servers bump the ETag on content change, so
    /// this documents the predicate's reliance on a correct ETag rather than a likely field bug.
    func testSameEtagContentChangeIsReported() async throws {
        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        let file = makeFile(name: "itemA", parent: folder, etag: "itemA-v1", data: Data([1, 2, 3]))

        seed(folder, visitedDirectory: true)
        seed(file, downloaded: false)

        // Content (and parent ETag) change, but the file's own ETag and date are unchanged.
        file.data = Data([9, 9, 9, 9, 9, 9])
        folder.versionIdentifier = "folder-v2"

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertNil(observer.error)
        // Regression guard (S4): isInSameDatabaseStoreableRemoteState now also compares `size`, so a
        // content change is detected even if the server returned a stale/unchanged ETag and date.
        XCTAssertTrue(
            reportedIds(observer).contains(file.identifier),
            "A content change should surface; if it does not, the report depends entirely on a correct server ETag."
        )
    }

    /// Headline regression for this fix (nextcloud/desktop#10442): a single unreadable folder must
    /// NOT abort the whole working-set remote-change scan. Two visited folders each hold a changed
    /// downloaded file; one folder's PROPFIND is forced to fail with a non-404 server
    /// error (standing in for a large container timing out — the position the account root occupies in
    /// production, since the scan queue is sorted parent-first). The change in the OTHER folder must
    /// still be discovered and reported. Before the fix `scanMaterialisedItemsForRemoteChanges` `break`ed
    /// on the first failure and silently dropped every later folder's changes (the "files uploaded on
    /// the web never appear" bug). The incomplete scan must also NOT advance the working-set sync point,
    /// so the next signal re-derives and can pick up the folder it could not read this pass.
    func testWorkingSetScanContinuesPastAFailedFolderRead() async throws {
        // Both folders are read in the same wave; the name "a" also matches no path below it in the mock's suffix-based error injection.
        let failingFolder = makeFolder(name: "a", parent: rootItem, etag: "a-v1")
        let healthyFolder = makeFolder(name: "zzzzzzzzzz", parent: rootItem, etag: "z-v1")
        let fileInFailing = makeFile(name: "itemA", parent: failingFolder, etag: "itemA-v1")
        let fileInHealthy = makeFile(name: "itemZ", parent: healthyFolder, etag: "itemZ-v1")

        seed(failingFolder, visitedDirectory: true)
        seed(healthyFolder, visitedDirectory: true)
        seed(fileInFailing, downloaded: true)
        seed(fileInHealthy, downloaded: true)

        // Both downloaded files changed on the server.
        fileInFailing.versionIdentifier = "itemA-v2"; fileInFailing.modificationDate = Date()
        fileInHealthy.versionIdentifier = "itemZ-v2"; fileInHealthy.modificationDate = Date()

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        // Force one folder's depth-1 read to fail with a non-404 error (not a deletion).
        remoteInterface.enumerateErrorBySuffix = [
            "/a": NKError(statusCode: 500, fallbackDescription: "Internal Server Error")
        ]
        let recorder = EnumeratePathRecorder()
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            recorder.add(remotePath)
        }

        let inputAnchor = Enumerator.syncAnchor(at: anchorDate, storeIdentity: Self.dbManager.storeIdentity)
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges(from: inputAnchor)

        // The scan skips the failing folder and finishes normally (no error surfaced to the framework)…
        XCTAssertNil(observer.error)
        // …and the change in the other folder still surfaces — the core regression.
        XCTAssertTrue(
            reportedIds(observer).contains(fileInHealthy.identifier),
            "A read failure on one folder must not prevent a later folder's change from being reported."
        )
        XCTAssertEqual(Set(recorder.paths), Set([failingFolder.remotePath, healthyFolder.remotePath]))
        XCTAssertFalse(reportedIds(observer).contains(fileInFailing.identifier))
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: fileInFailing.identifier)?.etag, "itemA-v1")
        // The incomplete scan must keep the incoming sync anchor rather than advancing to a fresh "now",
        // so the framework does not treat the domain as fully synced past the folder it could not read.
        let finalAnchor = try XCTUnwrap(observer.finishes.last?.anchor)
        XCTAssertEqual(
            finalAnchor.rawValue, inputAnchor.rawValue,
            "An incomplete working-set scan must not advance the working-set sync anchor."
        )
    }

    /// S3 (push gate): on notify_push servers `processFileIdsChanged` signals the working set when at
    /// least one received fileId is locally known (`containsAnyItemMetadata`). The server propagates
    /// a change's ETag up every ancestor to the user's root, so a `notify_file_id` for a newly-created
    /// item also carries its PARENT folder's fileId (and ancestors) — all of which the client has
    /// enumerated. The gate therefore matches and the new item triggers a refresh; it only ignores a
    /// push whose ids are entirely outside the enumerated tree. See nextcloud/desktop#6430.
    func testPushGateMatchesParentFolderOfNewItem() {
        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        // `MockRemoteItem.identifier` becomes both ocId and fileId; use a numeric id like the server.
        folder.identifier = "1234"
        seed(folder, visitedDirectory: true)

        // A new child of folder 1234 has an id the client has never seen, but the server's parent-etag
        // propagation means the push also carries the known parent folder id 1234 — so the gate matches
        // and the new child is not dropped.
        XCTAssertTrue(
            Self.dbManager.containsAnyItemMetadata(fileIds: ["1234", "9001"]),
            "A push carrying the (known) parent folder id must pass the gate so the new child surfaces."
        )
        // A push whose ids are all outside the enumerated tree affects nothing the working set tracks.
        XCTAssertFalse(
            Self.dbManager.containsAnyItemMetadata(fileIds: ["9001", "9002"]),
            "A push with no locally known ids is correctly ignored."
        )
    }

    /// Headline regression for nextcloud/desktop#9688 and #10681: a folder the user creates on the Mac,
    /// then an item created inside it on the server, which stays invisible unless creation marks the
    /// folder visited.
    func testItemCreatedOnServerInLocallyCreatedFolderIsReported() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        // Create the folder the way Finder does, through the extension's create path.
        var folderMetadata = SendableItemMetadata(
            ocId: "folder-id", fileName: "folder", account: Self.account
        )
        folderMetadata.directory = true
        folderMetadata.classFile = NKTypeClassFile.directory.rawValue
        folderMetadata.serverUrl = Self.account.davFilesUrl

        let (createdFolderMaybe, createError) = await Item.create(
            basedOn: Item(
                metadata: folderMetadata,
                parentItemIdentifier: .rootContainer,
                account: Self.account,
                remoteInterface: remoteInterface,
                dbManager: Self.dbManager
            ),
            contents: nil,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        XCTAssertNil(createError)
        let createdFolder = try XCTUnwrap(createdFolderMaybe)

        // The server-side creation inside that folder, with nothing in the subtree materialised.
        let remoteFolder = try XCTUnwrap(rootItem.children.first { $0.name == "folder" })
        let newFile = makeFile(name: "createdOnServer.txt", parent: remoteFolder, etag: "new-v1")

        let observer = try await runWorkingSetChanges(remoteInterface)

        // Assert the user-visible outcome first, so a regression fails on the symptom rather than on
        // the flag that causes it.
        XCTAssertNil(observer.error)
        XCTAssertTrue(
            reportedIds(observer).contains(newFile.identifier),
            "An item created on the server inside a locally created folder must be reported. Reported: \(reportedIds(observer).sorted())"
        )

        // Then the mechanism: creation must record the folder as visited, or the working-set scan has
        // no reason to read it.
        let storedFolder = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: createdFolder.itemIdentifier.rawValue)
        )
        XCTAssertTrue(
            storedFolder.visitedDirectory,
            "A locally created folder must be recorded as visited; macOS will not enumerate it again."
        )
    }

    /// The eviction-shaped variant of the same hole: a folder Finder has enumerated whose contents are
    /// all dataless, where a new server-side child must still surface through the depth-1 read.
    func testItemCreatedOnServerInVisitedFolderWithNoMaterialisedContentIsReported() async throws {
        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        let existingFile = makeFile(name: "itemA", parent: folder, etag: "itemA-v1")

        seed(folder, visitedDirectory: true) // enumerated once by Finder
        seed(existingFile, downloaded: false) // evicted / never downloaded

        // A new item appears on the server; the parent ETag is deliberately left alone, so discovery
        // cannot lean on the parent looking changed.
        let newFile = makeFile(name: "createdOnServer.txt", parent: folder, etag: "new-v1")

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertNil(observer.error)
        XCTAssertTrue(
            reportedIds(observer).contains(newFile.identifier),
            "An item created on the server inside a visited folder must be reported even when nothing in that folder is materialised."
        )
    }

    ///
    /// A trashed folder must not be scanned through the ordinary DAV path, whose 404 the scan would
    /// read as a deletion.
    ///
    func testTrashedFolderIsNotScannedThroughTheRegularDavPath() async throws {
        let liveFolder = makeFolder(name: "live", parent: rootItem, etag: "live-v1")
        seed(liveFolder, visitedDirectory: true)

        // A folder the user trashed: still visited, not soft-deleted, but living in the trashbin.
        var trashed = makeFolder(name: "gone", parent: rootItem, etag: "gone-v1")
            .toItemMetadata(account: Self.account)
        trashed.ocId = "trashed-folder"
        trashed.visitedDirectory = true
        trashed.deleted = false
        trashed.syncTime = oldSyncTime
        trashed.serverUrl = Self.account.trashUrl
        trashed.apply(fileName: "gone.d1788354069")
        Self.dbManager.addItemMetadata(trashed)
        XCTAssertTrue(trashed.isTrashed, "Precondition: the row must look trashed.")

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let recorder = EnumeratePathRecorder()
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            recorder.add(remotePath)
        }

        let observer = try await runWorkingSetChanges(remoteInterface)
        let enumeratedPaths = recorder.paths

        XCTAssertNil(observer.error)
        XCTAssertTrue(
            enumeratedPaths.contains { $0.hasSuffix("/live") },
            "Sanity: the live materialised folder is still scanned."
        )
        XCTAssertFalse(
            enumeratedPaths.contains { $0.contains("/trashbin/") },
            "A trashed row must never be PROPFINDed through the regular DAV path. Got: \(enumeratedPaths)"
        )
        XCTAssertNotNil(
            Self.dbManager.itemMetadata(ocId: "trashed-folder"),
            "The trash row must survive the scan; trash reconciliation derives deletions from it."
        )
    }

    ///
    /// A directory's depth-1 read already returns its children's state, so unchanged children must
    /// not be PROPFINDed individually.
    ///
    func testUnchangedChildrenAreCoveredByTheirParentsRead() async throws {
        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        let fileA = makeFile(name: "itemA", parent: folder, etag: "itemA-v1")
        let fileB = makeFile(name: "itemB", parent: folder, etag: "itemB-v1")

        // Folder visited and both files downloaded, so all three seed the scan, with nothing
        // changed on the server.
        seed(folder, visitedDirectory: true)
        seed(fileA, downloaded: true)
        seed(fileB, downloaded: true)

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let recorder = EnumeratePathRecorder()
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            recorder.add(remotePath)
        }

        let observer = try await runWorkingSetChanges(remoteInterface)
        let enumeratedPaths = recorder.paths

        XCTAssertNil(observer.error)
        XCTAssertTrue(
            enumeratedPaths.contains { $0.hasSuffix("/folder") },
            "The materialised folder is read at depth 1."
        )
        XCTAssertFalse(
            enumeratedPaths.contains { $0.hasSuffix("/folder/itemA") || $0.hasSuffix("/folder/itemB") },
            "Unchanged children are covered by the parent's depth-1 read and must not be read individually. Got: \(enumeratedPaths)"
        )
    }

    /// More folders at one depth than the read window holds must each be read once, and every change in them reported.
    func testWorkingSetScanReadsEveryFolderBeyondTheConcurrencyWindow() async throws {
        let names = (0 ..< 13).map { String(format: "f%02d", $0) }
        var newFiles = [MockRemoteItem]()

        for name in names {
            let folder = makeFolder(name: name, parent: rootItem, etag: "\(name)-v1")
            seed(folder, visitedDirectory: true)
            // Created on the server only, so the folder's read reports it as new.
            newFiles.append(makeFile(name: "new-in-\(name)", parent: folder, etag: "new-v1"))
        }

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let recorder = EnumeratePathRecorder()
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            recorder.add(remotePath)
        }

        let observer = try await runWorkingSetChanges(remoteInterface)
        let enumeratedPaths = recorder.paths

        XCTAssertNil(observer.error)
        for name in names {
            XCTAssertEqual(enumeratedPaths.count(where: { $0.hasSuffix("/" + name) }), 1, "Folder \(name) must be read exactly once. Got: \(enumeratedPaths)")
        }
        let reported = reportedIds(observer)
        for file in newFiles {
            XCTAssertTrue(reported.contains(file.identifier), "\(file.name) must be reported.")
        }
        let finalAnchor = try XCTUnwrap(observer.finishes.last?.anchor)
        XCTAssertNotEqual(
            finalAnchor.rawValue,
            Enumerator.syncAnchor(at: anchorDate, storeIdentity: Self.dbManager.storeIdentity).rawValue,
            "A complete scan advances the sync anchor."
        )
    }

    /// Move the downloaded root-level file `f` into the visited root-level folder `A` on the mock server, both read in one wave, with `A`'s read held back so the 404 of `f` is merged first.
    private func moveFileIntoSiblingFolder(writingItsRowFirst: Bool) async throws -> (MockChangeObserver, MockRemoteItem) {
        let folder = makeFolder(name: "A", parent: rootItem, etag: "A-v1")
        let file = makeFile(name: "f", parent: rootItem, etag: "f-v1")
        seed(folder, visitedDirectory: true)
        seed(file, downloaded: true)

        rootItem.children.removeAll { $0 === file }
        file.parent = folder
        file.remotePath = folder.remotePath + "/f"
        folder.children.append(file)
        folder.versionIdentifier = "A-v2"

        var movedRow = file.toItemMetadata(account: Self.account)
        movedRow.downloaded = true
        movedRow.syncTime = oldSyncTime
        let movedRowToWrite = movedRow
        let dbManager = Self.dbManager

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            guard remotePath.hasSuffix("/A") else { return }

            if writingItsRowFirst {
                // Another enumeration of the folder recorded the move after the scan took its snapshot.
                dbManager.addItemMetadata(movedRowToWrite)
            }

            Thread.sleep(forTimeInterval: 0.3)
        }

        return try await (runWorkingSetChanges(remoteInterface), file)
    }

    func testFileMovedIntoASiblingFolderIsReportedAndNotDeleted() async throws {
        let (observer, file) = try await moveFileIntoSiblingFolder(writingItsRowFirst: false)

        XCTAssertNil(observer.error)
        XCTAssertTrue(reportedIds(observer).contains(file.identifier), "The moved file must be reported at its new location.")
        XCTAssertFalse(observer.deletedItemIdentifiers.map(\.rawValue).contains(file.identifier), "A file that moved on the server must not be reported deleted.")
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: file.identifier)?.deleted, false)
    }

    /// The listing finds the moved file unchanged because its row already moved, so only that listing shows the file still exists.
    func testFileMovedIntoASiblingFolderIsNotDeletedWhenItsRowAlreadyMoved() async throws {
        let (observer, file) = try await moveFileIntoSiblingFolder(writingItsRowFirst: true)

        XCTAssertNil(observer.error)
        XCTAssertFalse(observer.deletedItemIdentifiers.map(\.rawValue).contains(file.identifier), "A file that a listing in this scan returned must not be reported deleted.")
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: file.identifier)?.deleted, false)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: file.identifier)?.serverUrl, Self.account.davFilesUrl + "/A")
    }

    /// `Ontwerp` moved from the visited `Projects` into the unvisited `Archive`, so the scan tombstones its downloaded file at the old path, and `Archive` is listed before the deletion is acknowledged.
    func testAFolderMovedIntoAnUnvisitedFolderGetsItsFileBackWhenListed() async throws {
        let projects = makeFolder(name: "Projects", parent: rootItem, etag: "projects-v1")
        let archive = makeFolder(name: "Archive", parent: rootItem, etag: "archive-v1")
        let ontwerp = makeFolder(name: "Ontwerp", parent: projects, etag: "ontwerp-v1")
        let file = makeFile(name: "a.indd", parent: ontwerp, etag: "file-v1")
        seed(projects, visitedDirectory: true)
        seed(archive)
        seed(ontwerp, visitedDirectory: true)
        seed(file, downloaded: true)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        _ = await remoteInterface.move(remotePathSource: ontwerp.remotePath, remotePathDestination: archive.remotePath + "/Ontwerp", account: Self.account)
        projects.versionIdentifier = "projects-v2"
        archive.versionIdentifier = "archive-v2"

        let scan = try await Enumerator(enumeratedItemIdentifier: .workingSet, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock()).scanMaterialisedItemsForRemoteChanges()
        XCTAssertFalse(scan.hadFailure)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: file.identifier)?.deleted, true, "Nothing in the scan lists the file at its new path.")
        _ = await Enumerator.readServerUrl(archive.remotePath, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())
        let inFolder = await Enumerator.readServerUrl(ontwerp.remotePath, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())

        XCTAssertTrue(inFolder.changes?.updated.contains { $0.ocId == file.identifier } == true, "The file must be reported where it is listed.")
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: file.identifier)?.deleted, false)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: file.identifier)?.serverUrl, ontwerp.remotePath)
    }

    /// `sub` moved into `Active` and then `Ontwerp` into `Archive`, so the read of `Archive` moves `sub` with `Ontwerp` and the later read of `Active` moves it again.
    func testASubfolderMovedTwiceInOneScanIsReportedWhereItIsNow() async throws {
        let archive = makeFolder(name: "Archive", parent: rootItem, etag: "archive-v1")
        let projects = makeFolder(name: "Projects", parent: rootItem, etag: "projects-v1")
        let active = makeFolder(name: "Active", parent: projects, etag: "active-v1")
        let ontwerp = makeFolder(name: "Ontwerp", parent: projects, etag: "ontwerp-v1")
        let sub = makeFolder(name: "sub", parent: ontwerp, etag: "sub-v1")
        let file = makeFile(name: "b.indd", parent: sub, etag: "file-v1")
        for folder in [archive, projects, active, ontwerp] {
            seed(folder, visitedDirectory: true)
        }
        seed(sub)
        seed(file)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        _ = await remoteInterface.move(remotePathSource: sub.remotePath, remotePathDestination: active.remotePath + "/sub", account: Self.account)
        _ = await remoteInterface.move(remotePathSource: ontwerp.remotePath, remotePathDestination: archive.remotePath + "/Ontwerp", account: Self.account)
        for folder in [archive, projects, active, ontwerp] {
            folder.versionIdentifier += "-v2"
        }

        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertNil(observer.error)
        XCTAssertEqual(observer.changedItems.first { $0.itemIdentifier.rawValue == sub.identifier }?.parentItemIdentifier.rawValue, active.identifier)
        XCTAssertEqual(observer.changedItems.first { $0.itemIdentifier.rawValue == file.identifier }?.parentItemIdentifier.rawValue, sub.identifier)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: file.identifier)?.serverUrl, sub.remotePath)
    }

    /// `Ontwerp` moved from `Projects` into the visited `Archive` and `sub` was deleted, so the read of `Archive` moves `sub` along and the later read of the pinned `Ontwerp` at its new path deletes it.
    func testASubfolderDeletedByALaterReadInOneScanIsReportedDeleted() async throws {
        let archive = makeFolder(name: "Archive", parent: rootItem, etag: "archive-v1")
        let projects = makeFolder(name: "Projects", parent: rootItem, etag: "projects-v1")
        let ontwerp = makeFolder(name: "Ontwerp", parent: projects, etag: "ontwerp-v1")
        let sub = makeFolder(name: "sub", parent: ontwerp, etag: "sub-v1")
        seed(archive, visitedDirectory: true)
        seed(projects)
        seed(ontwerp, keepDownloaded: true)
        seed(sub, keepDownloaded: true)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        _ = await remoteInterface.move(remotePathSource: ontwerp.remotePath, remotePathDestination: archive.remotePath + "/Ontwerp", account: Self.account)
        ontwerp.children.removeAll { $0 === sub }
        archive.versionIdentifier = "archive-v2"
        ontwerp.versionIdentifier = "ontwerp-v2"

        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertNil(observer.error)
        XCTAssertTrue(observer.deletedItemIdentifiers.map(\.rawValue).contains(sub.identifier), "The read that deleted the subfolder comes after the read that moved it.")
        XCTAssertFalse(reportedIds(observer).contains(sub.identifier))
    }
}
