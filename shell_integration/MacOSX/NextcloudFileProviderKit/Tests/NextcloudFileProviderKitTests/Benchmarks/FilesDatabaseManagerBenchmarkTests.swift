//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import TestInterface
import XCTest

///
/// Timing benchmarks for the metadata database, run only when `NCFPK_BENCHMARKS=1` is set.
///
/// Fixture setup is excluded from the measurements. The lock benchmark reuses a warm file-backed database for each sample size.
///
final class FilesDatabaseManagerBenchmarkTests: NextcloudFileProviderKitTestCase {
    static let account = Account(
        user: "benchUser", id: "benchUserId", serverUrl: "https://bench.nc.com", password: "abcd"
    )

    static let environmentKey = "NCFPK_BENCHMARKS"
    static let iterationCount = 5
    static let flatFolderChildCount = 7000
    static let paginatedFolderChildCount = 2000
    static let workingSetRowCount = 20000
    static let workingSetChangedRowCount = 500
    static let treeDirectoryCount = 1000
    static let treeChildCount = 100

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment[Self.environmentKey] == "1",
            "Benchmarks run only with \(Self.environmentKey)=1."
        )
    }

    private func makeManager() -> FilesDatabaseManager {
        try! FilesDatabaseManager(
            account: Self.account,
            databaseDirectory: makeDatabaseDirectory(),
            fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("benchmark"),
            log: FileProviderLogMock()
        )
    }

    private func makeFile(index: Int, parentUrl: String, etag: String) -> SendableItemMetadata {
        var metadata = SendableItemMetadata(ocId: "file-\(index)", fileName: "file-\(index).txt", account: Self.account)
        metadata.serverUrl = parentUrl
        metadata.etag = etag
        metadata.fileId = String(index)
        metadata.uploaded = true
        metadata.size = Int64(index)
        return metadata
    }

    private func makeDirectory(ocId: String, fileName: String, parentUrl: String, etag: String) -> SendableItemMetadata {
        var metadata = SendableItemMetadata(ocId: ocId, fileName: fileName, account: Self.account)
        metadata.directory = true
        metadata.serverUrl = parentUrl
        metadata.etag = etag
        metadata.uploaded = true
        return metadata
    }

    private var measureOptions: XCTMeasureOptions {
        let options = XCTMeasureOptions()
        options.iterationCount = Self.iterationCount
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        return options
    }

    ///
    /// The flat-folder shape that made depth-1 writes quadratic before: one cold pass creating every child, then one warm pass where every etag changed.
    ///
    func testBenchmarkDepth1BatchWriteFlatFolder() {
        let folderUrl = Self.account.davFilesUrl + "/Bench"
        let folder = makeDirectory(ocId: "bench-folder", fileName: "Bench", parentUrl: Self.account.davFilesUrl, etag: "folder-v1")
        var durations: [Duration] = []

        measure(metrics: [XCTClockMetric(), XCTMemoryMetric()], options: measureOptions) {
            let manager = makeManager()
            let cold = [folder] + (0 ..< Self.flatFolderChildCount).map { makeFile(index: $0, parentUrl: folderUrl, etag: "v1") }
            var warmFolder = folder
            warmFolder.etag = "folder-v2"
            let warm = [warmFolder] + (0 ..< Self.flatFolderChildCount).map { makeFile(index: $0, parentUrl: folderUrl, etag: "v2") }

            let clock = ContinuousClock()
            startMeasuring()
            let start = clock.now
            let coldChangeSet = try? manager.reconcileDepth1Read(account: Self.account.ncKitAccount, serverUrl: folderUrl, updatedMetadatas: cold, keepExistingDownloadState: true, preserveDeletedTarget: false, recordVisit: true, listedWithoutStoredRow: [], storedAtListingStart: nil, readStartedAt: Date()).changes
            let warmChangeSet = try? manager.reconcileDepth1Read(account: Self.account.ncKitAccount, serverUrl: folderUrl, updatedMetadatas: warm, keepExistingDownloadState: true, preserveDeletedTarget: false, recordVisit: true, listedWithoutStoredRow: [], storedAtListingStart: nil, readStartedAt: Date()).changes
            durations.append(clock.now - start)
            stopMeasuring()

            XCTAssertEqual(coldChangeSet?.created.count, Self.flatFolderChildCount + 1)
            XCTAssertEqual(warmChangeSet?.updated.count, Self.flatFolderChildCount + 1)
        }

        BenchmarkReport.print("Depth1BatchWriteFlatFolder", items: 2 * (Self.flatFolderChildCount + 1), durations: durations)
    }

    ///
    /// Measure persistence of a paginated folder listing on a cold database, followed by an unchanged warm pass.
    /// The target directory shares the first response page with the first children. The inputs are already converted to metadata.
    ///
    func testBenchmarkPersistPaginatedMetadata() {
        let folderUrl = Self.account.davFilesUrl + "/Bench"
        var target = makeDirectory(ocId: "bench-folder", fileName: "Bench", parentUrl: Self.account.davFilesUrl, etag: "folder-v1")
        target.visitedDirectory = true
        let rows = [target] + (0 ..< Self.paginatedFolderChildCount).map { makeFile(index: $0, parentUrl: folderUrl, etag: "v1") }
        let pageSize = Enumerator.defaultBatchSize
        let pages = stride(from: 0, to: rows.count, by: pageSize).map { offset in
            let end = min(offset + pageSize, rows.count)
            return (target: offset == 0 ? target : nil, children: Array(rows[max(1, offset) ..< end]))
        }
        let expectedPageIds = pages.map { $0.children.map(\.ocId) }
        let expectedEtags = Dictionary(uniqueKeysWithValues: rows.map { ($0.ocId, $0.etag) })
        var durations: [Duration] = []

        measure(metrics: [XCTClockMetric(), XCTMemoryMetric()], options: measureOptions) {
            let manager = makeManager()

            let clock = ContinuousClock()
            startMeasuring()
            let start = clock.now
            let cold = pages.map { manager.persistPaginatedMetadata(target: $0.target, children: $0.children) }
            let warm = pages.map { manager.persistPaginatedMetadata(target: $0.target, children: $0.children) }
            durations.append(clock.now - start)
            stopMeasuring()

            XCTAssertEqual(cold.compactMap { $0?.map(\.ocId) }, expectedPageIds)
            XCTAssertEqual(warm.compactMap { $0?.map(\.ocId) }, expectedPageIds)
            let stored = manager.itemMetadatas(account: Self.account.ncKitAccount)
            XCTAssertEqual(stored.count, rows.count)
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: stored.map { ($0.ocId, $0.etag) }), expectedEtags)
            XCTAssertEqual(stored.first { $0.ocId == target.ocId }?.visitedDirectory, true)
        }

        BenchmarkReport.print("PersistPaginatedMetadataColdAndWarm", items: 2 * rows.count, durations: durations)
    }

    /// Compare the same lock and unlock requests while only the number of unrelated rows grows.
    func testBenchmarkLockLookupScaling() throws {
        let smallRowCount = 2000
        let largeRowCount = 20000
        let pairsPerSample = 100
        let folderUrl = Self.account.davFilesUrl + "/Documents"
        let files = (0 ..< largeRowCount).map {
            makeFile(index: $0, parentUrl: folderUrl + "/Folder-\($0 / Self.treeChildCount)", etag: "v1")
        }
        let targetStride = smallRowCount / pairsPerSample
        let targets = (0 ..< pairsPerSample).map { files[$0 * targetStride] }
        let lock = NKLock(owner: "alice", ownerEditor: "text", ownerType: .app, ownerDisplayName: "Alice", time: Date(), timeOut: nil, token: "token")

        func medianDuration(in manager: FilesDatabaseManager, rowCount: Int, hit: Bool) throws -> Duration {
            let locations = targets.map { ($0.serverUrl, hit ? $0.fileName : "missing-" + $0.fileName) }
            var durations: [Duration] = []
            for iteration in 0 ... Self.iterationCount {
                var applied = 0
                var cleared = 0
                let duration = try ContinuousClock().measure {
                    for (parent, name) in locations {
                        if try manager.applyLock(lock, rawServerUrl: parent, rawFileName: name) {
                            applied += 1
                        }
                        if try manager.clearLock(rawServerUrl: parent, rawFileName: name) {
                            cleared += 1
                        }
                    }
                }
                XCTAssertEqual(applied, hit ? locations.count : 0)
                XCTAssertEqual(cleared, hit ? locations.count : 0)
                if iteration > 0 {
                    durations.append(duration)
                }
            }
            let name = hit ? "LockHitPairs" : "LockMissPairs"
            BenchmarkReport.print("\(name)-\(rowCount)", items: locations.count, durations: durations)
            return durations.sorted()[durations.count / 2]
        }

        func medians(rowCount: Int) throws -> (hit: Duration, miss: Duration) {
            let manager = makeManager()
            let rows = Array(files.prefix(rowCount))
            XCTAssertEqual(manager.persistPaginatedMetadata(target: nil, children: rows)?.count, rowCount)
            let hit = try medianDuration(in: manager, rowCount: rowCount, hit: true)
            let miss = try medianDuration(in: manager, rowCount: rowCount, hit: false)
            return (hit, miss)
        }

        let small = try medians(rowCount: smallRowCount)
        let large = try medians(rowCount: largeRowCount)
        // Allow for variation in durable writes while detecting a full scan as the table grows tenfold.
        let maximumGrowth = 3
        XCTAssertLessThan(large.hit, small.hit * maximumGrowth)
        XCTAssertLessThan(large.miss, small.miss * maximumGrowth)
    }

    ///
    /// The push-notification lookup: many file identifiers, none of which belong to this domain, against a large table.
    ///
    func testBenchmarkContainsAnyItemMetadata() {
        let folderUrl = Self.account.davFilesUrl + "/Bench"
        let absentIds = Set((1_000_000 ..< 1_005_000).map(String.init))
        var durations: [Duration] = []

        measure(metrics: [XCTClockMetric()], options: measureOptions) {
            let manager = makeManager()
            for index in 0 ..< Self.workingSetRowCount {
                manager.addItemMetadata(makeFile(index: index, parentUrl: folderUrl, etag: "v1"))
            }

            let clock = ContinuousClock()
            startMeasuring()
            let start = clock.now
            let found = manager.containsAnyItemMetadata(fileIds: absentIds)
            durations.append(clock.now - start)
            stopMeasuring()

            XCTAssertFalse(found)
        }

        BenchmarkReport.print("ContainsAnyItemMetadata", items: absentIds.count, durations: durations)
    }

    ///
    /// Writes which carry local-only state and are therefore committed with full synchronization.
    ///
    func testBenchmarkDurableLocalStateWrites() {
        var durations: [Duration] = []

        measure(metrics: [XCTClockMetric()], options: measureOptions) {
            let manager = makeManager()
            let rows = (0 ..< 500).map { makeFile(index: $0, parentUrl: Self.account.davFilesUrl, etag: "v1") }
            for row in rows {
                manager.addItemMetadata(row)
            }

            let clock = ContinuousClock()
            startMeasuring()
            let start = clock.now
            for row in rows {
                _ = try? manager.set(keepDownloaded: true, for: row)
                manager.deleteItemMetadata(ocId: row.ocId)
            }
            durations.append(clock.now - start)
            stopMeasuring()

            XCTAssertEqual(manager.itemMetadata(ocId: "file-0")?.keepDownloaded, true)
        }

        BenchmarkReport.print("DurableLocalStateWrites", items: 1000, durations: durations)
    }

    ///
    /// The working-set scan over a large materialized set where only a few rows changed after the anchor.
    ///
    func testBenchmarkPendingWorkingSetChanges() {
        let folderUrl = Self.account.davFilesUrl + "/Bench"
        let anchor = Date()
        let before = anchor.addingTimeInterval(-3600)
        let after = anchor.addingTimeInterval(60)
        var durations: [Duration] = []

        measure(metrics: [XCTClockMetric(), XCTMemoryMetric()], options: measureOptions) {
            let manager = makeManager()
            for index in 0 ..< Self.workingSetRowCount {
                var row = makeFile(index: index, parentUrl: folderUrl, etag: "v1")
                row.downloaded = true
                row.syncTime = index < Self.workingSetChangedRowCount ? after : before
                manager.addItemMetadata(row)
            }

            let clock = ContinuousClock()
            startMeasuring()
            let start = clock.now
            let changes = manager.pendingWorkingSetChanges(since: anchor)!
            durations.append(clock.now - start)
            stopMeasuring()

            XCTAssertEqual(changes.updated.count, Self.workingSetChangedRowCount)
            XCTAssertEqual(changes.deleted.count, 0)
        }

        BenchmarkReport.print("PendingWorkingSetChanges", items: Self.workingSetRowCount, durations: durations)
    }

    ///
    /// The shape a folder walk leaves behind: many visited directories, each with children the folder pages just handed to the system.
    ///
    /// Reports the derivation before any page was marked as reported (every child is a working-set change), after every page was marked (nothing is), and the cost of marking one page.
    ///
    func testBenchmarkPendingWorkingSetChangesAfterAFolderWalk() {
        let anchor = Date().addingTimeInterval(-3600)
        var unreportedDurations: [Duration] = []
        var reportedDurations: [Duration] = []
        var markDurations: [Duration] = []

        measure(metrics: [XCTClockMetric(), XCTMemoryMetric()], options: measureOptions) {
            let manager = makeManager()
            var pages: [[SendableItemMetadata]] = []
            for directoryIndex in 0 ..< Self.treeDirectoryCount {
                let directoryUrl = Self.account.davFilesUrl + "/Dir-\(directoryIndex)"
                let directory = makeDirectory(ocId: "dir-\(directoryIndex)", fileName: "Dir-\(directoryIndex)", parentUrl: Self.account.davFilesUrl, etag: "v1")
                let children = (0 ..< Self.treeChildCount).map { makeFile(index: directoryIndex * Self.treeChildCount + $0, parentUrl: directoryUrl, etag: "v1") }
                let changes = try? manager.reconcileDepth1Read(account: Self.account.ncKitAccount, serverUrl: directoryUrl, updatedMetadatas: [directory] + children, keepExistingDownloadState: true, preserveDeletedTarget: false, recordVisit: true, listedWithoutStoredRow: [], storedAtListingStart: nil, readStartedAt: Date()).changes
                pages.append(changes?.created ?? [])
            }
            let itemCount = Self.treeDirectoryCount * (Self.treeChildCount + 1)
            XCTAssertEqual(pages.reduce(0) { $0 + $1.count }, itemCount)

            let clock = ContinuousClock()
            startMeasuring()
            var start = clock.now
            let unreported = manager.pendingWorkingSetChanges(since: anchor)!
            unreportedDurations.append(clock.now - start)

            start = clock.now
            manager.markReported(pages[0])
            markDurations.append(clock.now - start)
            for page in pages.dropFirst() {
                manager.markReported(page)
            }

            start = clock.now
            let reported = manager.pendingWorkingSetChanges(since: anchor)!
            reportedDurations.append(clock.now - start)
            stopMeasuring()

            XCTAssertEqual(unreported.updated.count, itemCount, "Before the pages are marked, every visited directory and every child is a working-set change.")
            XCTAssertEqual(reported.updated.count, 0, "After the pages are marked, nothing is.")
        }

        let itemCount = Self.treeDirectoryCount * (Self.treeChildCount + 1)
        BenchmarkReport.print("PendingWorkingSetChangesAfterFolderWalkUnreported", items: itemCount, durations: unreportedDurations)
        BenchmarkReport.print("PendingWorkingSetChangesAfterFolderWalkReported", items: itemCount, durations: reportedDurations)
        BenchmarkReport.print("MarkReportedPage", items: Self.treeChildCount + 1, durations: markDurations)
    }
}
