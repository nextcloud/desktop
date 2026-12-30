//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import Testing
@testable import TestInterface

///
/// Coverage for the working-set scan: which directories a pass lists, what it reports, and what it remembers.
///
/// Every test has its own database and mock server. Seeded rows carry a `syncTime` before the anchor, so only what a pass finds on the server is reported.
///
@Suite("Working-set scan")
struct WorkingSetScanTests {
    let account = DatabaseTestSuites.account
    let manager = DatabaseTestSuites.makeManager()
    let rootItem: MockRemoteItem
    let remoteInterface: MockRemoteInterface
    let recorder = EnumeratePathRecorder()
    let anchor: NSFileProviderSyncAnchor
    let oldSyncTime = Date(timeIntervalSinceNow: -600)

    init() {
        rootItem = MockRemoteItem.rootItem(account: account)
        remoteInterface = MockRemoteInterface(account: account, rootItem: rootItem)
        recorder.record(on: remoteInterface)
        anchor = Enumerator.syncAnchor(at: Date(timeIntervalSinceNow: -300), storeIdentity: manager.storeIdentity)
    }

    // MARK: - Fixtures

    private func makeFolder(_ name: String, in parent: MockRemoteItem) -> MockRemoteItem {
        let folder = MockRemoteItem(
            identifier: name, versionIdentifier: "\(name)-v1", name: name, remotePath: parent.remotePath + "/" + name, directory: true,
            account: account.ncKitAccount, username: account.username, userId: account.id, serverUrl: account.serverUrl
        )
        folder.parent = parent
        parent.children.append(folder)
        return folder
    }

    private func makeFile(_ name: String, in parent: MockRemoteItem) -> MockRemoteItem {
        let file = MockRemoteItem(
            identifier: name, versionIdentifier: "\(name)-v1", name: name, remotePath: parent.remotePath + "/" + name, data: Data([1, 2, 3]),
            account: account.ncKitAccount, username: account.username, userId: account.id, serverUrl: account.serverUrl
        )
        file.parent = parent
        parent.children.append(file)
        return file
    }

    /// Store the item as the server has it, with the given local flags and a `syncTime` before the anchor.
    @discardableResult
    private func seed(_ item: MockRemoteItem, downloaded: Bool = false, visited: Bool = false) -> SendableItemMetadata {
        var metadata = item.toItemMetadata(account: account)
        metadata.downloaded = downloaded
        metadata.visitedDirectory = visited
        metadata.syncTime = oldSyncTime
        manager.addItemMetadata(metadata)
        return metadata
    }

    /// Store the root and every item of the mock tree, visiting every directory.
    private func seedTree(visitingDirectories: Bool = true) {
        seed(rootItem, visited: visitingDirectories)
        var queue = rootItem.children
        while let item = queue.first {
            queue.removeFirst()
            seed(item, visited: visitingDirectories && item.directory)
            queue.append(contentsOf: item.children)
        }
    }

    private struct Pass {
        let observer: MockChangeObserver
        let paths: [String]
        var reported: Set<String> {
            Set(observer.changedItems.map(\.itemIdentifier.rawValue))
        }

        var deleted: Set<String> {
            Set(observer.deletedItemIdentifiers.map(\.rawValue))
        }

        var anchor: NSFileProviderSyncAnchor? {
            observer.finishes.last?.anchor
        }
    }

    /// Counts the working-set signals a pass asks for.
    private final class SignalCount: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func increment() {
            lock.withLock { count += 1 }
        }

        func add(_ amount: Int) {
            lock.withLock { count += amount }
        }

