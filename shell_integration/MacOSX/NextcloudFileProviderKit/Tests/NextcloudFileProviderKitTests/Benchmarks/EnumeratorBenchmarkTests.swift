//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
@testable import TestInterface
import XCTest

///
/// Request-count and timing benchmarks for the working-set change scan, run only when `NCFPK_BENCHMARKS=1` is set.
///
/// The fixture is the shape a browsed account has: a tree of visited directories three levels deep, files in every leaf, a downloaded file in some leaves, and downloaded files whose own directory was never visited. The mock server answers without latency, so the number of PROPFINDs a pass issues is the figure which carries over to a real server; the wall time covers the local work of a pass.
///
final class EnumeratorBenchmarkTests: NextcloudFileProviderKitTestCase {
    static let account = Account(
        user: "benchUser", id: "benchUserId", serverUrl: "https://bench.nc.com", password: "abcd"
    )

    static let iterationCount = 3
    static let branchingFactor = 10
    static let filesPerLeaf = 5
    static let downloadedLeafStride = 10
    static let unvisitedDirectoryCount = 50

    /// What one listing costs when the server is not in the same process.
    static let listingLatency = Duration.milliseconds(5)

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment[FilesDatabaseManagerBenchmarkTests.environmentKey] == "1",
            "Benchmarks run only with \(FilesDatabaseManagerBenchmarkTests.environmentKey)=1."
        )
    }

    private struct Fixture {
        let remoteInterface: MockRemoteInterface
        let dbManager: FilesDatabaseManager
        let recorder: EnumeratePathRecorder
        let changedLeafFile: MockRemoteItem
        let visitedDirectories: [MockRemoteItem]
        let itemCount: Int
    }

    private func makeItem(name: String, parent: MockRemoteItem, directory: Bool, data: Data? = nil) -> MockRemoteItem {
        let item = MockRemoteItem(
            identifier: name,
            versionIdentifier: "v1",
            name: name,
            remotePath: parent.remotePath + "/" + name,
            directory: directory,
            data: data,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        item.parent = parent
        parent.children.append(item)
        return item
    }

    /// Store a directory listing the way a working-set scan does, which also marks the directory visited.
    private func list(_ directory: MockRemoteItem, in dbManager: FilesDatabaseManager) {
        let files = [directory] + directory.children
        _ = try? dbManager.reconcileDepth1Read(
            account: Self.account.ncKitAccount,
            serverUrl: directory.remotePath,
            updatedMetadatas: files.map { $0.toItemMetadata(account: Self.account) },
            keepExistingDownloadState: true,
            preserveDeletedTarget: false,
            recordVisit: true,
            listedWithoutStoredRow: [],
            storedAtListingStart: nil,
            readStartedAt: Date()
        )
    }

    private func makeFixture() -> Fixture {
        let rootItem = MockRemoteItem.rootItem(account: Self.account)
        var visitedDirectories: [MockRemoteItem] = []
        var downloadedFiles: [MockRemoteItem] = []
        var itemCount = 0
        var changedLeafFile: MockRemoteItem?

        for a in 0 ..< Self.branchingFactor {
            let level1 = makeItem(name: "L1-\(a)", parent: rootItem, directory: true)
            visitedDirectories.append(level1)
            itemCount += 1

            for b in 0 ..< Self.branchingFactor {
                let level2 = makeItem(name: "L2-\(a)-\(b)", parent: level1, directory: true)
                visitedDirectories.append(level2)
                itemCount += 1

                for c in 0 ..< Self.branchingFactor {
                    let leaf = makeItem(name: "Leaf-\(a)-\(b)-\(c)", parent: level2, directory: true)
                    visitedDirectories.append(leaf)
                    itemCount += 1

                    for f in 0 ..< Self.filesPerLeaf {
                        let file = makeItem(name: "file-\(a)-\(b)-\(c)-\(f).txt", parent: leaf, directory: false, data: Data([UInt8(f)]))
                        itemCount += 1

                        if f == 0, (a * Self.branchingFactor * Self.branchingFactor + b * Self.branchingFactor + c) % Self.downloadedLeafStride == 0 {
                            downloadedFiles.append(file)
                        }

                        if a == Self.branchingFactor / 2, b == Self.branchingFactor / 2, c == Self.branchingFactor / 2, f == 1 {
                            changedLeafFile = file
                        }
                    }
                }
            }
        }

        // Downloaded files reached by identifier, whose own directory the user never listed.
        var unvisitedDirectoryFiles: [MockRemoteItem] = []
        for u in 0 ..< Self.unvisitedDirectoryCount {
            let directory = makeItem(name: "Unvisited-\(u)", parent: rootItem, directory: true)
            let file = makeItem(name: "orphan-\(u).bin", parent: directory, directory: false, data: Data([1, 2, 3]))
            unvisitedDirectoryFiles.append(file)
            itemCount += 2
        }

        let dbManager = try! FilesDatabaseManager(
            account: Self.account,
            databaseDirectory: makeDatabaseDirectory(),
            fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("benchmark"),
            log: FileProviderLogMock()
        )

        list(rootItem, in: dbManager)
        for directory in visitedDirectories {
            list(directory, in: dbManager)
        }
        for file in downloadedFiles + unvisitedDirectoryFiles {
            var metadata = file.toItemMetadata(account: Self.account)
            metadata.downloaded = true
            dbManager.addItemMetadata(metadata)
        }
        // The system holds everything the user browsed, so none of it is a pending change.
        dbManager.markReported(dbManager.itemMetadatas(account: Self.account.ncKitAccount))

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let recorder = EnumeratePathRecorder()
        recorder.record(on: remoteInterface)

        return Fixture(
            remoteInterface: remoteInterface, dbManager: dbManager, recorder: recorder, changedLeafFile: changedLeafFile!,
            visitedDirectories: visitedDirectories, itemCount: itemCount
        )
    }

    /// One working-set change pass from `anchor`.
    private func runPass(_ fixture: Fixture, from anchor: NSFileProviderSyncAnchor) async throws -> MockChangeObserver {
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: fixture.remoteInterface,
            dbManager: fixture.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges(from: anchor)
        // The main-actor job which finishes a batch acknowledges it next, so the pass ends once that job has.
        await MainActor.run {}
        XCTAssertNil(observer.error)
        return observer
    }

    ///
    /// Three passes over the same fixture: the first after the database was filled, an idle pass, and a pass after one file in one leaf changed.
    ///
    /// The request counts are asserted, not only reported: an idle pass costs the root listing alone, and one changed leaf file costs the listings on its path from the root.
    ///
    /// Timed with `ContinuousClock` and reported through ``BenchmarkReport`` rather than `measure(metrics:)`, because the passes are asynchronous.
    ///
    func testBenchmarkWorkingSetScanPasses() async throws {
        var coldDurations: [Duration] = []
        var idleDurations: [Duration] = []
        var changedDurations: [Duration] = []
        var coldRequests: [Int] = []
        var idleRequests: [Int] = []
        var changedRequests: [Int] = []
        var coldUpdates: [Int] = []
        var idleUpdates: [Int] = []
        var changedUpdates: [Int] = []
        var itemCount = 0
        let clock = ContinuousClock()

        for _ in 0 ..< Self.iterationCount {
            let fixture = makeFixture()
            itemCount = fixture.itemCount

            var start = clock.now
            let cold = try await runPass(fixture, from: Enumerator.syncAnchor(at: Date(), storeIdentity: fixture.dbManager.storeIdentity))
            coldDurations.append(clock.now - start)
            coldRequests.append(fixture.recorder.count)
            coldUpdates.append(cold.changedItems.count)

            fixture.recorder.reset()
            start = clock.now
            let idle = try await runPass(fixture, from: XCTUnwrap(cold.finishes.last?.anchor))
            idleDurations.append(clock.now - start)
            idleRequests.append(fixture.recorder.count)
            idleUpdates.append(idle.changedItems.count)
            // A file is read only through its parent's listing, so an unchanged downloaded file is not delivered again, wherever it is.
            XCTAssertTrue(idle.deletedItemIdentifiers.isEmpty && idle.changedItems.isEmpty, "An idle pass must deliver nothing.")

            fixture.changedLeafFile.changeVersion(to: "v2")
            fixture.recorder.reset()
            start = clock.now
            let changed = try await runPass(fixture, from: XCTUnwrap(idle.finishes.last?.anchor))
            changedDurations.append(clock.now - start)
            changedRequests.append(fixture.recorder.count)
            changedUpdates.append(changed.changedItems.count)

            XCTAssertTrue(
                changed.changedItems.contains {
                    $0.itemIdentifier.rawValue == fixture.changedLeafFile.identifier && $0.itemVersion?.contentVersion == Data("v2".utf8)
                },
                "The changed leaf file must be reported in its new version."
            )
        }

        for requests in [coldRequests, idleRequests, changedRequests] {
            XCTAssertEqual(Set(requests).count, 1, "Every iteration of a pass must send the same number of requests, sent \(requests).")
        }

        XCTAssertEqual(Set(idleRequests), [1], "An idle domain costs one request, the root listing.")
        XCTAssertEqual(Set(changedRequests), [4], "One changed leaf file costs the listings of the root and the three directories on its path.")

        BenchmarkReport.print("WorkingSetScanColdPass", items: itemCount, durations: coldDurations, requests: coldRequests, updates: coldUpdates)
        BenchmarkReport.print("WorkingSetScanIdlePass", items: itemCount, durations: idleDurations, requests: idleRequests, updates: idleUpdates)
        BenchmarkReport.print("WorkingSetScanOneChangedLeaf", items: itemCount, durations: changedDurations, requests: changedRequests, updates: changedUpdates)
    }

    ///
    /// The passes after the system itself enumerated every visited directory, as Finder does on a tree walk.
    ///
    /// Each enumeration reconciles its directory when nothing below it is pending, so the first pass lists the root, the ancestors of the downloaded files, and the directories the system never listed but which hold a downloaded file; the pass after that lists the root alone. One iteration: the walk dominates and its cost is reported too.
    ///
    func testBenchmarkWorkingSetScanAfterSystemWalk() async throws {
        let fixture = makeFixture()
        let clock = ContinuousClock()

        var start = clock.now
        for directory in fixture.visitedDirectories {
            let enumerator = try Enumerator(
                enumeratedItemIdentifier: NSFileProviderItemIdentifier(directory.identifier),
                account: Self.account,
                remoteInterface: fixture.remoteInterface,
                dbManager: fixture.dbManager,
                log: FileProviderLogMock()
            )
            try await MockEnumerationObserver(enumerator: enumerator).enumerateItems()
        }
        let walkDuration = clock.now - start

        fixture.recorder.reset()
        start = clock.now
        let first = try await runPass(fixture, from: Enumerator.syncAnchor(at: Date(), storeIdentity: fixture.dbManager.storeIdentity))
        let firstDuration = clock.now - start
        let firstRequests = fixture.recorder.count

        fixture.recorder.reset()
        start = clock.now
        _ = try await runPass(fixture, from: XCTUnwrap(first.finishes.last?.anchor))
        let idleDuration = clock.now - start
        let idleRequests = fixture.recorder.count

        // Every level-1 and level-2 directory had a downloaded file pending below it when the system listed it, so only the leaves were reconciled by the walk.
        let ancestorsOfDownloads = Self.branchingFactor + Self.branchingFactor * Self.branchingFactor
        XCTAssertEqual(firstRequests, 1 + ancestorsOfDownloads + Self.unvisitedDirectoryCount, "The root, the ancestors of the downloads, and the directories holding a download which the system never listed.")
        XCTAssertEqual(idleRequests, 1, "Everything the system or the scan listed is reconciled.")

        BenchmarkReport.print("SystemWalkOfVisitedDirectories", items: fixture.visitedDirectories.count, durations: [walkDuration], requests: [fixture.visitedDirectories.count])
        BenchmarkReport.print("WorkingSetScanFirstPassAfterSystemWalk", items: fixture.itemCount, durations: [firstDuration], requests: [firstRequests])
        BenchmarkReport.print("WorkingSetScanIdlePassAfterSystemWalk", items: fixture.itemCount, durations: [idleDuration], requests: [idleRequests])
    }

    ///
    /// The cold pass with a round trip charged for every listing, which is what a pass against a real server spends.
    ///
    /// The mock otherwise answers in process, so the benchmarks above measure local work and cannot see how much
    /// of a pass is spent waiting. Here each listing costs ``listingLatency``, so a pass which reads one directory
    /// at a time cannot finish before `requests * listingLatency`, and what reading siblings together saves is the
    /// difference. The effective concurrency reported below is that round-trip cost over the measured time; one
    /// means every listing waited for the one before it.
    ///
    func testBenchmarkWorkingSetScanColdPassWithLatency() async throws {
        var durations: [Duration] = []
        var requests = 0
        var itemCount = 0
        let clock = ContinuousClock()

        for _ in 0 ..< Self.iterationCount {
            let fixture = makeFixture()
            itemCount = fixture.itemCount
            fixture.remoteInterface.enumerateLatencyBySuffix = ["": Self.listingLatency]

            let start = clock.now
            _ = try await runPass(fixture, from: Enumerator.syncAnchor(at: Date(), storeIdentity: fixture.dbManager.storeIdentity))
            durations.append(clock.now - start)
            requests = fixture.recorder.count
        }

        let seconds = durations.map(\.fpSeconds).sorted()
        let median = seconds[seconds.count / 2]
        let roundTripCost = Double(requests) * Self.listingLatency.fpSeconds
        let effectiveConcurrency = median > 0 ? roundTripCost / median : 0

        XCTAssertLessThan(
            median, roundTripCost,
            "A pass which reads one directory at a time cannot finish before its round trips have: \(requests) listings at \(Self.listingLatency)."
        )

        BenchmarkReport.print("WorkingSetScanColdPassWithLatency", items: itemCount, durations: durations, requests: [requests])
        print(String(
            format: "PERF-BENCH WorkingSetScanColdPassRoundTrips requests=%d latency_ms=%.0f round_trip_s=%.2f median_s=%.2f effective_concurrency=%.2f",
            requests, Self.listingLatency.fpSeconds * 1000, roundTripCost, median, effectiveConcurrency
        ))
    }
}
