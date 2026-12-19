//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing
import TestInterface

///
/// How much work enumeration does: folder listings with and without server pagination, working-set and folder change passes over a browsed account, and one reconciliation of the items the system reports as materialised.
///
/// The server is ``MockRemoteInterface`` in this process, so the figures cover this package's own work: requests decided, rows written, items reported. Each test expects its counts exactly; see "Performance tests" in the package README for how to change them.
///
@Suite(.serialized)
struct EnumerationBenchmarks {
    // MARK: - Folder listing

    /// Files in the listed folder.
    static let flatFolderFileCount = 1200

    /// Entries per server page, so a paged listing of the flat folder takes three pages.
    static let pageSize = 500

    ///
    /// One listing of a flat folder without server pagination, into a database which knows only the folder (cold) or already holds every row (warm).
    ///
    @Test(arguments: [false, true])
    func containerListing(warm: Bool) async throws {
        let counts = try await measureFlatFolderListing(warm: warm, paged: false)

        // One listing, one batch, every file reported but not the folder. The listing, the reported marks and the folder's scanned state commit separately.
        // Cold: 1200 inserts, 1200 reported marks and 3 updates of the folder. Warm: the reported marks of all 1200 files again, and the folder's scanned state.
        #expect(counts == (warm
                ? BenchmarkCounts(requests: 1, commits: 3, rowChanges: 1201, reported: 1200, batches: 1)
                : BenchmarkCounts(requests: 1, commits: 3, rowChanges: 2403, reported: 1200, batches: 1)))
    }

    ///
    /// The same listing with server pagination, which this package requests from Nextcloud 31 on.
    ///
    @Test(arguments: [false, true])
    func pagedContainerListing(warm: Bool) async throws {
        let counts = try await measureFlatFolderListing(warm: warm, paged: true)

        // 1200 files at 500 per page: 3 pages, each one request and one batch. Commits: each page, the reported marks of each page, the folder's scanned state, and one transaction which changes nothing.
        // Cold: 1201 inserts, the folder's among them, 1200 reported marks and 2 updates of the folder. Warm: per file its syncTime stamp, the revision bump this triggers and two reported marks, and the folder's updates.
        #expect(counts == (warm
                ? BenchmarkCounts(requests: 3, commits: 8, rowChanges: 4803, reported: 1200, batches: 3)
                : BenchmarkCounts(requests: 3, commits: 8, rowChanges: 2403, reported: 1200, batches: 3)))
    }

    private func measureFlatFolderListing(warm: Bool, paged: Bool) async throws -> BenchmarkCounts {
        let user = "bench-\(paged ? "paged-" : "")listing-\(warm)"
        let account = Account(user: user, id: user, serverUrl: "https://bench.nc.com", password: "abcd")
        let root = MockRemoteItem.rootItem(account: account)
        let folder = BrowsedTreeFixture.makeItem(name: "Flat", parent: root, directory: true, account: account)

        for index in 0 ..< Self.flatFolderFileCount {
            _ = BrowsedTreeFixture.makeItem(name: "file-\(index).txt", parent: folder, directory: false, account: account)
        }

        let remoteInterface = MockRemoteInterface(account: account, rootItem: root, pagination: paged)

        if paged {
            // This package requests pages from Nextcloud 31 on and sends the server's token with follow-up pages from 31.0.11, 32.0.2 and 33 on; the mock reports 28.
            for (key, value) in ["major": 33, "minor": 0, "micro": 0] {
                remoteInterface.capabilities = remoteInterface.capabilities.replacingOccurrences(of: "\"\(key)\": [0-9]+", with: "\"\(key)\": \(value)", options: .regularExpression)
            }
        }

        let recorder = EnumeratePathRecorder()
        recorder.record(on: remoteInterface)
        let capabilities = try #require(remoteInterface.directMockCapabilities())
        try #require(capabilities.major == (paged ? 33 : 28))
        await RetrievedCapabilitiesActor.shared.setCapabilities(forAccount: account.ncKitAccount, capabilities: capabilities)

        func makeDatabase() throws -> (database: TemporaryDatabase, writes: DatabaseWriteCounter) {
            let database = try TemporaryDatabase(account: account, defaults: Benchmark.defaults)
            _ = database.manager.depth1ReadUpdateItemMetadatas(
                account: account.ncKitAccount,
                serverUrl: root.remotePath,
                updatedMetadatas: [root, folder].map { $0.toItemMetadata(account: account) },
                keepExistingDownloadState: true
            )
            return (database, DatabaseWriteCounter(database.manager))
        }

        // Warm passes share one database, which the warm-ups fill.
        let shared = warm ? try makeDatabase() : nil

        defer {
            shared?.database.remove()
        }

        return try await Benchmark.measure(
            (paged ? "Paged" : "") + (warm ? "ContainerListingWarm" : "ContainerListingCold"),
            prepare: { try shared ?? makeDatabase() },
            counts: { BenchmarkCounts(recorder: recorder, writes: $0.writes) },
            run: { pass in
                // Only a paged listing uses the page size.
                let observer = try MockEnumerationObserver(enumerator: Enumerator(
                    enumeratedItemIdentifier: NSFileProviderItemIdentifier(folder.identifier),
                    account: account,
                    remoteInterface: remoteInterface,
                    dbManager: pass.database.manager,
                    pageSize: Self.pageSize,
                    log: FileProviderLogMock()
                ))
                try await observer.enumerateItems()
                #expect(Set(observer.items.map(\.itemIdentifier.rawValue)).isSuperset(of: folder.children.map(\.identifier)), "Every file of the folder must be reported.")
                return Delivery(observer)
            },
            cleanUp: { pass in
                if !warm {
                    pass.database.remove()
                }
            }
        )
    }

    // MARK: - Working-set passes

    ///
    /// The first working-set pass after the database was filled.
    ///
    @Test func workingSetColdPass() async throws {
        let counts = try await Benchmark.measure(
            "WorkingSetColdPass",
            prepare: { try await BrowsedTreeFixture(scenario: "cold-pass") },
            counts: { $0.counts },
            run: { fixture in
                let observer = try await fixture.runWorkingSetPass()
                #expect(observer.changedItems.isEmpty && observer.deletedItemIdentifiers.isEmpty, "Nothing changed since the system received the rows.")
                return Delivery(observer)
            },
            cleanUp: { $0.database.remove() }
        )

        // No folder has a scanned state recorded yet, so the pass lists all 40 listed folders and the 5 unlisted ones holding a download.
        // Commits: 45 listings, 5 for the change-delivery session, 1 for the scanned states. Rows: 45 scanned states and 2 session rows.
        #expect(counts == BenchmarkCounts(requests: 45, commits: 51, rowChanges: 47, reported: 0, batches: 1))
    }

    ///
    /// A pass when nothing changed on the server, starting where the previous pass ended, as the system chains them.
    ///
    @Test func workingSetIdlePass() async throws {
        let fixture = try await BrowsedTreeFixture(scenario: "idle-pass")

        defer {
            fixture.database.remove()
        }

        let counts = try await Benchmark.measure(
            "WorkingSetIdlePass",
            prepare: {
                try await Benchmark.waitForNextSecond()
                return fixture
            },
            counts: { $0.counts },
            run: { fixture in
                let observer = try await fixture.runWorkingSetPass()
                #expect(observer.changedItems.isEmpty && observer.deletedItemIdentifiers.isEmpty, "An idle pass must deliver nothing.")
                return Delivery(observer)
            }
        )

        // The root listing shows nothing changed below it. Commits: 1 listing, which changes nothing, and 5 for the change-delivery session. Rows: the session's.
        #expect(counts == BenchmarkCounts(requests: 1, commits: 6, rowChanges: 3, reported: 0, batches: 1))
    }

    ///
    /// Like the idle pass, but one file deep in the tree changed on the server before each pass.
    ///
    @Test func workingSetPassWithOneChangedFile() async throws {
        let fixture = try await BrowsedTreeFixture(scenario: "changed-file-pass")

        defer {
            fixture.database.remove()
        }

        let counts = try await Benchmark.measure(
            "WorkingSetPassWithOneChangedFile",
            prepare: {
                fixture.changeFileOnServer()
                try await Benchmark.waitForNextSecond()
                return fixture
            },
            counts: { $0.counts },
            run: { fixture in
                let observer = try await fixture.runWorkingSetPass()
                #expect(Set(observer.changedItems.map(\.itemIdentifier.rawValue)) == fixture.changedFileAndFoldersAboveIt, "The changed file and the folders above it, whose etags changed with it, must be reported.")
                #expect(observer.deletedItemIdentifiers.isEmpty)
                return Delivery(observer)
            }
        )

        // The changed etags lead from the root through 3 folders to the file, which is reported along with those 3 folders.
        // Commits: 4 listings, 5 for the change-delivery session, 1 for the scanned states. Rows: the 5 changed rows, the scanned states, the session and the items it delivers.
        #expect(counts == BenchmarkCounts(requests: 4, commits: 10, rowChanges: 24, reported: 4, batches: 1))
    }

    ///
    /// A pass after a folder with files appeared on the server inside a listed folder.
    ///
    /// Inside a pinned folder the pass also reads the new folder, whose files inherit the pin; elsewhere the new folder is only reported, and its files are read when it is opened.
    ///
    @Test(arguments: [false, true])
    func workingSetPassWithNewFolder(pinned: Bool) async throws {
        let counts = try await Benchmark.measure(
            pinned ? "WorkingSetPassWithNewFolderPinned" : "WorkingSetPassWithNewFolder",
            prepare: {
                let fixture = try await BrowsedTreeFixture(scenario: "new-folder-\(pinned)")

                do {
                    // Settle first, so the counted pass shows only what the new folder costs.
                    try await fixture.runWorkingSetPass()
                    try await Benchmark.waitForNextSecond()
                    try fixture.addFolderOnServer(pinningItsParent: pinned)
                    return fixture
                } catch {
                    // Benchmark.measure cleans up only after prepare returned.
                    fixture.database.remove()
                    throw error
                }
            },
            counts: { $0.counts },
            run: { fixture in
                let observer = try await fixture.runWorkingSetPass()
                let newFiles = (0 ..< BrowsedTreeFixture.filesPerFolder).map { "new-\($0).txt" }
                let expected = fixture.changedFileAndFoldersAboveIt.subtracting([fixture.changedFile.identifier]).union(["New"]).union(pinned ? newFiles : [])
                #expect(Set(observer.changedItems.map(\.itemIdentifier.rawValue)) == expected, "The new folder, the folders above it and, in a pinned parent, its files must be reported.")
                #expect(fixture.recorder.paths.contains { $0.hasSuffix("/New") } == pinned, "Only a pinned parent has the new folder read in the same pass.")
                return Delivery(observer)
            },
            cleanUp: { $0.database.remove() }
        )

        // The listings from the root to the parent, and in a pinned parent the new folder too. Reported: the new folder, its parent and the 2 folders above, and in a pinned parent the 5 new files.
        // Commits: one per listing, 5 for the change-delivery session, 1 for the scanned states.
        #expect(counts == (pinned
                ? BenchmarkCounts(requests: 5, commits: 11, rowChanges: 39, reported: 9, batches: 1)
                : BenchmarkCounts(requests: 4, commits: 10, rowChanges: 23, reported: 4, batches: 1)))
    }

    ///
    /// The first working-set pass after the system listed every visited folder, as Finder does on a walk through the tree, and the pass after it.
    ///
    /// A listing reconciles its folder when nothing below it is pending, so the passes need to read only what no listing covered.
    ///
    @Test(arguments: [false, true])
    func workingSetPassAfterSystemWalk(idle: Bool) async throws {
        let counts = try await Benchmark.measure(
            idle ? "WorkingSetIdlePassAfterSystemWalk" : "WorkingSetFirstPassAfterSystemWalk",
            prepare: {
                let fixture = try await BrowsedTreeFixture(scenario: "system-walk-\(idle)")

                do {
                    try await walk(fixture)

                    if idle {
                        try await fixture.runWorkingSetPass()
                        try await Benchmark.waitForNextSecond()
                    }

                    return fixture
                } catch {
                    // Benchmark.measure cleans up only after prepare returned.
                    fixture.database.remove()
                    throw error
                }
            },
            counts: { $0.counts },
            run: { fixture in
                let observer = try await fixture.runWorkingSetPass()
                #expect(observer.changedItems.isEmpty && observer.deletedItemIdentifiers.isEmpty, "Nothing changed on the server.")
                return Delivery(observer)
            },
            cleanUp: { $0.database.remove() }
        )

        // The walk lists a folder before its subfolders, so it reconciles only the 27 bottom folders. The first pass lists the root, 3 + 9 folders above them and the 5 unlisted folders holding a download.
        // Commits: one per listing, 5 for the change-delivery session, 1 for the scanned states. Rows: one scanned state per listing and 2 session rows.
        #expect(counts == (idle
                ? BenchmarkCounts(requests: 1, commits: 6, rowChanges: 3, reported: 0, batches: 1)
                : BenchmarkCounts(requests: 18, commits: 24, rowChanges: 20, reported: 0, batches: 1)))
    }

    ///
    /// The first pass after the system walk reads sibling folders together, as many at a time as the scan allows.
    ///
    @Test func workingSetPassReadsSiblingsTogether() async throws {
        let fixture = try await BrowsedTreeFixture(scenario: "siblings-together")

        defer {
            fixture.database.remove()
        }

        try await walk(fixture)
        fixture.recorder.reset()
        let gate = ConcurrentCallGate(width: workingSetScanConcurrency)
        let recorder = fixture.recorder
        fixture.remoteInterface.enumerateHandler = {
            // The root listing comes first and alone, so only the reads after it are held.
            if recorder.count > 1 {
                await gate.pass()
            }
        }

        try await fixture.runWorkingSetPass()

        #expect(await gate.peak == workingSetScanConcurrency)
    }

    private func walk(_ fixture: BrowsedTreeFixture) async throws {
        for folder in fixture.visitedFolders {
            let observer = try await fixture.listFolder(folder)
            try #require(observer.error == nil)
        }

        try await Benchmark.waitForNextSecond()
    }

    // MARK: - Folder change passes

    ///
    /// A change enumeration of one listed folder, which the system asks for whenever Finder shows the folder, with and without a changed file in it.
    ///
    @Test(arguments: [false, true])
    func folderChangePass(changed: Bool) async throws {
        typealias Pass = (fixture: BrowsedTreeFixture, folder: MockRemoteItem, anchor: NSFileProviderSyncAnchor)

        let counts = try await Benchmark.measure(
            changed ? "FolderChangePassWithOneChangedFile" : "FolderChangePass",
            prepare: { () async throws -> Pass in
                let fixture = try await BrowsedTreeFixture(scenario: "folder-change-\(changed)")

                do {
                    let folder = try #require(fixture.changedFile.parent)
                    let anchor = try fixture.makeEnumerator(for: NSFileProviderItemIdentifier(folder.identifier)).syncAnchor(at: Date())
                    try await Benchmark.waitForNextSecond()

                    if changed {
                        fixture.changeFileOnServer()
                    }

                    return (fixture, folder, anchor)
                } catch {
                    // Benchmark.measure cleans up only after prepare returned.
                    fixture.database.remove()
                    throw error
                }
            },
            counts: { $0.fixture.counts },
            run: { pass in
                let observer = try MockChangeObserver(enumerator: pass.fixture.makeEnumerator(for: NSFileProviderItemIdentifier(pass.folder.identifier)))
                try await observer.enumerateChanges(from: pass.anchor)
                let expected: Set<String> = changed ? [pass.fixture.changedFile.identifier, pass.folder.identifier] : []
                #expect(Set(observer.changedItems.map(\.itemIdentifier.rawValue)) == expected, "Only the changed file and its folder, whose etag changed with it, must be reported.")
                #expect(observer.deletedItemIdentifiers.isEmpty)
                return Delivery(observer)
            },
            cleanUp: { $0.fixture.database.remove() }
        )

        // One listing of the folder. Commits: the listing and 5 for the change-delivery session. Reported: the changed file and the folder, whose etag changed with it.
        #expect(counts == (changed
                ? BenchmarkCounts(requests: 1, commits: 6, rowChanges: 11, reported: 2, batches: 1)
                : BenchmarkCounts(requests: 1, commits: 6, rowChanges: 3, reported: 0, batches: 1)))
    }

    // MARK: - Materialised set

    ///
    /// One reconciliation of the items the system reports as materialised, after it evicted the downloads in unlisted folders and before it caught up with five files downloaded just now.
    ///
    /// Its reported count is the items the pass hands back to the extension as materialised or evicted; the extension then refreshes their ancestors.
    ///
    @Test func materializationReconciliationPass() async throws {
        typealias Pass = (fixture: BrowsedTreeFixture, reported: Set<NSFileProviderItemIdentifier>, orphans: Set<NSFileProviderItemIdentifier>)

        let counts = try await Benchmark.measure(
            "MaterializationReconciliationPass",
            prepare: { () async throws -> Pass in
                let fixture = try await BrowsedTreeFixture(scenario: "materialization-pass")

                do {
                    let manager = fixture.database.manager
                    let downloads = try #require(fixture.changedFile.parent).children

                    for file in downloads {
                        let item = try #require(await Item.storedItem(identifier: NSFileProviderItemIdentifier(file.identifier), account: fixture.account, remoteInterface: fixture.remoteInterface, dbManager: manager, log: FileProviderLogMock()))
                        let (url, _, error) = await item.fetchContents(dbManager: manager)
                        try #require(error == nil)
                        try FileManager.default.removeItem(at: #require(url))
                    }

                    let materialised = try #require(manager.materialisedItemMetadatas(account: fixture.account.ncKitAccount))
                    let orphans = Set(materialised.filter { $0.fileName.hasPrefix("orphan-") }.map { NSFileProviderItemIdentifier($0.ocId) })
                    let reported = Set(materialised.map { NSFileProviderItemIdentifier($0.ocId) })
                        .subtracting(orphans)
                        .subtracting(downloads.map { NSFileProviderItemIdentifier($0.identifier) })

                    return (fixture, reported, orphans)
                } catch {
                    // Benchmark.measure cleans up only after prepare returned.
                    fixture.database.remove()
                    throw error
                }
            },
            counts: { $0.fixture.counts },
            run: { pass in
                let manager = pass.fixture.database.manager
                let observer = MaterializedEnumerationObserver(account: pass.fixture.account, dbManager: manager, log: FileProviderLogMock()) { _, _ in }

                let (materialized, evicted) = await withCheckedContinuation { continuation in
                    observer.handleEnumeratedItems(pass.reported, account: pass.fixture.account, dbManager: manager) { materialized, evicted in
                        continuation.resume(returning: (materialized, evicted))
                    }
                }

                #expect(materialized.isEmpty, "Every reported item is already stored as materialised.")
                #expect(evicted == pass.orphans, "Exactly the downloads in unlisted folders are evicted; the fresh downloads wait for the system.")
                return Delivery(reported: materialized.count + evicted.count, batches: 1)
            },
            cleanUp: { $0.fixture.database.remove() }
        )

        // No request: the reconciliation works on the database alone, in one transaction. Reported: the 5 evicted downloads in unlisted folders.
        #expect(counts == BenchmarkCounts(requests: 0, commits: 1, rowChanges: 10, reported: 5, batches: 1))
    }
}