        var value: Int {
            lock.withLock { count }
        }
    }

    /// One working-set change pass, recording the directories it lists.
    private func pass(
        from anchor: NSFileProviderSyncAnchor? = nil, limits: WorkingSetScanLimits = .default, signalling signals: SignalCount? = nil
    ) async throws -> Pass {
        recorder.reset()
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet, account: account, remoteInterface: remoteInterface, dbManager: manager,
            scanLimits: limits, changeNotificationInterface: signals.map { signals in MockChangeNotificationInterface { signals.increment() } },
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges(from: anchor ?? self.anchor)
        // The main-actor job which finishes a batch acknowledges it next, so the pass ends once that job has.
        await MainActor.run {}
        return Pass(observer: observer, paths: recorder.paths.map { $0.replacingOccurrences(of: account.davFilesUrl, with: "") })
    }

    /// A pass which records the reconciled state of every directory, so the next pass is a warm one.
    private func warmUp() async throws -> NSFileProviderSyncAnchor {
        let warm = try await pass()
        #expect(warm.observer.error == nil)
        return try #require(warm.anchor)
    }

    ///
    /// The subtrees below one listing are read together, so a pass waits for one round trip, not for each.
    ///
    @Test func theSubtreesOfOneListingAreReadTogether() async throws {
        for name in ["a", "b", "c", "d"] {
            let folder = makeFolder(name, in: rootItem)
            makeFile("f-\(name)", in: folder)
        }
        seedTree()
        // Long enough that a subtree cannot be answered before the ones beside it have started.
        remoteInterface.enumerateLatencyBySuffix = ["/a": .milliseconds(300), "/b": .milliseconds(300), "/c": .milliseconds(300), "/d": .milliseconds(300)]

        let cold = try await pass()

        #expect(cold.observer.error == nil)
        #expect(Set(cold.paths) == ["", "/a", "/b", "/c", "/d"])
        #expect(remoteInterface.peakInFlightEnumerations > 1, "The subtrees below the root were read together, not one after another.")
    }

    ///
    /// What the budget stops once several subtrees are in flight is the next one to start, not the ones running.
    ///
    @Test func aPassWithSeveralListingsInFlightStartsNoSubtreeAfterItsBudget() async throws {
        for name in ["a", "b", "c"] {
            let folder = makeFolder(name, in: rootItem)
            makeFile("f-\(name)", in: folder)
        }
        seedTree()
        // The subtree listings outlast the budget, so the two started together use it up and the third never
        // starts. The root is answered at once, or its own listing would spend the budget before any child.
        remoteInterface.enumerateLatencyBySuffix = ["/a": .milliseconds(600), "/b": .milliseconds(600), "/c": .milliseconds(600)]

        let cut = try await pass(limits: WorkingSetScanLimits(listingBudget: .milliseconds(300), resumeDelay: .zero, concurrentListings: 2))

        #expect(cut.observer.error == nil)
        #expect(cut.paths.contains(""), "The root is always listed.")
        #expect(cut.paths.count < 4, "No subtree was started once the budget was spent. Got: \(cut.paths)")
        #expect(remoteInterface.peakInFlightEnumerations <= 2, "Never more in flight than the pass was allowed.")
        #expect(manager.scannedRemoteStateForTesting(ocId: "c") == nil, "The subtree which never started keeps no state.")
    }

    ///
    /// Past its budget a pass reads only what already had a slot and the chain of first directories down from the root.
    ///
    @Test func pastItsBudgetAPassContinuesOnlyTheChainFromTheRoot() async throws {
        for name in ["a", "b"] {
            let folder = makeFolder(name, in: rootItem)
            for index in 1 ... 2 {
                let child = makeFolder("\(name)\(index)", in: folder)
                let grandchild = makeFolder("\(name)\(index)x", in: child)
                makeFile("f-\(name)\(index)", in: grandchild)
            }
        }
        seedTree()
        // a1 takes the slot b leaves free and a2 the one b gives back after 100 ms, before the budget runs out. b1 and
        // b2 are queued then and get their slots only when a1 and a2 finish, after it; slots go out in the order they
        // were asked for. a1 is on the chain from the root, a2 is not, so only a1x is read below them.
        remoteInterface.enumerateLatencyBySuffix = [
            "/b": .milliseconds(100),
            "/a1": .milliseconds(600), "/a2": .milliseconds(600), "/b1": .milliseconds(600), "/b2": .milliseconds(600)
        ]

        let cut = try await pass(limits: WorkingSetScanLimits(listingBudget: .milliseconds(300), resumeDelay: .zero, concurrentListings: 2))

        #expect(cut.observer.error == nil)
        #expect(cut.paths.contains("/a/a1/a1x"), "The chain from the root is read to its end. Got: \(cut.paths)")
        #expect(!cut.paths.contains("/a/a2/a2x"), "A listing which finished after the budget continues no chain of its own. Got: \(cut.paths)")
        for path in ["/b/b1", "/b/b2"] {
            #expect(!cut.paths.contains(path), "A listing which got its slot after the budget does not go out. Got: \(cut.paths)")
        }
        #expect(remoteInterface.peakInFlightEnumerations <= 2, "Never more in flight than the pass was allowed.")
    }

    ///
    /// The stored parents a listing reads to tell a move from a second mount count against the pass's listings, so they are read one at a time.
    ///
    @Test func aPassReadsTheStoredParentsOfMovedFoldersOneAtATime() async throws {
        let destination = makeFolder("dst", in: rootItem)
        seed(rootItem, visited: true)
        seed(destination, visited: true)
        for index in 1 ... 4 {
            let client = makeFolder("Client\(index)", in: rootItem)
            seed(client)
            // Moved on the server from Client<index> into dst; the store still has it at its old path.
            let moved = makeFolder("Project\(index)", in: destination)
            var row = moved.toItemMetadata(account: account)
            row.serverUrl = client.remotePath
            row.syncTime = oldSyncTime
            manager.addItemMetadata(row)
        }
        remoteInterface.enumerateLatencyBySuffix = Dictionary(uniqueKeysWithValues: (1 ... 4).map { ("/Project\($0)", Duration.milliseconds(50)) })

        let cold = try await pass()

        #expect(cold.observer.error == nil)
        #expect(cold.paths.filter { $0.hasPrefix("/Client") }.count == 4, "Every stored path was read. Got: \(cold.paths)")
        #expect(remoteInterface.peakInFlightEnumerations == 1, "The checks went out one after another, not together.")
    }

    /// A delivered batch is acknowledged right after the observer's finish, on the main actor, so its effect on the store can trail the pass by a moment.
    private func waitUntil(_ comment: Comment, _ condition: @escaping () -> Bool) async throws {
        for _ in 0 ..< 200 where !condition() {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(condition(), comment)
    }

    /// Run passes one after another, each from the anchor the one before reached, as the signals they ask for would start them, and return them with whether each asked for the next one.
    private func passesInARow(
        _ count: Int, from anchor: NSFileProviderSyncAnchor, limits: WorkingSetScanLimits
    ) async throws -> (passes: [Pass], asked: [Bool]) {
        var anchor = anchor
        var passes: [Pass] = []
        var asked: [Bool] = []

        for _ in 0 ..< count {
            let signals = SignalCount()
            let next = try await pass(from: anchor, limits: limits, signalling: signals)
            // A pass asks right after its last batch is acknowledged; one which has not asked within the time waitUntil allows asked for nothing.
            for _ in 0 ..< 200 where signals.value == 0 {
                try await Task.sleep(for: .milliseconds(5))
            }
            passes.append(next)
            asked.append(signals.value > 0)
            anchor = try #require(next.anchor)
        }

        return (passes, asked)
    }

    /// Anchors carry whole seconds, so a pass which starts within the second of the given anchor could end on an equal one.
    private func waitForTheSecondAfter(_ anchor: NSFileProviderSyncAnchor) async throws {
        let anchorDate = try #require(Enumerator.parseSyncAnchor(anchor)?.date)
        let remaining = anchorDate.addingTimeInterval(1).timeIntervalSinceNow
        if remaining > 0 {
            try await Task.sleep(for: .seconds(remaining))
        }
    }

    // MARK: - Cost

    @Test func anIdleDomainCostsOneRequest() async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: a)
        let c = makeFolder("c", in: b)
        makeFile("f", in: c)
        seedTree()
        let warmAnchor = try await warmUp()
        #expect(manager.scannedRemoteStateForTesting(ocId: "b") != nil)

        let idle = try await pass(from: warmAnchor)

        #expect(idle.paths == [""], "Only the root is listed; its children are unchanged since the last pass.")
        #expect(idle.reported.isEmpty)
        #expect(idle.deleted.isEmpty)
    }

    @Test func theFirstPassListsEveryVisitedDirectoryOnce() async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: a)
        makeFolder("c", in: b)
        seedTree()

        let cold = try await pass()

        #expect(cold.paths == ["", "/a", "/a/b", "/a/b/c"], "Nothing was reconciled yet, so every visited directory is listed, whatever its etag.")
        #expect(try manager.scannedRemoteStateForTesting(ocId: "c") == FilesDatabaseManager.scanRemoteState(of: #require(manager.itemMetadata(ocId: "c"))))
    }

    @Test func aChangedDeepFileCostsOnlyThePath() async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: a)
        let c = makeFolder("c", in: b)
        let f = makeFile("f", in: c)
        let sibling = makeFolder("sibling", in: rootItem)
        makeFile("other", in: sibling)
        seedTree(visitingDirectories: false)
        seed(rootItem, visited: true)
        seed(a, visited: true)
        seed(b, visited: true)
        seed(sibling, visited: true)
        seed(f, downloaded: true)
        let warmAnchor = try await warmUp()

        f.changeVersion(to: "f-v2")
        let changed = try await pass(from: warmAnchor)

        #expect(changed.paths == ["", "/a", "/a/b", "/a/b/c"], "The walk follows the changed etags down to the file's directory, which was never visited, and nowhere else.")
        #expect(changed.reported.contains("f"))
        #expect(!changed.reported.contains("other"))
        #expect(manager.itemMetadata(ocId: "f")?.etag == "f-v2")
    }

    @Test func aScanRefreshesAnUploadConflictAfterDeferringTheServerVersion() async throws {
        let ancestor = makeFolder("ancestor", in: rootItem)
        let parent = makeFolder("parent", in: ancestor)
        let file = makeFile("f", in: parent)
        seedTree()
        let original = seed(file, downloaded: true)
        let warmAnchor = try await warmUp()

        let attempt = try #require(try manager.beginContentUpload(ocId: original.ocId, destinationURL: original.remotePath(), baseVersion: Data(original.etag.utf8)))
        file.changeVersion(to: "f-v2")
        let duringUpload = try await pass(from: warmAnchor)

        let changedPaths = ["", "/ancestor", "/ancestor/parent"]
        #expect(duringUpload.paths == changedPaths)
        #expect(!duringUpload.reported.contains(file.identifier))
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == original.etag)
        #expect(manager.scannedRemoteStateForTesting(ocId: parent.identifier) == nil)
        #expect(manager.scannedRemoteStateForTesting(ocId: ancestor.identifier) == nil)

        manager.recordUploadFailure(
            attempt,
            errorDescription: "Precondition failed",
            staleLockToken: nil,
            serverVersionConflict: true
        )
        let afterRejection = try await pass(from: #require(duringUpload.anchor))

        #expect(afterRejection.paths == changedPaths)
        #expect(afterRejection.reported.contains(file.identifier))
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == "f-v2")

        let idle = try await pass(from: #require(afterRejection.anchor))
        #expect(idle.paths == [""])
    }

    @Test func aDownloadedFileUnderAnUnvisitedDirectoryIsNotReadOnItsOwn() async throws {
        let parent = makeFolder("parent", in: rootItem)
        let f = makeFile("f", in: parent)
        seed(rootItem, visited: true)
        seed(parent)
        seed(f, downloaded: true)
        let warmAnchor = try await warmUp()

        let idle = try await pass(from: warmAnchor)
        #expect(idle.paths == [""], "The file is covered by its parent's listing, which is unchanged.")

        f.changeVersion(to: "f-v2")
        let changed = try await pass(from: warmAnchor)
        #expect(changed.paths == ["", "/parent"])
        #expect(changed.reported.contains("f"))
    }

    @Test func aChangedDirectoryWithNothingMaterialisedBelowIsReportedNotListed() async throws {
        let empty = makeFolder("empty", in: rootItem)
        seed(rootItem, visited: true)
        seed(empty)
        let warmAnchor = try await warmUp()

        makeFile("new", in: empty)
        empty.bumpVersion()
        let changed = try await pass(from: warmAnchor)

        #expect(changed.paths == [""])
        #expect(changed.reported.contains("empty"), "The directory's own change is reported from the root listing.")
        #expect(!changed.reported.contains("new"), "Nothing inside it is tracked, so its contents are read when the user opens it.")
        #expect(manager.scannedRemoteStateForTesting(ocId: "empty") == nil)
    }

    @Test func nothingMaterialisedCostsNoRequest() async throws {
        makeFolder("a", in: rootItem)

        let pass = try await pass()

        #expect(pass.paths.isEmpty)
        #expect(pass.reported.isEmpty)
        #expect(pass.observer.error == nil)
    }

    // MARK: - Deletions and moves

    @Test func aDeletedSubtreeIsReportedWithoutPerItemReads() async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: a)
        let c = makeFolder("c", in: b)
        let f = makeFile("f", in: c)
        seed(rootItem, visited: true)
        seed(a, visited: true)
        seed(b, visited: true)
        seed(c)
        seed(f, downloaded: true)
        let warmAnchor = try await warmUp()

        rootItem.removeChild(a)
        let afterDelete = try await pass(from: warmAnchor)

        #expect(afterDelete.paths == [""], "The deletion is known from the root listing alone.")
        #expect(afterDelete.deleted == ["a", "b", "c", "f"])
        try await waitUntil("The acknowledged working-set deletion removes the rows.") {
            ["a", "b", "c", "f"].allSatisfy { manager.itemMetadata(ocId: $0) == nil }
        }
    }

    @Test func aDeletedSubtreeIsStampedSoALostBatchIsDerivedAgain() async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: a)
        let f = makeFile("f", in: b)
        seed(rootItem, visited: true)
        seed(a, visited: true)
        seed(b)
        seed(f, downloaded: true)
        _ = try await warmUp()
        let warmRootState = manager.scannedRemoteStateForTesting(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue)

        rootItem.removeChild(a)
        // The scan alone, without delivery, is what a crash between the two leaves behind.
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet, account: account, remoteInterface: remoteInterface, dbManager: manager, log: FileProviderLogMock()
        )
        let scanned = await enumerator.scanMaterialisedItemsForRemoteChanges()

        #expect(Set(scanned.deleted.map(\.ocId)) == ["a", "b", "f"])
        #expect(manager.scannedRemoteStateForTesting(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue) == warmRootState, "Nothing counts as reconciled before the batch is stored.")
        for ocId in ["a", "b", "f"] {
            let row = try #require(manager.itemMetadata(ocId: ocId))
            #expect(row.deleted)
            #expect(row.syncTime > oldSyncTime, "Stamped, so the local derivation finds the deletion by date.")
        }
        let rederived = try #require(manager.pendingWorkingSetChanges(since: Date(timeIntervalSinceNow: -300)))
        #expect(Set(rederived.deleted.map(\.ocId)) == ["a", "b", "f"])
    }

    @Test func aDirectoryDeletedAndRecreatedUnderItsNameKeepsTheNewChildren() async throws {
        let old = makeFolder("d", in: rootItem)
        old.identifier = "d-old"
        let oldChild = makeFile("c", in: old)
        oldChild.identifier = "c-old"
        seed(rootItem, visited: true)
        seed(old, visited: true)
        seed(oldChild, downloaded: true)
        let warmAnchor = try await warmUp()

        rootItem.removeChild(old)
        let recreated = makeFolder("d", in: rootItem)
        recreated.identifier = "d-new"
        let newChild = makeFile("c", in: recreated)
        newChild.identifier = "c-new"
        rootItem.bumpVersion()
        let afterRecreate = try await pass(from: warmAnchor)

        #expect(afterRecreate.deleted.contains("d-old"))
        #expect(!afterRecreate.deleted.contains("c-new"))
        #expect(!afterRecreate.deleted.contains("d-new"))
        #expect(afterRecreate.reported.isSuperset(of: ["d-new"]))
        #expect(manager.itemMetadata(ocId: "d-new")?.deleted == false)
    }

    @Test func aDirectoryReplacedByAFileTakesItsChildrenAlong() async throws {
        let old = makeFolder("d", in: rootItem)
        let sub = makeFolder("sub", in: old)
        let f = makeFile("f", in: sub)
        seed(rootItem, visited: true)
        seed(old, visited: true)
        seed(sub)
        seed(f, downloaded: true)
        _ = try await warmUp()

        rootItem.removeChild(old)
        let replacement = makeFile("d", in: rootItem)
        replacement.identifier = "d-file"
        rootItem.bumpVersion()
        // The scan alone, so the local derivation of a lost batch is checked too.
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet, account: account, remoteInterface: remoteInterface, dbManager: manager, log: FileProviderLogMock()
        )
        let scanned = await enumerator.scanMaterialisedItemsForRemoteChanges()

        #expect(Set(scanned.deleted.map(\.ocId)) == ["d", "sub", "f"], "A file under the name cannot hold the old children.")
        #expect(scanned.updated.contains { $0.ocId == "d-file" })
        #expect(manager.itemMetadata(ocId: "f")?.deleted == true)
        let rederived = try #require(manager.pendingWorkingSetChanges(since: Date(timeIntervalSinceNow: -300)))
        #expect(Set(rederived.deleted.map(\.ocId)) == ["d", "sub", "f"])
    }

    @Test func aDirectoryMovedToAnotherVisitedParentKeepsItsMaterialisedChildren() async throws {
        let p = makeFolder("p", in: rootItem)
        let q = makeFolder("q", in: rootItem)
        let d = makeFolder("d", in: p)
        let f = makeFile("f", in: d)
        seed(rootItem, visited: true)
        seed(p, visited: true)
        seed(q, visited: true)
        seed(d, visited: true)
        seed(f, downloaded: true)
        let warmAnchor = try await warmUp()

        d.move(to: q)
        let afterMove = try await pass(from: warmAnchor)

        #expect(afterMove.deleted.isEmpty, "A directory found at its new location was moved, not deleted.")
        let movedFile = try #require(manager.itemMetadata(ocId: "f"))
        #expect(movedFile.serverUrl == account.davFilesUrl + "/q/d")
        #expect(movedFile.downloaded)
        #expect(movedFile.deleted == false)
        #expect(try manager.childItems(directoryMetadata: #require(manager.itemMetadata(ocId: "p"))).isEmpty)
    }

    ///
    /// A listing of the old parent answered before a move and written after the listing of the new parent leaves the folder where the newer listing put it.
    ///
    @Test static func aListingAnsweredBeforeAMoveDoesNotUndoItWhenWrittenLast() async throws {
        weak var remote: MockRemoteInterface?
        do {
            let fixture = WorkingSetScanTests()
            remote = fixture.remoteInterface
            try await fixture.checkMoveDuringListing()
        }
        #expect(remote == nil)
    }

    private func checkMoveDuringListing() async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: rootItem)
        let c = makeFolder("c", in: rootItem)
        let x = makeFolder("x", in: a)
        let f = makeFile("f", in: x)
        let g = makeFile("g", in: b)
        seed(rootItem, visited: true)
        seed(a, visited: true)
        seed(b, visited: true)
        seed(c)
        seed(x, visited: true)
        seed(f, downloaded: true)
        seed(g, downloaded: true)
        // Moved on the server from c into a; the store still has it below c, so the listing of a checks c/y before it is written.
        let y = makeFolder("y", in: a)
        var storedY = y.toItemMetadata(account: account)
        storedY.serverUrl = c.remotePath
        storedY.syncTime = oldSyncTime
        manager.addItemMetadata(storedY)
        // The check of c/y starts after a answered. Hold that check until b has stored the move.
        let (checkingOldPath, checking) = AsyncStream<Void>.makeStream()
        defer {
            remoteInterface.enumerateCallHandler = nil
            checking.finish()
        }
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            recorder.add(remotePath)
            if remotePath.hasSuffix("/b"), x.parent === a {
                guard await (try? nextTestValue(from: checkingOldPath)) != nil else {
                    Issue.record("The listing of a did not reach the check of c/y.")
                    return
                }
                x.move(to: b)
            } else if remotePath.hasSuffix("/c/y") {
                checking.yield(())
                try? await waitUntil("The listing of b must store the move before a resumes.") {
                    manager.itemMetadata(ocId: "x")?.serverUrl == b.remotePath
                }
            }
        }

        let raced = try await pass()

        #expect(raced.observer.error == nil)
        #expect(manager.itemMetadata(ocId: "x")?.serverUrl == b.remotePath)
        #expect(manager.itemMetadata(ocId: "f")?.serverUrl == x.remotePath)
        let reportedX = try #require(raced.observer.changedItems.first { $0.itemIdentifier.rawValue == "x" })
        #expect(reportedX.parentItemIdentifier.rawValue == "b", "The folder is reported below its new parent.")
        #expect(!raced.deleted.contains("x"))
        #expect(manager.scannedRemoteStateForTesting(ocId: "a") == nil, "The listing which was not written leaves a to be listed again.")
    }

    @Test func aRenamedDirectoryIsNotListedAgain() async throws {
        let p = makeFolder("p", in: rootItem)
        let d = makeFolder("d", in: p)
        let f = makeFile("f", in: d)
        seed(rootItem, visited: true)
        seed(p, visited: true)
        seed(d, visited: true)
        seed(f, downloaded: true)
        let warmAnchor = try await warmUp()

        d.move(to: p, renamingTo: "e")
        let afterRename = try await pass(from: warmAnchor)

        #expect(afterRename.paths == ["", "/p"], "The renamed directory keeps its etag, so nothing below it is read again.")
        #expect(afterRename.reported.contains("d"))
        #expect(manager.itemMetadata(ocId: "f")?.serverUrl == account.davFilesUrl + "/p/e")
        #expect(manager.scannedRemoteStateForTesting(ocId: "d") != nil)
    }

    @Test func aDirectoryDeletedInsideARenamedDirectoryTakesItsChildrenAlong() async throws {
        let a = makeFolder("a", in: rootItem)
        let sub = makeFolder("sub", in: a)
        let f = makeFile("f", in: sub)
        seed(rootItem, visited: true)
        seed(a, visited: true)
        seed(sub, visited: true)
        seed(f, downloaded: true)
        let warmAnchor = try await warmUp()

        a.move(to: rootItem, renamingTo: "b")
        a.removeChild(sub)
        let afterRename = try await pass(from: warmAnchor)

        #expect(afterRename.deleted == ["sub", "f"], "The rename moved the stored rows along, which says nothing about whether they still exist.")
        #expect(manager.itemMetadata(ocId: "f")?.deleted ?? true)
    }

    @Test func aDirectoryMovedAndChangedDuringAPassIsListedAtItsNewPlaceNextPass() async throws {
        let d = makeFolder("d", in: rootItem)
        let q = makeFolder("q", in: rootItem)
        let f = makeFile("f", in: d)
        seed(rootItem, visited: true)
        seed(d, visited: true)
        seed(q, visited: true)
        seed(f, downloaded: true)
        let warmAnchor = try await warmUp()

        f.changeVersion(to: "f-v2")
        q.bumpVersion()
        // The root's listing reaches the directory at its old place, and it moves and changes before its new parent is read. Subtrees walked side by side do not see each other's listings, so the root's listing is what reaches it first, and one directory at a time keeps the order.
        var moved = false
        remoteInterface.enumerateCallHandler = { [recorder] remotePath, _, _, _, _, _, _, _ in
            recorder.add(remotePath)
            if remotePath.hasSuffix("/q"), !moved {
                moved = true
                d.move(to: q)
                f.changeVersion(to: "f-v3")
            }
        }
        let during = try await pass(from: warmAnchor, limits: WorkingSetScanLimits(listingBudget: .seconds(20), resumeDelay: .zero, concurrentListings: 1))
        #expect(during.paths.prefix(3) == ["", "/d", "/q"])
        #expect(manager.itemMetadata(ocId: "f")?.etag == "f-v2")

        let next = try await pass(from: #require(during.anchor))

        #expect(next.paths.contains("/q/d"), "The pass which saw the directory at its new place did not list it there, so the new parent is not reconciled.")
        #expect(manager.itemMetadata(ocId: "f")?.etag == "f-v3")
    }

    // MARK: - Failures

    @Test func aFailedListingForgetsTheChainAndIsListedAgainNextPass() async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: a)
        let c = makeFolder("c", in: b)
        let f = makeFile("f", in: c)
        let sibling = makeFolder("sibling", in: rootItem)
        seedTree()
        let warmAnchor = try await warmUp()
        try await waitForTheSecondAfter(warmAnchor)

        f.changeVersion(to: "f-v2")
        remoteInterface.enumerateErrorBySuffix = ["/c": NKError(statusCode: 502, fallbackDescription: "Bad Gateway")]
        let failing = try await pass(from: warmAnchor)

        #expect(failing.observer.error == nil)
        #expect(failing.paths == ["", "/a", "/a/b", "/a/b/c"])
        #expect(!failing.reported.contains("f"))
        for ocId in ["a", "b", "c"] {
            #expect(manager.scannedRemoteStateForTesting(ocId: ocId) == nil, "\(ocId) is on the failed chain and is forgotten.")
        }
        #expect(manager.scannedRemoteStateForTesting(ocId: "sibling") != nil, "Siblings keep their state.")
        #expect(manager.scannedRemoteStateForTesting(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue) == nil)
        let advanced = try #require(failing.anchor)
        #expect(advanced.rawValue != warmAnchor.rawValue, "A failed listing does not hold the anchor back.")

        remoteInterface.enumerateErrorBySuffix = [:]
        let retried = try await pass(from: advanced)

        #expect(retried.paths == ["", "/a", "/a/b", "/a/b/c"], "The chain is walked again although nothing changed meanwhile.")
        #expect(retried.reported.contains("f"))
        #expect(manager.scannedRemoteStateForTesting(ocId: "c") != nil)
    }

    @Test func aListedDirectoryWhichAnswersNotFoundIsListedAgainNextPass() async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: a)
        let f = makeFile("f", in: b)
        seed(rootItem, visited: true)
        seed(a, visited: true)
        seed(b, visited: true)
        seed(f, downloaded: true)
        let warmAnchor = try await warmUp()

        f.changeVersion(to: "f-v2")
        remoteInterface.enumerateErrorBySuffix = ["/a/b": NKError(statusCode: 404, fallbackDescription: "Not Found")]
        let notFound = try await pass(from: warmAnchor)

        #expect(notFound.paths == ["", "/a", "/a/b"])
        #expect(notFound.deleted.isEmpty, "The parent listed the directory in the same pass.")
        #expect(manager.scannedRemoteStateForTesting(ocId: "a") == nil)

        remoteInterface.enumerateErrorBySuffix = [:]
        let next = try await pass(from: #require(notFound.anchor))

        #expect(next.paths == ["", "/a", "/a/b"])
        #expect(next.reported.contains("f"))
        #expect(manager.itemMetadata(ocId: "f")?.etag == "f-v2")
    }

    @Test func aDirectoryDeletedBetweenItsParentsListingAndItsOwnIsReportedDeleted() async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: a)
        let f = makeFile("f", in: b)
        seed(rootItem, visited: true)
        seed(a, visited: true)
        seed(b, visited: true)
        seed(f, downloaded: true)
        let warmAnchor = try await warmUp()

        f.changeVersion(to: "f-v2")
        var deleted = false
        remoteInterface.enumerateCallHandler = { [recorder] remotePath, _, _, _, _, _, _, _ in
            recorder.add(remotePath)
            if remotePath.hasSuffix("/a/b"), !deleted {
                deleted = true
                a.removeChild(b)
            }
        }
        let during = try await pass(from: warmAnchor)
        #expect(during.paths == ["", "/a", "/a/b"])

        let next = try await pass(from: #require(during.anchor))

        #expect(next.paths == ["", "/a"])
        #expect(Set(during.deleted).union(next.deleted) == ["b", "f"])
        #expect(manager.itemMetadata(ocId: "f")?.deleted ?? true)
    }

    @Test func aListedDirectoryWhoseListingLacksItIsListedAgainNextPass() async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: a)
        let f = makeFile("f", in: b)
        seed(rootItem, visited: true)
        seed(a, visited: true)
        seed(b, visited: true)
        seed(f, downloaded: true)
        let warmAnchor = try await warmUp()

        f.changeVersion(to: "f-v2")
        remoteInterface.enumerateErrorBySuffix = ["/a/b": .success]
        let empty = try await pass(from: warmAnchor)

        #expect(empty.paths == ["", "/a", "/a/b"])
        #expect(!empty.reported.contains("f"))
        #expect(manager.scannedRemoteStateForTesting(ocId: "a") == nil)

        remoteInterface.enumerateErrorBySuffix = [:]
        let next = try await pass(from: #require(empty.anchor))

        #expect(next.paths == ["", "/a", "/a/b"])
        #expect(next.reported.contains("f"))
        #expect(manager.itemMetadata(ocId: "f")?.etag == "f-v2")
    }

    @Test func aDirectoryReplacedAtItsPathDuringAPassIsNotReconciled() async throws {
        let p = makeFolder("p", in: rootItem)
        let q = makeFolder("q", in: rootItem)
        let a = makeFolder("a", in: p)
        let f = makeFile("f", in: a)
        let b = makeFolder("b", in: q)
        seed(rootItem, visited: true)
        seed(p, visited: true)
        seed(q, visited: true)
        seed(a, visited: true)
        seed(f, downloaded: true)
        let warmAnchor = try await warmUp()

        f.changeVersion(to: "f-v2")
        // After the parent's listing showed `a` at /p/a, `a` moves away with its etag and `b` takes its path.
        remoteInterface.enumerateCallHandler = { [recorder] remotePath, _, _, _, _, _, _, _ in
            recorder.add(remotePath)
            if remotePath.hasSuffix("/p/a"), a.parent === p {
                a.move(to: q)
                b.move(to: p, renamingTo: "a")
            }
        }
        let replaced = try await pass(from: warmAnchor)

        #expect(replaced.paths == ["", "/p", "/p/a"])
        #expect(manager.scannedRemoteStateForTesting(ocId: "a") == nil, "The listing read another directory, so it reconciled nothing below `a`.")

        let afterMove = try await pass(from: #require(replaced.anchor))

        #expect(afterMove.paths.contains("/q/a"), "The moved directory kept its etag but was never reconciled, so it is listed at its new location.")
        #expect(afterMove.reported.contains("f"))
        #expect(manager.itemMetadata(ocId: "f")?.etag == "f-v2")
    }

    @Test func aPassWhoseBatchIsNotStoredLeavesItsDirectoriesToBeListedAgain() async throws {
        let parent = makeFolder("parent", in: rootItem)
        let kept = makeFile("kept", in: parent)
        let gone = makeFile("gone", in: parent)
        seed(rootItem, visited: true)
        seed(parent)
        seed(kept, downloaded: true)
        seed(gone)
        let warmAnchor = try await warmUp()
        let warmParentState = try #require(manager.scannedRemoteStateForTesting(ocId: "parent"))

        parent.removeChild(gone)
        try manager.setChangeDeliverySessionWriteFailureForTesting(true)
        await #expect(throws: (any Error).self) {
            try await pass(from: warmAnchor)
        }

        #expect(recorder.paths.map { $0.replacingOccurrences(of: account.davFilesUrl, with: "") } == ["", "/parent"])
        #expect(manager.itemMetadata(ocId: "gone")?.deleted == true)
        #expect(manager.scannedRemoteStateForTesting(ocId: "parent") == warmParentState, "The listing which wrote the tombstone is not counted while its batch is not stored.")

        try manager.setChangeDeliverySessionWriteFailureForTesting(false)
        let retried = try await pass(from: warmAnchor)

        #expect(retried.paths == ["", "/parent"])
        #expect(retried.deleted == ["gone"], "The parent is not materialised, so only its listing finds the online-only file's tombstone.")
        #expect(manager.scannedRemoteStateForTesting(ocId: "parent") != warmParentState)

        let idle = try await pass(from: #require(retried.anchor))
        #expect(idle.paths == [""], "A pass whose batch was stored records what it reconciled.")
    }

    @Test func aRootListingFailureListsNothingElseAndAdvancesTheAnchor() async throws {
        let a = makeFolder("a", in: rootItem)
        seed(rootItem, visited: true)
        seed(a, visited: true)
        remoteInterface.enumerateErrorBySuffix = ["/" + account.id: NKError(statusCode: 502, fallbackDescription: "Bad Gateway")]

        let failing = try await pass()

        #expect(failing.observer.error == nil)
        #expect(failing.paths == [""])
        #expect(failing.reported.isEmpty)
        #expect(failing.anchor?.rawValue != anchor.rawValue)
    }

    @Test func anUnreadableStoreHoldsTheAnchorWithoutRequests() async throws {
        let a = makeFolder("a", in: rootItem)
        seed(rootItem, visited: true)
        seed(a, visited: true)
        try manager.breakTableForTesting(ItemMetadataRecord.databaseTableName)

        let pass = try await pass()

        #expect(pass.paths.isEmpty)
        #expect(pass.anchor?.rawValue == anchor.rawValue, "Nothing could be checked, so nothing is claimed as synchronised.")
    }

    @Test func aSubtreeCarriesBackOnlyTheDirectoriesItReached() {
        var parent = WorkingSetScanState(scannedRemoteStates: [:], deadline: ContinuousClock.now)
        _ = parent.markReached("a", path: "/a", remoteState: "a-v1")
        _ = parent.markReached("b", path: "/b", remoteState: "b-v1")

        var subtree = parent.forSubtree()
        let reachedAgain = subtree.markReached("a", path: "/b/a", remoteState: "a-v2")
        let reachedNew = subtree.markReached("x", path: "/b/x", remoteState: "x-v1")
        #expect(reachedAgain?.path == "/a", "Reached before the subtree began, where it was first reached.")
        #expect(reachedNew == nil)
        #expect(Set(subtree.reachedDirectories.keys) == ["x"])

        parent.merge(subtree)
        #expect(Set(parent.reachedDirectories.keys) == ["a", "b", "x"])
    }

    // MARK: - Policies

    @Test(arguments: ["external", "external-session"])
    func anExternalStorageDirectoryIsListedOnEveryPass(mountType: String) async throws {
        let mount = makeFolder("mount", in: rootItem)
        let inside = makeFolder("inside", in: mount)
        let other = makeFolder("other", in: rootItem)
        mount.mountType = mountType
        inside.mountType = mountType
        seed(rootItem, visited: true)
        seed(mount, visited: true)
        seed(inside, visited: true)
        seed(other, visited: true)
        let warmAnchor = try await warmUp()

        let idle = try await pass(from: warmAnchor)

        #expect(idle.paths == ["", "/mount", "/mount/inside"], "The server notices changes made behind its back only when the directory is read.")
    }

    @Test func anExternalStorageBelowAnUnchangedDirectoryIsListedOnEveryPass() async throws {
        let parent = makeFolder("parent", in: rootItem)
        let mount = makeFolder("mount", in: parent)
        let inside = makeFolder("inside", in: mount)
        let other = makeFolder("other", in: rootItem)
        mount.mountType = "external"
        inside.mountType = "external"
        seed(rootItem, visited: true)
        seed(parent, visited: true)
        seed(mount, visited: true)
        seed(inside, visited: true)
        seed(other, visited: true)
        let warmAnchor = try await warmUp()

        let idle = try await pass(from: warmAnchor)

        #expect(idle.paths == ["", "/parent", "/parent/mount", "/parent/mount/inside"], "The walk has to pass through the unchanged parent to reach the mount.")
    }

    @Test func aMountPointIsReconciledByTheStateItsParentLists() async throws {
        let mount = makeFolder("mount", in: rootItem)
        mount.permissions = "SRGDNVCK"
        mount.permissionsAsListedByParent = "SRGNV"
        mount.versionIdentifierAsListedByParent = "mount-v1-listed"
        let f = makeFile("f", in: mount)
        seed(rootItem, visited: true)
        seed(mount, visited: true)
        seed(f, downloaded: true)
        let warmAnchor = try await warmUp()

        let idle = try await pass(from: warmAnchor)

        #expect(idle.paths == [""], "The server rewrites a mount point's permissions in its parent's listing; the walk compares against that view.")
        #expect(manager.scannedRemoteStateForTesting(ocId: "mount") == "mount-v1-listed|SRGNV")
    }

    // MARK: - Listing budget

    @Test func aPassStopsStartingSiblingsAtItsBudgetAndAsksForTheNextOne() async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: a)
        makeFile("f", in: b)
        let c = makeFolder("c", in: rootItem)
        makeFile("g", in: c)
        seedTree()
        // Only on the server: h is found by a's listing, the one in flight at the deadline; i waits in c, which is not started.
        makeFile("h", in: a)
        makeFile("i", in: c)
        // The listing of a outlasts the budget: the chain below it still completes, c is not started.
        remoteInterface.enumerateLatencyBySuffix = ["/a": .seconds(2)]
        let signals = SignalCount()

        let cut = try await pass(limits: WorkingSetScanLimits(listingBudget: .seconds(1), resumeDelay: .zero, concurrentListings: 1), signalling: signals)

        #expect(cut.observer.error == nil)
        #expect(cut.paths == ["", "/a", "/a/b"])
        #expect(cut.reported.contains("h"), "What the listing in flight found is delivered.")
        #expect(!cut.reported.contains("i"), "c was not started.")
        #expect(manager.scannedRemoteStateForTesting(ocId: "a") != nil, "The chain below a was completed.")
        #expect(manager.scannedRemoteStateForTesting(ocId: "c") == nil)
        #expect(try #require(cut.anchor).rawValue != anchor.rawValue, "The anchor advances.")
        try await waitUntil("The working set is signalled again for the rest.") { signals.value == 1 }

        remoteInterface.enumerateLatencyBySuffix = [:]
        let resumed = try await pass(from: cut.anchor)

        #expect(resumed.paths == ["", "/c"], "The next pass resumes where this one stopped.")
        #expect(resumed.reported.contains("i"))
        let idle = try await pass(from: resumed.anchor)
        #expect(idle.paths == [""])
    }

    @Test func aChainLongerThanTheBudgetStillCompletes() async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: a)
        makeFile("f", in: b)
        seedTree()
        // Every pass: a's listing alone outlasts the budget.
        remoteInterface.enumerateLatencyBySuffix = ["/a": .seconds(2)]
        let limits = WorkingSetScanLimits(listingBudget: .seconds(1), resumeDelay: .zero, concurrentListings: 1)

        let first = try await pass(limits: limits)
        #expect(first.paths == ["", "/a", "/a/b"], "The first descent below a listed directory is taken past the budget.")
        let second = try await pass(from: first.anchor, limits: limits)
        #expect(second.paths == [""], "The chain is reconciled; without the exemption every pass would stop at a.")
    }

    @Test func aPassWhichStoppedEarlyReportsNoDeletionsAndTheNextOneTellsAMoveFromOne() async throws {
        let p = makeFolder("p", in: rootItem)
        let d = makeFolder("d", in: p)
        makeFile("f", in: d)
        let q = makeFolder("q", in: rootItem)
        seedTree()
        let warmAnchor = try await warmUp()
        // d moves from p to q on the server; p's listing outlasts the budget, so q is never reached in this pass.
        d.move(to: q)
        remoteInterface.enumerateLatencyBySuffix = ["/p": .seconds(2)]

        let cut = try await pass(from: warmAnchor, limits: WorkingSetScanLimits(listingBudget: .seconds(1), resumeDelay: .zero, concurrentListings: 1))

        #expect(cut.paths == ["", "/p"])
        #expect(cut.deleted.isEmpty, "A pass which did not reach q cannot tell the move from a deletion.")
        #expect(manager.itemMetadata(ocId: "d")?.deleted == false, "The tombstone is revived.")
        #expect(manager.scannedRemoteStateForTesting(ocId: "p") == nil, "p is forgotten, so the next pass lists it again.")

        // Serial again, so the listings are exactly the walk's: p and q read together would also have p's
        // row of d checked at its stored path, because q lists it before p's listing has tombstoned it.
        remoteInterface.enumerateLatencyBySuffix = [:]
        let resumed = try await pass(from: cut.anchor, limits: WorkingSetScanLimits(listingBudget: .seconds(20), resumeDelay: .zero, concurrentListings: 1))

        #expect(resumed.paths.prefix(2) == ["", "/q"], "q, which the cut pass did not start, comes first.")
        #expect(resumed.paths.contains("/p"))
        #expect(resumed.deleted.isEmpty, "d was met alive under q.")
        #expect(manager.itemMetadata(ocId: "d")?.serverUrl == q.remotePath)
    }

    @Test func aPassWhichStoppedEarlyReportsAFileReplacedUnderItsNameDeleted() async throws {
        let p = makeFolder("p", in: rootItem)
        let old = makeFile("f", in: p)
        old.identifier = "f-old"
        let q = makeFolder("q", in: rootItem)
        seed(rootItem, visited: true)
        seed(p, visited: true)
        seed(old, downloaded: true)
        seed(q, visited: true)
        // f is replaced on the server by another file under its name; p's listing outlasts the budget, so q is not started.
        p.removeChild(old)
        let new = makeFile("f", in: p)
        new.identifier = "f-new"
        remoteInterface.enumerateLatencyBySuffix = ["/p": .seconds(2)]

        let cut = try await pass(limits: WorkingSetScanLimits(listingBudget: .seconds(1), resumeDelay: .zero, concurrentListings: 1))

        #expect(cut.paths == ["", "/p"])
        #expect(cut.deleted == ["f-old"], "Revived, the old file would share its path with the new one.")
        #expect(cut.reported.contains("f-new"))
        #expect(manager.itemMetadata(ocId: "f-old")?.deleted != false, "The old row is a tombstone, or gone once the deletion is acknowledged.")
        #expect(manager.itemMetadata(ocId: "f-new")?.deleted == false)
        #expect(manager.liveItemOccupies(serverUrl: p.remotePath, fileName: "f", otherThan: "f-new") == false, "Only the new file is live at the path.")
    }

    @Test func aPassWhichStoppedEarlyReportsAFolderReplacedUnderItsNameDeleted() async throws {
        let p = makeFolder("p", in: rootItem)
        let old = makeFolder("d", in: p)
        let f = makeFile("f", in: old)
        let q = makeFolder("q", in: rootItem)
        seed(rootItem, visited: true)
        seed(p, visited: true)
        seed(old, visited: true)
        seed(f, downloaded: true)
        seed(q, visited: true)
        // d is replaced on the server by another folder under its name; p's listing outlasts the budget, so q is not started.
        p.removeChild(old)
        makeFolder("d", in: p).identifier = "d-new"
        remoteInterface.enumerateLatencyBySuffix = ["/p": .seconds(2)]

        let cut = try await pass(limits: WorkingSetScanLimits(listingBudget: .seconds(1), resumeDelay: .zero, concurrentListings: 1))

        #expect(cut.paths == ["", "/p"])
        #expect(cut.deleted == ["d"], "The listing parked the old folder to give its name to the new one; revived, it would stay live.")
        #expect(manager.itemMetadata(ocId: "d")?.deleted == true)
        #expect(manager.itemMetadata(ocId: "d-new")?.deleted == false)
    }

    @Test func aFileWhichMovedWhileAnotherTookItsNameKeepsItsPinAcrossAPassWhichStoppedEarly() async throws {
        let p = makeFolder("p", in: rootItem)
        let q = makeFolder("q", in: rootItem)
        let f = makeFile("f", in: p)
        seed(rootItem, visited: true)
        seed(p, visited: true)
        seed(q, visited: true)
        var pinned = f.toItemMetadata(account: account)
        pinned.downloaded = true
        pinned.keepDownloaded = true
        pinned.syncTime = oldSyncTime
        manager.addItemMetadata(pinned)
        // f moves from p to q on the server and another file takes its name; p's listing outlasts the budget, so q is not started.
        f.move(to: q)
        makeFile("f", in: p).identifier = "f-new"
        remoteInterface.enumerateLatencyBySuffix = ["/p": .seconds(2)]
        let limits = WorkingSetScanLimits(listingBudget: .seconds(1), resumeDelay: .zero, concurrentListings: 1)

        let cut = try await pass(limits: limits)

        #expect(cut.paths == ["", "/p"])
        #expect(cut.deleted == ["f"], "Revived, f would share its path with the new file.")
        #expect(manager.itemMetadata(ocId: "f")?.deleted == true, "The acknowledged deletion leaves the row, as f may have moved into q.")

        let resumed = try await pass(from: cut.anchor, limits: limits)

        #expect(resumed.reported.contains("f"))
        #expect(manager.itemMetadata(ocId: "f")?.serverUrl == q.remotePath)
        #expect(manager.itemMetadata(ocId: "f")?.keepDownloaded == true, "f keeps the pin it had before the move.")
    }

    @Test func aFileWhichMovedWhileAnotherTookItsNameKeepsItsPinAcrossAPassWhoseRootListingFails() async throws {
        let p = makeFolder("p", in: rootItem)
        let q = makeFolder("q", in: rootItem)
        let f = makeFile("f", in: p)
        seed(rootItem, visited: true)
        seed(p, visited: true)
        seed(q, visited: true)
        var pinned = seed(f, downloaded: true)
        pinned.keepDownloaded = true
        manager.addItemMetadata(pinned)
        // f moves from p to q on the server and another file takes its name; p's listing outlasts the budget, so q is not started.
        f.move(to: q)
        makeFile("f", in: p).identifier = "f-new"
        remoteInterface.enumerateLatencyBySuffix = ["/p": .seconds(2)]
        let limits = WorkingSetScanLimits(listingBudget: .seconds(1), resumeDelay: .zero, concurrentListings: 1)
        let cut = try await pass(limits: limits)
        #expect(cut.deleted == ["f"])

        remoteInterface.enumerateErrorBySuffix = ["/" + account.id: NKError(statusCode: 502, fallbackDescription: "Bad Gateway")]
        let failed = try await pass(from: cut.anchor, limits: limits)

        #expect(failed.paths == [""])
        #expect(!failed.deleted.contains("f"), "A pass which listed nothing did not decide about f.")
        #expect(manager.itemMetadata(ocId: "f")?.deleted == true, "The row stays for the pass which decides.")

        remoteInterface.enumerateErrorBySuffix = [:]
        remoteInterface.enumerateLatencyBySuffix = [:]
        let resumed = try await pass(from: failed.anchor, limits: limits)

        #expect(resumed.reported.contains("f"))
        let moved = try #require(manager.itemMetadata(ocId: "f"))
        #expect(moved.serverUrl == q.remotePath)
        #expect(moved.keepDownloaded, "f keeps the pin it had before the move.")
        #expect(moved.downloaded, "f keeps its download.")
    }

    @Test func aFileWhichMovedWhileAnotherTookItsNameKeepsItsPinAcrossAPassWhoseListingOfItsNewFolderFails() async throws {
        let p = makeFolder("p", in: rootItem)
        let q = makeFolder("q", in: rootItem)
        let f = makeFile("f", in: p)
        seed(rootItem, visited: true)
        seed(p, visited: true)
        seed(q, visited: true)
        var pinned = seed(f, downloaded: true)
        pinned.keepDownloaded = true
        manager.addItemMetadata(pinned)
        f.move(to: q)
        makeFile("f", in: p).identifier = "f-new"

        // A zero budget lets the scan follow the first child at each level but stops it
        // from starting a sibling. It sees the replacement in p and leaves q for the next pass.
        let cutLimits = WorkingSetScanLimits(listingBudget: .zero, resumeDelay: .zero, concurrentListings: 1)
        let cut = try await pass(limits: cutLimits)
        #expect(cut.deleted == ["f"])

        // Give both recovery passes the default budget so a slow failure in q still
        // leaves time to list p and the next pass can discover the moved file.
        let limits = WorkingSetScanLimits(
            listingBudget: WorkingSetScanLimits.default.listingBudget,
            resumeDelay: .zero,
            concurrentListings: 1
        )
        remoteInterface.enumerateErrorBySuffix = ["/q": NKError(statusCode: 502, fallbackDescription: "Bad Gateway")]
        let failed = try await pass(from: cut.anchor, limits: limits)

        #expect(failed.paths == ["", "/q", "/p"])
        #expect(manager.itemMetadata(ocId: "f")?.deleted == true, "f may have moved into q, so its row stays for the pass which decides.")

        remoteInterface.enumerateErrorBySuffix = [:]
        let resumed = try await pass(from: failed.anchor, limits: limits)

        #expect(resumed.reported.contains("f"))
        let moved = try #require(manager.itemMetadata(ocId: "f"))
        #expect(moved.serverUrl == q.remotePath)
        #expect(moved.keepDownloaded, "f keeps the pin it had before the move.")
        #expect(moved.downloaded, "f keeps its download.")
    }

    @Test func removingAReplacementWhileOfflineDoesNotRestoreTwoFilesAtOnePath() async throws {
        // Each pass with a zero budget reaches one more folder before it can find the original in c.
        _ = makeFolder("a", in: rootItem)
        _ = makeFolder("b", in: rootItem)
        let destination = makeFolder("c", in: rootItem)
        let original = makeFile("f", in: rootItem)
        seedTree()
        var pinned = seed(original, downloaded: true)
        pinned.keepDownloaded = true
        manager.addItemMetadata(pinned)
        original.move(to: destination)
        let replacement = makeFile("f", in: rootItem)
        replacement.identifier = "replacement"
        let limits = WorkingSetScanLimits(listingBudget: .zero, resumeDelay: .zero, concurrentListings: 1)
        let first = try await pass(limits: limits)
        try #require(first.deleted.contains("f"))
        try #require(first.reported.contains("replacement"))

        remoteInterface.enumerateErrorBySuffix = ["/" + account.id: NKError(statusCode: 502, fallbackDescription: "Bad Gateway")]
        let offline = try await pass(from: first.anchor)
        remoteInterface.enumerateErrorBySuffix = [:]
        rootItem.removeChild(replacement)
        let partial = try await pass(from: offline.anchor, limits: limits)

        #expect(!partial.reported.contains("f"))
        #expect(manager.itemMetadata(ocId: "f")?.deleted == true)
        #expect(manager.itemMetadata(ocId: "replacement")?.deleted == false)

        let complete = try await pass(from: partial.anchor)
        #expect(complete.deleted.contains("replacement"))
        let moved = try #require(manager.itemMetadata(ocId: "f"))
        #expect(moved.serverUrl == destination.remotePath)
        #expect(moved.keepDownloaded)
        #expect(moved.downloaded)
    }

    @Test func aPassWhichStoppedEarlyReportsAnEarlierTombstoneDeletedAndRevivesOnlyItsOwn() async throws {
        let p = makeFolder("p", in: rootItem)
        let g = makeFile("g", in: p)
        let s = makeFolder("s", in: p)
        let f = makeFile("f", in: s)
        makeFolder("q", in: rootItem)
        seedTree()
        seed(f, downloaded: true)
        // The system deleted f before the pass, as `Item.delete` does: the server removes it and the row is a tombstone.
        s.removeChild(f)
        #expect(manager.deleteItemMetadata(ocId: "f"))
        // g goes on the server only, so the pass's own listing of p tombstones it; p's listing outlasts the budget, so q is not started.
        p.removeChild(g)
        remoteInterface.enumerateLatencyBySuffix = ["/p": .seconds(2)]

        let cut = try await pass(limits: WorkingSetScanLimits(listingBudget: .seconds(1), resumeDelay: .zero, concurrentListings: 1))

        #expect(cut.paths == ["", "/p", "/p/s"])
        #expect(!cut.reported.contains("f"), "f was deleted before the pass; reviving it would hand it back as live.")
        #expect(cut.deleted.contains("f"))
        #expect(manager.itemMetadata(ocId: "f")?.deleted != false, "f is a tombstone, or gone once the deletion is acknowledged.")
        #expect(manager.scannedRemoteStateForTesting(ocId: "s") != nil, "s tombstoned nothing live, so it keeps its state.")
        #expect(!cut.deleted.contains("g"), "A pass which did not reach q cannot tell g's deletion from a move.")
        #expect(manager.itemMetadata(ocId: "g")?.deleted == false, "The tombstone this pass wrote is revived.")
        #expect(manager.scannedRemoteStateForTesting(ocId: "p") == nil, "p is forgotten, so the next pass decides about g.")
    }

    @Test func aListingWhichOutlastsTheBudgetEveryPassDoesNotKeepItsSiblingWaiting() async throws {
        let p = makeFolder("p", in: rootItem)
        let d = makeFolder("d", in: p)
        makeFile("f", in: d)
        let q = makeFolder("q", in: rootItem)
        seedTree()
        let warmAnchor = try await warmUp()
        // d moves from p to q on the server, and p's listing outlasts the budget on every pass.
        d.move(to: q)
        remoteInterface.enumerateLatencyBySuffix = ["/p": .seconds(2)]
        let limits = WorkingSetScanLimits(listingBudget: .seconds(1), resumeDelay: .zero, concurrentListings: 1)

        let cut = try await pass(from: warmAnchor, limits: limits)
        #expect(cut.paths == ["", "/p"])

        // Every pass runs on an enumerator of its own, as the framework may create one for each.
        let resumed = try await pass(from: cut.anchor, limits: limits)

        #expect(resumed.paths.prefix(2) == ["", "/q"], "q, which the first pass did not start, is listed first.")
        #expect(resumed.deleted.isEmpty, "d was met alive under q.")
        #expect(manager.itemMetadata(ocId: "d")?.serverUrl == q.remotePath)
    }

    @Test func twoListingsWhichOutlastTheBudgetEveryPassDoNotKeepAThirdSiblingWaiting() async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: rootItem)
        let c = makeFolder("c", in: rootItem)
        // a and b are listed on every pass; with a zero budget every listing outlasts it, so a pass lists one chain.
        a.mountType = "external"
        b.mountType = "external"
        seedTree()
        makeFile("g", in: c)
        let limits = WorkingSetScanLimits(listingBudget: .zero, resumeDelay: .zero)
        var anchor = anchor
        var listedTopLevel: [String] = []
        var reported = false

        for _ in 0 ..< 3 where !reported {
            let cut = try await pass(from: anchor, limits: limits)
            listedTopLevel.append(contentsOf: cut.paths.dropFirst().prefix(1))
            reported = cut.reported.contains("g")
            anchor = try #require(cut.anchor)
        }

        #expect(listedTopLevel == ["/a", "/b", "/c"], "Each sibling gets its turn within as many passes as there are siblings.")
        #expect(reported, "The new file in c is found.")
    }

    @Test func aDeletionIsReportedWhenEveryPassStopsEarly() async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: rootItem)
        let f = makeFile("f", in: rootItem)
        // a and b are listed on every pass; with a zero budget a pass lists one of them, so every pass stops early.
        a.mountType = "external"
        b.mountType = "external"
        seedTree()
        seed(f, downloaded: true)
        rootItem.removeChild(f)
        let limits = WorkingSetScanLimits(listingBudget: .zero, resumeDelay: .zero)
        var anchor = anchor
        var deletedInPass: Int?

        for passNumber in 1 ... 4 where deletedInPass == nil {
            let cut = try await pass(from: anchor, limits: limits)
            #expect(cut.paths.count == 2, "Every pass stops early.")
            if cut.deleted.contains("f") {
                deletedInPass = passNumber
            }
            anchor = try #require(cut.anchor)
        }

        #expect(deletedInPass == 3, "Once a and b were both listed since f was first found missing, neither can hold it.")
    }

    @Test func aMoveIntoTheSiblingWhichPassesStoppingEarlyReachLastIsNotReportedAsADeletion() async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: rootItem)
        let c = makeFolder("c", in: rootItem)
        let f = makeFile("f", in: rootItem)
        a.mountType = "external"
        b.mountType = "external"
        seedTree()
        seed(f, downloaded: true)
        // The second pass finds f missing again before any pass has reached c.
        f.move(to: c)
        let limits = WorkingSetScanLimits(listingBudget: .zero, resumeDelay: .zero)
        var anchor = anchor
        var deleted = Set<String>()

        for _ in 1 ... 3 {
            let cut = try await pass(from: anchor, limits: limits)
            deleted.formUnion(cut.deleted)
            anchor = try #require(cut.anchor)
        }

        #expect(!deleted.contains("f"))
        #expect(manager.itemMetadata(ocId: "f")?.serverUrl == c.remotePath)
        #expect(manager.itemMetadata(ocId: "f")?.deleted == false)
    }

    @Test func aDirectoryBelowAListingWhichOutlastsTheBudgetIsReachedAlthoughASiblingIsListedEveryPass() async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: rootItem)
        let child = makeFolder("child", in: b)
        // a is listed on every pass and comes first in listing order; b's listing outlasts the budget, so a pass which does not continue its chain through b leaves child waiting.
        a.mountType = "external"
        seedTree()
        makeFile("new", in: child)
        remoteInterface.enumerateLatencyBySuffix = ["/b": .seconds(1)]
        let limits = WorkingSetScanLimits(listingBudget: .milliseconds(500), resumeDelay: .zero)
        var anchor = anchor
        var foundInPass: Int?

        for passNumber in 1 ... 3 where foundInPass == nil {
            let cut = try await pass(from: anchor, limits: limits)
            if cut.reported.contains("new") {
                foundInPass = passNumber
            }
            anchor = try #require(cut.anchor)
        }

        #expect(foundInPass == 2, "b, whose subtree the first pass did not finish, leads the second pass and continues its chain down to child.")
    }

    @Test func aTombstoneWhichAPassStoppingEarlyCouldNotReviveIsNotReportedAsADeletion() async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: rootItem)
        let c = makeFolder("c", in: rootItem)
        let f = makeFile("f", in: rootItem)
        // a and b are listed on every pass; with a zero budget a pass lists one top-level directory, and c comes third.
        a.mountType = "external"
        b.mountType = "external"
        seedTree()
        seed(f, downloaded: true)
        f.move(to: c)
        let limits = WorkingSetScanLimits(listingBudget: .zero, resumeDelay: .zero)
        try manager.setRevivalFailureForTesting(true)

        let first = try await pass(limits: limits)
        #expect(manager.itemMetadata(ocId: "f")?.deleted == true, "The revive failed.")
        #expect(!first.deleted.contains("f"), "The tombstone of the root's listing is not delivered.")

        let second = try await pass(from: first.anchor, limits: limits)
        #expect(second.paths == ["", "/b"])
        #expect(!second.deleted.contains("f"), "The standing tombstone is not taken for a deletion concluded earlier.")

        try manager.setRevivalFailureForTesting(false)
        let third = try await pass(from: second.anchor, limits: limits)
        #expect(third.paths == ["", "/c"])
        #expect(!third.deleted.contains("f"))
        #expect(manager.itemMetadata(ocId: "f")?.serverUrl == c.remotePath)
        #expect(manager.itemMetadata(ocId: "f")?.deleted == false)
    }

    @Test func aTombstoneWhichAPassStoppingEarlyCouldNotReviveIsNotReportedAsADeletionByAPassWhoseRootListingFails() async throws {
        let p = makeFolder("p", in: rootItem)
        let q = makeFolder("q", in: rootItem)
        let f = makeFile("f", in: p)
        seedTree()
        seed(f, downloaded: true)
        // f moves from p to q on the server; with a zero budget the pass lists the chain through p and does not start q.
        f.move(to: q)
        try manager.setRevivalFailureForTesting(true)
        let limits = WorkingSetScanLimits(listingBudget: .zero, resumeDelay: .zero)
        let cut = try await pass(limits: limits)
        #expect(cut.paths == ["", "/p"])
        #expect(manager.itemMetadata(ocId: "f")?.deleted == true, "The revive failed.")

        remoteInterface.enumerateErrorBySuffix = ["/" + account.id: NKError(statusCode: 502, fallbackDescription: "Bad Gateway")]
        let failed = try await pass(from: cut.anchor, limits: limits)

        #expect(failed.paths == [""])
        #expect(!failed.deleted.contains("f"), "No pass decided about f.")
        #expect(manager.itemMetadata(ocId: "f")?.deleted == true, "The tombstone stands for the pass which decides.")
    }

    @Test func anEnumeratorWhichReplacesAnotherBetweenBatchesAsksForTheNextPass() async throws {
        let a = makeFolder("a", in: rootItem)
        let c = makeFolder("c", in: rootItem)
        makeFile("g", in: c)
        seedTree()
        // Two changes in a, the one chain a zero budget still lists; c is the sibling it refuses.
        makeFile("h", in: a)
        makeFile("i", in: a)
        let signals = SignalCount()
        let limits = WorkingSetScanLimits(listingBudget: .zero, resumeDelay: .zero)
        let first = try Enumerator(
            enumeratedItemIdentifier: .workingSet, account: account, remoteInterface: remoteInterface, dbManager: manager,
            scanLimits: limits, log: FileProviderLogMock()
        )
        let replacement = try Enumerator(
            enumeratedItemIdentifier: .workingSet, account: account, remoteInterface: remoteInterface, dbManager: manager,
            scanLimits: limits, changeNotificationInterface: MockChangeNotificationInterface { signals.increment() }, log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: first)
        observer.suggestedBatchSize = 1
        // The framework may invalidate an enumerator after an intermediate batch and ask a new one for the rest.
        observer.beforeFinishEnumeratingChanges = { [unowned observer] in observer.enumerator = replacement }

        try await observer.enumerateChanges(from: anchor)

        #expect(observer.finishes.count >= 2, "Two changes at one per batch.")
        try await waitUntil("The replacement delivers the last batch and asks for the next pass.") { signals.value == 1 }
    }

    @Test func thePassAsksForTheNextOneOnlyAfterItsLastBatch() async throws {
        let a = makeFolder("a", in: rootItem)
        let c = makeFolder("c", in: rootItem)
        makeFile("g", in: c)
        seedTree()
        // Two changes in a, the one chain a zero budget still lists; c is the sibling it refuses.
        makeFile("h", in: a)
        makeFile("i", in: a)
        let signals = SignalCount()
        recorder.reset()
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet, account: account, remoteInterface: remoteInterface, dbManager: manager,
            scanLimits: WorkingSetScanLimits(listingBudget: .zero, resumeDelay: .zero),
            changeNotificationInterface: MockChangeNotificationInterface { signals.increment() }, log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        observer.suggestedBatchSize = 1
        let signalsSeenAtFinishes = SignalCount()
        observer.beforeFinishEnumeratingChanges = { signalsSeenAtFinishes.add(signals.value) }

        try await observer.enumerateChanges(from: anchor)

        #expect(observer.finishes.count >= 2, "Two changes at one per batch.")
        #expect(signalsSeenAtFinishes.value == 0, "No signal while a batch of this pass is still being finished.")
        try await waitUntil("Signalled once the last batch is acknowledged.") { signals.value == 1 }
    }

    @Test func aCutPassKeepsTheStateOfTheSubtreesItCompleted() async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: a)
        makeFile("f", in: b)
        let c = makeFolder("c", in: rootItem)
        makeFile("g", in: c)
        seedTree()
        // The listing of b, the last below a, outlasts the budget: a is complete, c is not started.
        remoteInterface.enumerateLatencyBySuffix = ["/b": .seconds(2)]

        let cut = try await pass(limits: WorkingSetScanLimits(listingBudget: .seconds(1), resumeDelay: .zero, concurrentListings: 1))

        #expect(cut.paths == ["", "/a", "/a/b"])
        #expect(manager.scannedRemoteStateForTesting(ocId: "a") != nil, "Everything below a was listed.")
        #expect(manager.scannedRemoteStateForTesting(ocId: "c") == nil)

        remoteInterface.enumerateLatencyBySuffix = [:]
        let resumed = try await pass(from: cut.anchor)

        #expect(resumed.paths == ["", "/c"], "The completed subtree is skipped.")
    }

    @Test func aZeroBudgetStillCompletesOneChain() async throws {
        let a = makeFolder("a", in: rootItem)
        makeFile("f", in: a)
        let c = makeFolder("c", in: rootItem)
        makeFile("g", in: c)
        seedTree()
        let signals = SignalCount()

        let cut = try await pass(limits: WorkingSetScanLimits(listingBudget: .zero, resumeDelay: .zero), signalling: signals)

        #expect(cut.paths == ["", "/a"])
        #expect(cut.observer.error == nil)
        try await waitUntil("The rest is asked for.") { signals.value == 1 }
    }

    @Test func aPassWithinItsBudgetAsksForNothing() async throws {
        let a = makeFolder("a", in: rootItem)
        makeFile("f", in: a)
        seedTree()
        let signals = SignalCount()

        _ = try await pass(signalling: signals)
        try await Task.sleep(for: .milliseconds(50))

        #expect(signals.value == 0)
    }

    @Test func passesWhichStopEarlyAskForTheNextOneOnlyWhileAFolderNoneOfThemListedIsLeft() async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: rootItem)
        let c = makeFolder("c", in: rootItem)
        // a and b are listed on every pass; with a zero budget a pass lists one top-level folder, so every pass stops early, as when listing them all takes longer than the budget.
        a.mountType = "external"
        b.mountType = "external"
        seedTree()
        makeFile("new", in: c)

        let run = try await passesInARow(3, from: anchor, limits: WorkingSetScanLimits(listingBudget: .zero, resumeDelay: .zero))

        #expect(run.passes.map { Array($0.paths.dropFirst()) } == [["/a"], ["/b"], ["/c"]])
        #expect(run.passes[2].reported.contains("new"), "The follow-ups reach the folder the first pass left.")
        #expect(run.asked == [true, true, false], "Once each folder was listed by one of the passes, no further pass is asked for.")
    }

    @Test func aPassWhichDoesNotReachAFolderThatChangedSinceItWasListedAsksForTheNextOne() async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: rootItem)
        let c = makeFolder("c", in: rootItem)
        // a and b are listed on every pass; with a zero budget a pass lists one top-level folder, so every pass stops early.
        a.mountType = "external"
        b.mountType = "external"
        seedTree()
        let limits = WorkingSetScanLimits(listingBudget: .zero, resumeDelay: .zero)
        let idle = try await passesInARow(3, from: anchor, limits: limits)
        try #require(idle.asked == [true, true, false], "The passes went idle once a, b and c were each listed.")

        // The app signals the working set for the new file; a, listed least recently, comes first.
        makeFile("new", in: c)
        c.bumpVersion()
        let run = try await passesInARow(2, from: #require(idle.passes.last?.anchor), limits: limits)

        #expect(run.passes.map { Array($0.paths.dropFirst()) } == [["/a"], ["/c"]])
        #expect(run.passes[1].reported.contains("new"), "c changed since it was listed, so the follow-up lists it first.")
        #expect(run.asked == [true, false])
    }

    @Test(arguments: [false, true])
    func aPassAfterThePassesWentIdleAsksForTheOnesWhichDecideADeletion(revivalFails: Bool) async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: rootItem)
        let f = makeFile("f", in: a)
        // a and b are listed on every pass; with a zero budget a pass lists one of them, so every pass stops early.
        a.mountType = "external"
        b.mountType = "external"
        seedTree()
        seed(f, downloaded: true)
        let limits = WorkingSetScanLimits(listingBudget: .zero, resumeDelay: .zero)
        let idle = try await passesInARow(2, from: anchor, limits: limits)
        try #require(idle.asked == [true, false], "The passes went idle once a and b were each listed.")

        // The app signals the working set for the deletion; a, listed least recently, comes first.
        a.removeChild(f)
        // A pass which stopped early revives the tombstone it wrote; when the store refuses, the tombstone stands until a pass decides the deletion.
        try manager.setRevivalFailureForTesting(revivalFails)
        let run = try await passesInARow(3, from: #require(idle.passes.last?.anchor), limits: limits)

        #expect(run.passes.map { Array($0.paths.dropFirst()) } == [["/a"], ["/b"], ["/a"]])
        #expect(!run.passes[0].deleted.contains("f"), "A pass which did not list b cannot tell the deletion from a move into b.")
        #expect(run.passes[2].deleted.contains("f"), "Once b was listed since f was found missing, the deletion is decided.")
        #expect(run.asked == [true, true, false])
    }

    @Test func concurrentListingsConfirmAPendingDeletion() async throws {
        let parent = makeFolder("a", in: rootItem)
        let sibling = makeFolder("b", in: rootItem)
        let file = makeFile("f", in: parent)
        parent.mountType = "external"
        sibling.mountType = "external"
        seedTree()
        seed(file, downloaded: true)
        parent.removeChild(file)

        let partial = WorkingSetScanLimits(listingBudget: .zero, resumeDelay: .zero)
        let pending = try await passesInARow(2, from: anchor, limits: partial)
        try #require(pending.passes.map { $0.paths } == [["", "/a"], ["", "/b"]])
        #expect(pending.passes.allSatisfy { !$0.deleted.contains("f") })
        #expect(pending.asked == [true, true])

        let gate = ConcurrentCallGate(width: 2)
        remoteInterface.enumerateHandler = { [recorder] in
            // The root listing must finish before either child can start.
            if recorder.count > 1 {
                await gate.pass()
            }
        }
        defer { remoteInterface.enumerateHandler = nil }

        let concurrent = WorkingSetScanLimits(listingBudget: .seconds(20), resumeDelay: .zero, concurrentListings: 2)
        let resumed = try await passesInARow(1, from: #require(pending.passes.last?.anchor), limits: concurrent)
        let final = try #require(resumed.passes.first)
        #expect(await gate.peak == 2)
        #expect(Set(final.paths) == ["", "/a", "/b"])
        #expect(final.deleted == ["f"])
        #expect(resumed.asked == [false])
    }

    @Test func aPassAsksForTheNextOneWhileADeletionWaitsAlthoughEveryFolderWasListedSinceItWasFound() async throws {
        let p = makeFolder("p", in: rootItem)
        let s = makeFolder("s", in: rootItem)
        let f = makeFile("f", in: p)
        p.mountType = "external"
        s.mountType = "external"
        seedTree()
        seed(f, downloaded: true)
        p.removeChild(f)

        // With a zero budget each pass lists just the least recently covered folder.
        let limits = WorkingSetScanLimits(listingBudget: .zero, resumeDelay: .zero)
        let first = try await passesInARow(2, from: anchor, limits: limits)
        try #require(first.passes.map { $0.paths } == [["", "/p"], ["", "/s"]])
        #expect(first.passes.allSatisfy { !$0.deleted.contains("f") })
        #expect(first.asked == [true, true])

        // When p is listed again, s has changed. Listing s restores coverage but only the next listing of p can decide the deletion.
        s.bumpVersion()
        let resumed = try await passesInARow(3, from: #require(first.passes.last?.anchor), limits: limits)
        #expect(resumed.passes.map { $0.paths } == [["", "/p"], ["", "/s"], ["", "/p"]])
        #expect(resumed.passes.map { $0.deleted.contains("f") } == [false, false, true])
        #expect(resumed.asked == [true, true, false])
    }

    @Test func passesWhichCannotListEveryFolderStopAskingAfterTheLimitUntilOneAsksForNone() async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: rootItem)
        // a and b are listed on every pass; with a zero budget a pass lists one of them, so every pass stops early. b fails on every pass, so b is never listed.
        a.mountType = "external"
        b.mountType = "external"
        seedTree()
        remoteInterface.enumerateErrorBySuffix["/b"] = NKError(errorCode: 503, errorDescription: "Storage is temporarily not available")
        let limits = WorkingSetScanLimits(listingBudget: .zero, resumeDelay: .zero, resumeLimit: 2)

        let capped = try await passesInARow(3, from: anchor, limits: limits)

        #expect(capped.asked == [true, true, false], "Two passes in a row got their follow-up; the third gets none, although b is still not listed.")

        // b lists again, so the next pass, as the app's signal starts it, lists it and asks for none.
        remoteInterface.enumerateErrorBySuffix = [:]
        let recovered = try await passesInARow(1, from: #require(capped.passes.last?.anchor), limits: limits)
        for name in ["c", "d"] {
            let folder = makeFolder(name, in: rootItem)
            folder.mountType = "external"
            seed(folder, visited: true)
        }
        let later = try await passesInARow(1, from: #require(recovered.passes.last?.anchor), limits: limits)

        #expect(recovered.asked == [false])
        #expect(later.asked == [true], "The pass which asked for none starts the count anew, so the pass which leaves d gets its follow-up.")
    }

    @Test(arguments: [false, true])
    func passesWhichCannotListAFolderListedBeforeAskForTheNextOneOnlyIfItChanged(changed: Bool) async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: rootItem)
        // a and b are listed on every pass; with a zero budget a pass lists one of them, so every pass stops early.
        a.mountType = "external"
        b.mountType = "external"
        seedTree()
        let limits = WorkingSetScanLimits(listingBudget: .zero, resumeDelay: .zero, resumeLimit: 2)
        let idle = try await passesInARow(2, from: anchor, limits: limits)
        try #require(idle.asked == [true, false], "The passes went idle once a and b were each listed.")

        // Passes start as by a signal from the app; a, listed least recently, comes first, but its listing fails on every pass, so no pass reaches b.
        if changed {
            a.bumpVersion()
        }
        remoteInterface.enumerateErrorBySuffix["/a"] = NKError(errorCode: 503, errorDescription: "Storage is temporarily not available")
        let capped = try await passesInARow(3, from: #require(idle.passes.last?.anchor), limits: limits)

        #expect(capped.passes.map { Array($0.paths.dropFirst()) } == [["/a"], ["/a"], ["/a"]])
        #expect(capped.asked == (changed ? [true, true, false] : [false, false, false]), "Only when a changed since it was listed does a pass which could not list it ask for the next one, up to the limit.")
    }

    @Test func aLockChangeIsReportedWhenTheServerPropagatesIt() async throws {
        let folder = makeFolder("folder", in: rootItem)
        let f = makeFile("f", in: folder)
        seed(rootItem, visited: true)
        seed(folder, visited: true)
        seed(f, downloaded: true)
        let warmAnchor = try await warmUp()

        f.locked = true
        f.lockOwner = "someone"
        let silent = try await pass(from: warmAnchor)
        #expect(!silent.reported.contains("f"), "Without an etag change nothing below the folder is read.")

        f.changeVersion(to: "f-locked")
        let propagated = try await pass(from: warmAnchor)
        #expect(propagated.reported.contains("f"))
        #expect(manager.itemMetadata(ocId: "f")?.lock == true)
    }

    @Test func theRootRowIsNeverReported() async throws {
        let folder = makeFolder("folder", in: rootItem)
        let f = makeFile("f", in: folder)
        seed(rootItem, visited: true)
        seed(folder, visited: true)
        seed(f, downloaded: true)
        let warmAnchor = try await warmUp()

        f.changeVersion(to: "f-v2")
        let changed = try await pass(from: warmAnchor)

        #expect(!changed.reported.contains(NSFileProviderItemIdentifier.rootContainer.rawValue))
        #expect(changed.reported.isSuperset(of: ["folder", "f"]))
    }

    @Test func aScanListingDoesNotMarkADirectoryVisited() async throws {
        let a = makeFolder("a", in: rootItem)
        let b = makeFolder("b", in: a)
        let f = makeFile("f", in: b)
        seed(rootItem, visited: true)
        seed(a)
        seed(b)
        seed(f, downloaded: true)

        _ = try await pass()

        #expect(manager.itemMetadata(ocId: "a")?.visitedDirectory == false, "Only the system's own listings count as visits.")
        #expect(manager.itemMetadata(ocId: "b")?.visitedDirectory == false)
    }
}
