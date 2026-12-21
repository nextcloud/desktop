//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import os
import Testing
import TestInterface

///
/// Follow-up pages of a folder enumeration requested with the token the server issued for the first page, which it can answer from the result set it cached then.
///
/// Every test has its own database and a mock server of a release which caches its pages intact, with pagination on and three entries per page: the folder, `f0` and `f1` on the first, `f2` to `f4` on the second. An earlier listing stored the folder and its children.
///
@Suite("Pagination token reuse")
struct PaginationTokenReuseTests {
    enum OriginalChange: CaseIterable {
        case deleted
        case renamed
        case moved
    }

    /// An account of its own, so the capabilities which other tests cached for their account do not decide how this one paginates.
    let account = Account(user: "testUser-\(UUID().uuidString)", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd")
    let manager: FilesDatabaseManager
    let rootItem: MockRemoteItem
    let remoteInterface: MockRemoteInterface
    let folder: MockRemoteItem
    let old = Date(timeIntervalSinceNow: -600)
    static let pageSize = 3

    init() {
        manager = DatabaseTestSuites.makeManager(account: account)
        rootItem = MockRemoteItem.rootItem(account: account)
        remoteInterface = MockRemoteInterface(account: account, rootItem: rootItem, pagination: true)
        folder = MockRemoteItem(
            identifier: "folder", versionIdentifier: "folder-v1", name: "folder", remotePath: rootItem.remotePath + "/folder", directory: true,
            account: account.ncKitAccount, username: account.username, userId: account.id, serverUrl: account.serverUrl
        )
        rootItem.addChild(folder)
        for index in 0 ..< 7 {
            let file = MockRemoteItem(
                identifier: "f\(index)", name: "f\(index).txt", remotePath: folder.remotePath + "/f\(index).txt", data: Data([UInt8(index)]),
                account: account.ncKitAccount, username: account.username, userId: account.id, serverUrl: account.serverUrl
            )
            folder.addChild(file)
        }
        for item in [folder] + folder.children {
            var row = item.toItemMetadata(account: account)
            row.uploaded = true
            row.syncTime = old
            manager.addItemMetadata(row)
        }
        serve(release: "33.0.0")
    }

    /// Report the given `major.minor.micro` release in the mock's capabilities.
    private func serve(release: String) {
        for (key, value) in zip(["major", "minor", "micro"], release.split(separator: ".")) {
            remoteInterface.capabilities = remoteInterface.capabilities.replacingOccurrences(
                of: "\"\(key)\": [0-9]+", with: "\"\(key)\": \(value)", options: .regularExpression
            )
        }
    }

    private func makeObserver(
        remote: MockRemoteInterface? = nil,
        notifier: ChangeNotificationInterface? = nil,
        pageSize: Int = Self.pageSize
    ) throws -> MockEnumerationObserver {
        try MockEnumerationObserver(enumerator: Enumerator(
            enumeratedItemIdentifier: NSFileProviderItemIdentifier(folder.identifier),
            account: account,
            remoteInterface: remote ?? remoteInterface,
            dbManager: manager,
            pageSize: pageSize,
            changeNotificationInterface: notifier,
            log: FileProviderLogMock()
        ))
    }

    private func scanFolder() async {
        let scan = await Enumerator.readServerUrl(
            folder.remotePath,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: manager,
            recordVisit: false,
            log: FileProviderLogMock()
        )
        #expect(scan.error == nil)
    }

    /// Store a server change through a working-set scan before requesting the remaining pages.
    private func enumerate(
        replaceTokenOnSecondPage: Bool = false,
        pageSize: Int = Self.pageSize,
        changingTheServer change: () -> Void
    ) async throws -> MockEnumerationObserver {
        remoteInterface.servesFollowUpPagesFromTheFirstListing = true
        let observer = try makeObserver(pageSize: pageSize)
        try await observer.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
        if replaceTokenOnSecondPage {
            remoteInterface.omitsTokenOnFollowUpPages = false
            try await observer.enumerateItemsPage(page: #require(observer.page))
            remoteInterface.omitsTokenOnFollowUpPages = true
        }

        change()
        await scanFolder()

        while let page = observer.page {
            try await observer.enumerateItemsPage(page: page)
        }
        return observer
    }

    @Test func aCachedPageKeepsARenameStoredSinceTheListingStarted() async throws {
        let item = try #require(folder.children.first { $0.identifier == "f3" })

        let observer = try await enumerate { item.move(to: folder, renamingTo: "renamed.txt") }

        #expect(manager.itemMetadata(ocId: "f3")?.fileName == "renamed.txt", "The cached page still lists the name f3 had when the first page was requested.")
        let reported = observer.items.filter { $0.itemIdentifier.rawValue == "f3" }
        #expect(reported.map(\.filename) == ["renamed.txt"])
        #expect(observer.items.count == 7, "Every other child is listed as the cache holds it.")
    }

    // With three entries per page f5 is on page three. With two it is on page four.
    @Test(arguments: [3, 2])
    func aRenameSurvivesPaginationTokenExpiry(pageSize: Int) async throws {
        let item = try #require(folder.children.first { $0.identifier == "f5" })

        let observer = try await enumerate(replaceTokenOnSecondPage: true, pageSize: pageSize) {
            item.move(to: folder, renamingTo: "renamed.txt")
        }

        let tokens = remoteInterface.paginatedReadTokens
        try #require(tokens.count >= 3)
        let replacement = try #require(tokens[2])
        #expect(replacement != tokens[1])
        #expect(tokens.dropFirst(2).allSatisfy { $0 == replacement })
        #expect(manager.itemMetadata(ocId: "f5")?.fileName == "renamed.txt")
        let reported = observer.items.filter { $0.itemIdentifier.rawValue == "f5" }
        #expect(reported.map(\.filename) == ["renamed.txt"])
    }

    @Test func aReplacementPagePicksUpAnEditMadeAfterThePreviousScan() async throws {
        let item = try #require(folder.children.first { $0.identifier == "f3" })
        remoteInterface.servesFollowUpPagesFromTheFirstListing = true
        let observer = try makeObserver()
        try await observer.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)

        item.changeVersion(to: "scanned")
        await scanFolder()
        #expect(manager.itemMetadata(ocId: "f3")?.etag == "scanned")

        item.changeVersion(to: "edited")
        remoteInterface.omitsTokenOnFollowUpPages = false
        try await observer.enumerateItemsPage(page: #require(observer.page))

        #expect(manager.itemMetadata(ocId: "f3")?.etag == "edited")
        let reported = observer.items.filter { $0.itemIdentifier.rawValue == "f3" }
        #expect(reported.map { $0.itemVersion?.contentVersion } == [Data("edited".utf8)])
    }

    @Test func aReplacementPagePreservesNewerPermissionsWithTheSameETag() async throws {
        let stored = try #require(manager.itemMetadata(ocId: "f3"))
        try #require(stored.permissions != "R")
        remoteInterface.servesFollowUpPagesFromTheFirstListing = true
        let observer = try makeObserver()
        try await observer.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
        remoteInterface.omitsTokenOnFollowUpPages = false
        remoteInterface.enumerateCallHandler = { path, depth, _, _, _, _, _, _ in
            guard depth == .target, path == folder.remotePath else { return }
            var updated = stored
            updated.permissions = "R"
            updated.syncTime = Date()
            manager.addItemMetadata(updated)
            #expect(manager.itemMetadata(ocId: "f3")?.permissions == "R")
        }
        try await observer.enumerateItemsPage(page: #require(observer.page))
        remoteInterface.enumerateCallHandler = nil
        let result = try #require(manager.itemMetadata(ocId: "f3"))
        #expect(result.etag == stored.etag)
        #expect(result.permissions == "R")
    }

    @Test(arguments: [false, true])
    func aCachedPageKeepsOnlyUploadsNewerThanTheRetry(uploadDuringRetry: Bool) async throws {
        let item = try #require(folder.children.first { $0.identifier == "f5" })
        remoteInterface.servesFollowUpPagesFromTheFirstListing = true
        let observer = try makeObserver()
        try await observer.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)

        let stored = try #require(manager.itemMetadata(ocId: "f5"))
        let upload = try #require(try manager.beginContentUpload(ocId: stored.ocId, destinationURL: stored.remotePath(), baseVersion: Data(stored.etag.utf8)))
        remoteInterface.failingTokenReads = 1
        remoteInterface.enumerateCallHandler = { _, _, _, _, _, _, options, _ in
            let isRetry = options.paginateToken == nil
            guard options.paginate, isRetry == uploadDuringRetry else { return }
            #expect(manager.recordSuccessfulUpload(upload, uploadedOcId: upload.ocId, etag: "uploaded", modificationDate: upload.date, size: upload.size) != nil)
            if !uploadDuringRetry {
                item.changeVersion(to: "edited")
            }
        }
        try await observer.enumerateItemsPage(page: #require(observer.page))
        remoteInterface.enumerateCallHandler = nil
        try await observer.enumerateItemsPage(page: #require(observer.page))

        let expectedVersion = uploadDuringRetry ? "uploaded" : "edited"
        #expect(remoteInterface.paginatedReadTokens.map { $0 != nil } == [false, true, false, true])
        #expect(manager.itemMetadata(ocId: "f5")?.etag == expectedVersion)
        let reported = observer.items.filter { $0.itemIdentifier.rawValue == "f5" }
        #expect(reported.map { $0.itemVersion?.contentVersion } == [Data(expectedVersion.utf8)])
    }

    @Test func aCachedPageKeepsADeletionStoredSinceTheListingStarted() async throws {
        let item = try #require(folder.children.first { $0.identifier == "f3" })

        let observer = try await enumerate { folder.removeChild(item) }

        #expect(manager.itemMetadata(ocId: "f3")?.deleted == true, "The cached page still lists f3.")
        #expect(!observer.items.contains { $0.itemIdentifier.rawValue == "f3" })
        #expect(observer.items.count == 6)
    }

    @Test(arguments: OriginalChange.allCases, [false, true])
    func aFailedDownloadAllowsFreshNameReconciliation(originalChange: OriginalChange, paginated: Bool) async throws {
        let original = try #require(folder.children.last)
        var failed = original.toItemMetadata(account: account)
        failed.status = Status.downloadError.rawValue
        failed.keepDownloaded = true
        manager.addItemMetadata(failed)

        let replacement = MockRemoteItem(
            identifier: "replacement",
            name: original.name,
            remotePath: original.remotePath,
            account: account.ncKitAccount,
            username: account.username,
            userId: account.id,
            serverUrl: account.serverUrl
        )
        switch originalChange {
            case .deleted:
                folder.removeChild(original)
            case .renamed:
                original.move(to: folder, renamingTo: "renamed.txt")
            case .moved:
                original.move(to: rootItem, renamingTo: "moved.txt")
        }
        replacement.parent = folder
        folder.children.insert(replacement, at: 0)
        let unrelated = try #require(folder.children.first { $0.identifier == "f0" })
        unrelated.versionIdentifier = "unrelated-change"
        remoteInterface.servesFollowUpPagesFromTheFirstListing = true
        var visitedFolder = folder.toItemMetadata(account: account)
        visitedFolder.visitedDirectory = true
        manager.addItemMetadata(visitedFolder)
        manager.recordScannedRemoteStates(
            [folder.identifier: FilesDatabaseManager.scanRemoteState(of: visitedFolder)],
            forgetting: []
        )

        let remote = paginated ? remoteInterface : MockRemoteInterface(account: account, rootItem: rootItem)
        let notified = OSAllocatedUnfairLock(initialState: false)
        let notifier = MockChangeNotificationInterface { notified.withLock { $0 = true } }
        let observer = try makeObserver(remote: remote, notifier: notifier)
        try await observer.enumerateItems()

        #expect(manager.itemMetadata(ocId: unrelated.identifier)?.etag == unrelated.versionIdentifier)
        if paginated {
            #expect(notified.withLock { $0 })
            #expect(!observer.items.contains { $0.itemIdentifier.rawValue == replacement.identifier })
            let listedOriginalNames = observer.items.filter { $0.itemIdentifier.rawValue == original.identifier }.map(\.filename)
            #expect(listedOriginalNames == [replacement.name])
            #expect(manager.itemMetadata(ocId: replacement.identifier) == nil)
            #expect(manager.itemMetadata(ocId: original.identifier) == failed)

            let workingSet = try Enumerator(
                enumeratedItemIdentifier: .workingSet,
                account: account,
                remoteInterface: remote,
                dbManager: manager,
                log: FileProviderLogMock()
            )
            let changes = await workingSet.scanMaterialisedItemsForRemoteChanges()
            #expect(changes.updated.contains { $0.ocId == replacement.identifier })
        }

        #expect(manager.itemMetadata(ocId: replacement.identifier)?.fileName == replacement.name)
        if originalChange == .moved, !paginated {
            #expect(manager.itemMetadata(ocId: original.identifier)?.deleted == true)
            let destination = await Enumerator.readServerUrl(
                rootItem.remotePath,
                account: account,
                remoteInterface: remote,
                dbManager: manager,
                recordVisit: false,
                log: FileProviderLogMock()
            )
            #expect(destination.error == nil)
        }
        let previous = try #require(manager.itemMetadata(ocId: original.identifier))
        #expect(previous.deleted == (originalChange == .deleted))
        if originalChange != .deleted {
            #expect(previous.fileName == original.name)
            #expect(previous.remotePath() == original.remotePath)
            #expect(previous.keepDownloaded)
        }
    }

    @Test(arguments: [false, true])
    func aCompleteListingCannotReplaceAnActiveOrNewerFailedDownload(active: Bool) throws {
        let original = try #require(folder.children.first)
        let readStartedAt = Date()
        var local = original.toItemMetadata(account: account)
        local.syncTime = active ? old : readStartedAt.addingTimeInterval(1)
        local.status = active ? Status.downloading.rawValue : Status.downloadError.rawValue
        manager.addItemMetadata(local)
        var replacement = local
        replacement.ocId = "replacement"
        replacement.status = Status.normal.rawValue

        #expect(throws: NKError.staleRemoteRead) {
            try manager.reconcileDepth1Read(
                account: account.ncKitAccount,
                serverUrl: folder.remotePath,
                updatedMetadatas: [folder.toItemMetadata(account: account), replacement],
                keepExistingDownloadState: true,
                preserveDeletedTarget: false,
                recordVisit: false,
                listedWithoutStoredRow: [],
                storedAtListingStart: nil,
                readStartedAt: readStartedAt
            )
        }
        #expect(manager.itemMetadata(ocId: original.identifier) == local)
        #expect(manager.itemMetadata(ocId: replacement.ocId) == nil)
    }

    @Test(arguments: [("31.0.10", false), ("31.0.11", true), ("32.0.1", false), ("32.0.2", true), ("33.0.0", true)])
    func followUpPagesCarryTheTokenFromTheReleasesWhichCacheFoldersIntact(release: String, reusesToken: Bool) async throws {
        serve(release: release)
        let observer = try makeObserver()

        try await observer.enumerateItems()

        #expect(observer.items.count == 7)
        #expect(remoteInterface.paginatedReadTokens.map { $0 != nil } == [false, reusesToken, reusesToken], "The folder and seven files at three per page.")
    }

    @Test func aPageTheServerFailsToServeFromItsCacheIsListedAfresh() async throws {
        remoteInterface.failingTokenReads = 1
        let observer = try makeObserver()

        try await observer.enumerateItems()

        #expect(observer.items.count == 7)
        #expect(remoteInterface.paginatedReadTokens.map { $0 != nil } == [false, true, false, true], "The second page is requested once more, without the token.")
    }

    @Test func aPageWhichFailsAgainWithoutTheTokenEndsTheListingWithTheError() async throws {
        let observer = try makeObserver()
        try await observer.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
        let secondPage = try #require(observer.page)
        remoteInterface.enumerateErrorBySuffix[folder.name] = NKError(statusCode: 500, fallbackDescription: "Internal Server Error")

        let error = await #expect(throws: NSFileProviderError.self) {
            try await observer.enumerateItemsPage(page: secondPage)
        }

        #expect(error?.code == .serverUnreachable)
        #expect(remoteInterface.paginatedReadTokens.map { $0 != nil } == [false, true, false], "The page is requested once more, and only once.")
    }
}
