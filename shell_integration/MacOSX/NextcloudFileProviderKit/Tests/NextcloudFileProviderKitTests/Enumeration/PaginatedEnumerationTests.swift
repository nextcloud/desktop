//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing
import TestInterface

///
/// What a paginated folder enumeration (Nextcloud 31 and later) does to stored children the server no longer returns.
///
/// Every test has its own database and mock server with pagination on and three files per page.
///
@Suite("Paginated enumeration")
struct PaginatedEnumerationTests {
    let account = DatabaseTestSuites.isolatedAccount()
    let notificationCenter = NotificationCenter()
    let manager: FilesDatabaseManager
    let rootItem: MockRemoteItem
    let remoteInterface: MockRemoteInterface
    let folder: MockRemoteItem
    let old = Date(timeIntervalSinceNow: -600)
    static let pageSize = 3

    init() {
        manager = DatabaseTestSuites.makeManager(account: account, notificationCenter: notificationCenter)
        rootItem = MockRemoteItem.rootItem(account: account)
        remoteInterface = MockRemoteInterface(account: account, rootItem: rootItem, pagination: true)
        // The first 31 release which serves cached pages with their folders intact, so follow-up pages carry the token.
        remoteInterface.capabilities = remoteInterface.capabilities.replacingOccurrences(of: ##""major": 28"##, with: ##""major": 31"##)
            .replacingOccurrences(of: ##""micro": 4"##, with: ##""micro": 11"##)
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
    }

    /// Store a row as the server once confirmed it, with a `syncTime` before any listing of this test.
    private func seed(_ metadata: SendableItemMetadata) {
        var row = metadata
        row.uploaded = true
        row.syncTime = old
        manager.addItemMetadata(row)
    }

    private func seedStaleChildren() -> (gone: SendableItemMetadata, goneDirectory: SendableItemMetadata, deep: SendableItemMetadata) {
        var folderRow = folder.toItemMetadata(account: account)
        folderRow.visitedDirectory = true
        seed(folderRow)
        var gone = DatabaseTestSuites.makeFile(ocId: "gone", fileName: "gone.txt", serverUrl: folder.remotePath, account: account)
        gone.downloaded = true
        seed(gone)
        var goneDirectory = DatabaseTestSuites.makeFile(ocId: "goneDir", fileName: "GoneDir", serverUrl: folder.remotePath, account: account)
        goneDirectory.directory = true
        goneDirectory.visitedDirectory = true
        seed(goneDirectory)
        var deep = DatabaseTestSuites.makeFile(ocId: "deep", fileName: "deep.txt", serverUrl: folder.remotePath + "/GoneDir", account: account)
        deep.downloaded = true
        seed(deep)
        return (gone, goneDirectory, deep)
    }

    private func makeEnumerator() throws -> Enumerator {
        try Enumerator(
            enumeratedItemIdentifier: NSFileProviderItemIdentifier(folder.identifier), account: account, remoteInterface: remoteInterface,
            dbManager: manager, pageSize: Self.pageSize, log: FileProviderLogMock()
        )
    }

    /// Store the deletions as one working-set delivery and report them, without acknowledging them yet.
    private func reportDeletions(_ deleted: [SendableItemMetadata]) throws -> Int {
        #expect(manager.createChangeDeliverySession(sessionId: "s", containerKey: "c", anchorKey: "a0", finalAnchorRawValue: Data(), updated: [], deleted: deleted, incomplete: false, hardRemoveDeleted: true))
        return try #require(manager.prepareChangeDeliveryBatch(sessionId: "s", maxItems: 10) { "a\($0)" }).endSequence
    }

    /// Put a folder on the server in `folder`. One with the name of a stored folder of another identifier makes the next listing park the stored one.
    private func addRemoteFolder(_ identifier: String, named name: String) {
        folder.addChild(MockRemoteItem(
            identifier: identifier, name: name, remotePath: folder.remotePath + "/" + name, directory: true,
            account: account.ncKitAccount, username: account.username, userId: account.id, serverUrl: account.serverUrl
        ))
    }

    @Test func theLastPageTombstonesTheChildrenNoPageReturned() async throws {
        _ = seedStaleChildren()
        let observer = try MockEnumerationObserver(enumerator: makeEnumerator())

        try await observer.enumerateItems()

        #expect(observer.items.count == 7)
        #expect(observer.observedPages.count == 3, "Seven files at three per page.")
        for ocId in ["gone", "goneDir"] {
            let row = try #require(manager.itemMetadata(ocId: ocId))
            #expect(row.deleted, "\(ocId) was in no page.")
            #expect(row.syncTime > old)
        }
        #expect(manager.itemMetadata(ocId: "deep")?.deleted == false, "A folder is tombstoned alone, so its contents can move with it should it turn up elsewhere.")
        for index in 0 ..< 7 {
            #expect(manager.itemMetadata(ocId: "f\(index)")?.deleted == false)
        }
        let pending = try #require(manager.pendingWorkingSetChanges(since: old))
        #expect(Set(pending.deleted.map(\.ocId)).isSuperset(of: ["gone", "goneDir"]), "The working set learns of the deletions by date.")
    }

    @Test func aDeletionIsListedAgainUntilItsDeliveryIsAcknowledged() async throws {
        _ = seedStaleChildren()
        try await MockEnumerationObserver(enumerator: makeEnumerator()).enumerateItems()
        let tombstone = try #require(manager.itemMetadata(ocId: "gone"))
        #expect(tombstone.deleted)

        // No batch carrying the deletion is stored, as when the extension stops right after the listing.
        try await MockEnumerationObserver(enumerator: makeEnumerator()).enumerateItems()

        let relisted = try #require(manager.itemMetadata(ocId: "gone"))
        #expect(relisted.deleted)
        #expect(relisted.syncTime > tombstone.syncTime, "The listing stamps the deletion again.")
        let pending = try #require(manager.pendingWorkingSetChanges(since: tombstone.syncTime))
        #expect(pending.deleted.map(\.ocId).contains("gone"), "A deletion no delivered batch acknowledged is reported again.")

        #expect(manager.createChangeDeliverySession(sessionId: "s", containerKey: "c", anchorKey: "a0", finalAnchorRawValue: Data(), updated: [], deleted: [relisted], incomplete: false, hardRemoveDeleted: true))
        let batch = try #require(manager.prepareChangeDeliveryBatch(sessionId: "s", maxItems: 10) { "a\($0)" })
        #expect(manager.acknowledgeChangeDeliveryBatch(sessionId: "s", endSequence: batch.endSequence))
        #expect(manager.itemMetadata(ocId: "gone") == nil)
        let acknowledgedAt = Date()

        try await MockEnumerationObserver(enumerator: makeEnumerator()).enumerateItems()

        let afterAcknowledgement = try #require(manager.pendingWorkingSetChanges(since: acknowledgedAt))
        #expect(!afterAcknowledgement.deleted.map(\.ocId).contains("gone"), "An acknowledged deletion is not reported again.")
        #expect(manager.itemMetadata(ocId: "gone") == nil)
    }

    @Test func anAcknowledgedFolderDeletionRemovesItsContents() async throws {
        _ = seedStaleChildren()
        try await MockEnumerationObserver(enumerator: makeEnumerator()).enumerateItems()
        #expect(manager.itemMetadata(ocId: "deep")?.deleted == false, "The folder was tombstoned alone.")
        let pending = try #require(manager.pendingWorkingSetChanges(since: old))
        #expect(!pending.deleted.map(\.ocId).contains("deep"))

        let endSequence = try reportDeletions(pending.deleted)
        #expect(manager.acknowledgeChangeDeliveryBatch(sessionId: "s", endSequence: endSequence))

        for ocId in ["goneDir", "deep"] {
            #expect(manager.itemMetadata(ocId: ocId) == nil, "The system removed \(ocId) with the folder.")
        }
        let workingSet = try MockEnumerationObserver(enumerator: Enumerator(
            enumeratedItemIdentifier: .workingSet, account: account, remoteInterface: remoteInterface, dbManager: manager, log: FileProviderLogMock()
        ))
        try await workingSet.enumerateItems()
        #expect(workingSet.items.map(\.itemIdentifier.rawValue).contains(folder.identifier), "No row is left without its parent, so the working set lists again.")
    }

    @Test(arguments: [false, true], [false, true])
    func aFailedEditKeepsItsParentInTheWorkingSet(paginated: Bool, serverVersionConflict: Bool) async throws {
        let rows = seedStaleChildren()
        var file = rows.deep
        file.etag = "original"
        seed(file)
        let upload = try #require(try manager.beginContentUpload(
            ocId: file.ocId,
            destinationURL: file.remotePath(),
            baseVersion: Data(file.etag.utf8)
        ))
        try #require(manager.recordUploadFailure(
            upload,
            errorDescription: "Upload failed",
            staleLockToken: nil,
            serverVersionConflict: serverVersionConflict,
            recovery: serverVersionConflict ? .conflict(needsRefresh: true) : nil
        ) != nil)

        if paginated {
            try await MockEnumerationObserver(enumerator: makeEnumerator()).enumerateItems()
        }
        let workingSet = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: manager,
            log: FileProviderLogMock()
        )
        let changes = MockChangeObserver(enumerator: workingSet)
        try await changes.enumerateChanges(from: Enumerator.syncAnchor(at: old, storeIdentity: manager.storeIdentity))
        #expect(changes.deletedItemIdentifiers.contains(.init(rows.gone.ocId)))
        #expect(!changes.deletedItemIdentifiers.contains(.init(rows.goneDirectory.ocId)))

        let next = try #require(changes.finishes.last?.anchor)
        try await MockChangeObserver(enumerator: workingSet).enumerateChanges(from: next)
        let listing = MockEnumerationObserver(enumerator: workingSet)
        try await listing.enumerateItems()
        let child = try #require(listing.items.first { $0.itemIdentifier.rawValue == file.ocId })
        #expect(child.parentItemIdentifier.rawValue == rows.goneDirectory.ocId)
    }

    @Test func aMissingFolderCanBeRemovedOnceItsUploadFinishes() async throws {
        let rows = seedStaleChildren()
        var upload = rows.deep
        upload.status = Status.uploading.rawValue
        seed(upload)
        try await MockEnumerationObserver(enumerator: makeEnumerator()).enumerateItems()
        #expect(manager.itemMetadata(ocId: rows.goneDirectory.ocId)?.deleted == false)
        #expect(manager.itemMetadata(ocId: upload.ocId)?.hasPendingUpload == true)

        upload.status = Status.normal.rawValue
        seed(upload)
        try await MockEnumerationObserver(enumerator: makeEnumerator()).enumerateItems()
        let pending = try #require(manager.pendingWorkingSetChanges(since: old))
        let endSequence = try reportDeletions(pending.deleted)
        #expect(manager.acknowledgeChangeDeliveryBatch(sessionId: "s", endSequence: endSequence))

        #expect(manager.itemMetadata(ocId: rows.goneDirectory.ocId) == nil)
        #expect(manager.itemMetadata(ocId: upload.ocId) == nil)
    }

    @Test func aFolderListedAgainBeforeTheAcknowledgementKeepsItsContents() async throws {
        _ = seedStaleChildren()
        try await MockEnumerationObserver(enumerator: makeEnumerator()).enumerateItems()
        let pending = try #require(manager.pendingWorkingSetChanges(since: old))
        let endSequence = try reportDeletions(pending.deleted)

        folder.addChild(MockRemoteItem(
            identifier: "goneDir", name: "GoneDir", remotePath: folder.remotePath + "/GoneDir", directory: true,
            account: account.ncKitAccount, username: account.username, userId: account.id, serverUrl: account.serverUrl
        ))
        try await MockEnumerationObserver(enumerator: makeEnumerator()).enumerateItems()
        #expect(manager.itemMetadata(ocId: "goneDir")?.deleted == false)
        #expect(manager.acknowledgeChangeDeliveryBatch(sessionId: "s", endSequence: endSequence))

        #expect(manager.itemMetadata(ocId: "goneDir")?.deleted == false, "A folder which came back keeps its row.")
        #expect(manager.itemMetadata(ocId: "deep")?.deleted == false, "The contents of a folder which came back stay with it.")
    }

    @Test func anAcknowledgedDeletionOfAParkedFolderRemovesItsContents() async throws {
        _ = seedStaleChildren()
        var uploading = DatabaseTestSuites.makeFile(ocId: "uploading", fileName: "uploading.txt", serverUrl: folder.remotePath + "/GoneDir", account: account)
        uploading.status = Status.uploading.rawValue
        seed(uploading)
        addRemoteFolder("newGoneDir", named: "GoneDir")
        try await MockEnumerationObserver(enumerator: makeEnumerator()).enumerateItems()
        #expect(manager.itemMetadata(ocId: "deep")?.isAtHoldingPath == true, "The listing parked the folder with its contents.")
        let pending = try #require(manager.pendingWorkingSetChanges(since: old))

        let endSequence = try reportDeletions(pending.deleted)
        #expect(manager.acknowledgeChangeDeliveryBatch(sessionId: "s", endSequence: endSequence))

        #expect(manager.itemMetadata(ocId: "goneDir") == nil)
        #expect(manager.itemMetadata(ocId: "deep") == nil, "The system removed the contents with the parked folder.")
        #expect(manager.itemMetadata(ocId: "uploading")?.deleted == false, "An upload in transit outlives the parked folder, as it outlives any other deleted folder.")
    }

    @Test func anAcknowledgedDeletionOfAParkedFolderRemovesAFolderParkedInsideIt() async throws {
        _ = seedStaleChildren()
        var parkedInside = DatabaseTestSuites.makeFile(ocId: "sub", fileName: "Sub\u{1}sub", serverUrl: folder.remotePath + "/GoneDir", account: account)
        parkedInside.directory = true
        parkedInside.deleted = true
        seed(parkedInside)
        seed(DatabaseTestSuites.makeFile(ocId: "subFile", fileName: "subFile.txt", serverUrl: parkedInside.remotePath(), account: account))
        addRemoteFolder("newGoneDir", named: "GoneDir")
        try await MockEnumerationObserver(enumerator: makeEnumerator()).enumerateItems()
        let pending = try #require(manager.pendingWorkingSetChanges(since: old))
        #expect(!pending.deleted.map(\.ocId).contains("sub"), "The folder parked inside is not reported on its own.")

        let endSequence = try reportDeletions(pending.deleted)
        #expect(manager.acknowledgeChangeDeliveryBatch(sessionId: "s", endSequence: endSequence))

        for ocId in ["sub", "subFile"] {
            #expect(manager.itemMetadata(ocId: ocId) == nil, "The system removed \(ocId) with the outer parked folder.")
        }
    }

    @Test func nothingIsTombstonedBeforeTheLastPage() async throws {
        _ = seedStaleChildren()
        let observer = try MockEnumerationObserver(enumerator: makeEnumerator())

        try await observer.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)

        #expect(observer.items.count < 7)
        #expect(observer.page != nil, "More pages follow.")
        for ocId in ["gone", "goneDir", "deep"] {
            #expect(manager.itemMetadata(ocId: ocId)?.deleted == false, "\(ocId) may still be on a later page.")
        }
    }

    @Test func aTruncatedListingTombstonesNothing() async throws {
        // The listing ends with a second page which carries no pagination headers, although the server's own total counts seven children.
        remoteInterface.paginationPageLimit = 2
        _ = seedStaleChildren()
        for child in folder.children {
            seed(child.toItemMetadata(account: account))
        }
        let observer = try MockEnumerationObserver(enumerator: makeEnumerator())

        await #expect(throws: NSFileProviderError(.cannotSynchronize)) { try await observer.enumerateItems() }

        #expect(observer.page != nil, "The listing does not end, so the system drops none of the children it was not given.")
        #expect(observer.observedPages.count == 1, "The second of the three pages ended the listing with an error.")
        #expect(observer.items.count == 2, "Only the first page reached the system.")
        for ocId in ["f5", "f6"] {
            #expect(manager.itemMetadata(ocId: ocId)?.deleted == false, "\(ocId) was on the page never received, so it is no deletion.")
        }
        for ocId in ["gone", "goneDir", "deep"] {
            #expect(manager.itemMetadata(ocId: ocId)?.deleted == false, "A listing which cannot show it reached the end concludes no deletion at all.")
        }
        let pending = try #require(manager.pendingWorkingSetChanges(since: old))
        #expect(
            Set(pending.deleted.map(\.ocId)).isDisjoint(with: ["gone", "goneDir", "deep", "f5", "f6"]),
            "The working set is told of no deletion."
        )
    }

    @Test func anAnswerWithoutAnyEntryTombstonesNothing() async throws {
        // A proxy's login page answers the first request with status 200, which reads as a listing without even the folder.
        remoteInterface.answersWithoutEntriesFromPage = 0
        _ = seedStaleChildren()
        for child in folder.children {
            seed(child.toItemMetadata(account: account))
        }
        let observer = try MockEnumerationObserver(enumerator: makeEnumerator())

        await #expect(throws: NSFileProviderError(.cannotSynchronize)) { try await observer.enumerateItems() }

        #expect(observer.page != nil, "The listing does not end, so the system drops none of the children it was not given.")
        #expect(observer.items.isEmpty)
        for ocId in ["f0", "f6", "gone", "goneDir", "deep"] {
            #expect(manager.itemMetadata(ocId: ocId)?.deleted == false, "An answer without the folder itself is no listing of it.")
        }
    }

    @Test func anEmptyPageShortOfTheReportedTotalTombstonesNothing() async throws {
        // The folder and nine children make ten entries. The first two pages carry six, and the third answers without any entry.
        for index in 7 ..< 9 {
            folder.addChild(MockRemoteItem(
                identifier: "f\(index)", name: "f\(index).txt", remotePath: folder.remotePath + "/f\(index).txt", data: Data([UInt8(index)]),
                account: account.ncKitAccount, username: account.username, userId: account.id, serverUrl: account.serverUrl
            ))
        }
        remoteInterface.answersWithoutEntriesFromPage = 2
        _ = seedStaleChildren()
        for child in folder.children {
            seed(child.toItemMetadata(account: account))
        }
        let observer = try MockEnumerationObserver(enumerator: makeEnumerator())

        await #expect(throws: NSFileProviderError(.cannotSynchronize)) { try await observer.enumerateItems() }

        #expect(observer.page != nil, "The listing does not end, so the system drops none of the children it was not given.")
        #expect(observer.observedPages.count == 2, "The third page ended the listing with an error.")
        #expect(observer.items.count == 5, "The folder and five children came before the empty page.")
        for ocId in ["f5", "f6", "f7", "f8", "gone", "goneDir", "deep"] {
            #expect(manager.itemMetadata(ocId: ocId)?.deleted == false, "Six of the ten entries the server counted do not show that \(ocId) is gone.")
        }
    }

    @Test func aTruncatedPageWithASecondMountConcludesNothing() async throws {
        // The listing ends with a first page which carries no pagination headers. One of its entries is a second mount of a folder stored at the root, which the read leaves out, so the page holds fewer items than the server sent.
        remoteInterface.paginationPageLimit = 1
        let mountedHere = MockRemoteItem(
            identifier: "shared", name: "shared", remotePath: folder.remotePath + "/shared", directory: true,
            account: account.ncKitAccount, username: account.username, userId: account.id, serverUrl: account.serverUrl
        )
        mountedHere.parent = folder
        folder.children.insert(mountedHere, at: 0)
        let mountedAtRoot = MockRemoteItem(
            identifier: "shared", name: "shared", remotePath: rootItem.remotePath + "/shared", directory: true,
            account: account.ncKitAccount, username: account.username, userId: account.id, serverUrl: account.serverUrl
        )
        rootItem.addChild(mountedAtRoot)
        var storedMount = mountedAtRoot.toItemMetadata(account: account)
        storedMount.visitedDirectory = true
        seed(storedMount)
        _ = seedStaleChildren()
        for child in folder.children where child.identifier != "shared" {
            seed(child.toItemMetadata(account: account))
        }
        let observer = try MockEnumerationObserver(enumerator: makeEnumerator())

        try await observer.enumerateItems()

        #expect(observer.observedPages.count == 1)
        for ocId in ["f1", "f2", "f3", "f4", "f5", "f6", "gone"] {
            #expect(manager.itemMetadata(ocId: ocId)?.deleted == false, "A full page cut without headers concludes no deletion, whatever the read left out of it.")
        }
        #expect(manager.itemMetadata(ocId: "shared")?.serverUrl == rootItem.remotePath, "The second mount stays where it is stored.")
    }

    @Test(arguments: [false, true])
    func aReplacementPagePreservesAFolderRenamedWhileCheckingTheParent(retry: Bool) async throws {
        seed(folder.toItemMetadata(account: account))
        addRemoteFolder("sub", named: "old-name")
        let subfolder = folder.children.removeLast()
        folder.children.insert(subfolder, at: Self.pageSize)
        seed(subfolder.toItemMetadata(account: account))
        let child = DatabaseTestSuites.makeFile(ocId: "leaf", fileName: "leaf.txt", serverUrl: subfolder.remotePath, account: account)
        seed(child)
        remoteInterface.servesFollowUpPagesFromTheFirstListing = true
        let observer = try MockEnumerationObserver(enumerator: makeEnumerator())
        try await observer.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)

        // The server has already returned page two when the client verifies the parent.
        if retry {
            remoteInterface.failingTokenReads = 1
        } else {
            remoteInterface.omitsTokenOnFollowUpPages = false
        }
        remoteInterface.enumerateCallHandler = { path, depth, _, _, _, _, _, _ in
            guard depth == .target, path == folder.remotePath else { return }
            subfolder.move(to: folder, renamingTo: "new-name")
            #expect(manager.renameDirectoryAndPropagateToChildren(ocId: "sub", newServerUrl: folder.remotePath, newFileName: "new-name") != nil)
            #expect(manager.itemMetadata(ocId: "sub")?.fileName == "new-name")
            #expect(manager.itemMetadata(ocId: "leaf")?.serverUrl == subfolder.remotePath)
        }
        try await observer.enumerateItemsPage(page: #require(observer.page))
        remoteInterface.enumerateCallHandler = nil
        remoteInterface.omitsTokenOnFollowUpPages = true
        while let page = observer.page, !observer.isComplete {
            try await observer.enumerateItemsPage(page: page)
        }

        try #require(subfolder.name == "new-name")
        let reported = observer.items.filter { $0.itemIdentifier.rawValue == "sub" }.map(\.filename)
        let stored = manager.itemMetadata(ocId: "sub")?.fileName
        let storedParentPath = manager.itemMetadata(ocId: "leaf")?.serverUrl
        #expect(stored == subfolder.name)
        #expect(storedParentPath == subfolder.remotePath)
        #expect(reported == [subfolder.name])
    }

    @Test func aListingWhoseCachedPagesOmitTheTokenReachesTheEnd() async throws {
        // The server answers follow-up pages from its pagination cache without a token or total header.
        remoteInterface.omitsTokenOnFollowUpPages = true
        _ = seedStaleChildren()
        let observer = try MockEnumerationObserver(enumerator: makeEnumerator())

        try await observer.enumerateItems()

        #expect(observer.items.count == 7, "Every child is listed.")
        #expect(remoteInterface.readOperationCount == 3, "Seven files and the folder at three per page.")
        for ocId in ["gone", "goneDir"] {
            #expect(manager.itemMetadata(ocId: ocId)?.deleted == true, "The listing reached its end, so \(ocId) is known to be gone.")
        }
    }

    @Test func aFirstPageFilledExactlyConcludesNothing() async throws {
        // The folder and two children fill the first page of three, and no next page follows.
        for child in Array(folder.children.dropFirst(2)) {
            folder.removeChild(child)
        }
        _ = seedStaleChildren()
        let observer = try MockEnumerationObserver(enumerator: makeEnumerator())

        try await observer.enumerateItems()

        #expect(observer.items.count == 2)
        #expect(observer.observedPages.count == 1)
        for ocId in ["gone", "goneDir", "deep"] {
            #expect(manager.itemMetadata(ocId: ocId)?.deleted == false, "A full first page could have lost its pagination headers, so it concludes no deletion.")
        }
    }

    @Test(arguments: [4, 7])
    func aListingTheServerListedAgainBetweenPagesTombstonesNothing(childCount: Int) async throws {
        // A server whose pagination cache misses lists the folder again for every follow-up page and issues a new token.
        remoteInterface.omitsTokenOnFollowUpPages = false
        for child in Array(folder.children.dropFirst(childCount)) {
            folder.removeChild(child)
        }
        _ = seedStaleChildren()
        for child in folder.children {
            seed(child.toItemMetadata(account: account))
        }
        let observer = try MockEnumerationObserver(enumerator: makeEnumerator())
        try await observer.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)

        // The first page held the folder, f0 and f1. With f0 gone, the next listing starts at f3, so f2 is on no page.
        try folder.removeChild(#require(folder.children.first { $0.identifier == "f0" }))
        while let page = observer.page, !observer.isComplete {
            try await observer.enumerateItemsPage(page: page)
        }

        #expect(!observer.items.map(\.itemIdentifier.rawValue).contains("f2"), "The listing shifted between the pages.")
        #expect(manager.itemMetadata(ocId: "f2")?.deleted == false, "f2 is still on the server.")
        for ocId in ["gone", "goneDir", "deep"] {
            #expect(manager.itemMetadata(ocId: ocId)?.deleted == false, "A listing made of two listings concludes no deletion.")
        }
    }

    @Test(arguments: [4, 7])
    func aListingWhoseFollowUpPagesGoWithoutTheTokenTombstonesNothing(childCount: Int) async throws {
        // A release whose cached pages lose their folders' mark gets every follow-up page requested without the token, which the server lists afresh.
        remoteInterface.capabilities = remoteInterface.capabilities.replacingOccurrences(of: ##""micro": 11"##, with: ##""micro": 4"##)
        for child in Array(folder.children.dropFirst(childCount)) {
            folder.removeChild(child)
        }
        _ = seedStaleChildren()
        for child in folder.children {
            seed(child.toItemMetadata(account: account))
        }
        let observer = try MockEnumerationObserver(enumerator: makeEnumerator())
        try await observer.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)

        // The first page held the folder, f0 and f1. With f0 gone and a child added, the next listing has the total of the first and starts at f3, so f2 is on no page.
        try folder.removeChild(#require(folder.children.first { $0.identifier == "f0" }))
        folder.addChild(MockRemoteItem(
            identifier: "added", name: "added.txt", remotePath: folder.remotePath + "/added.txt", data: Data([UInt8(childCount)]),
            account: account.ncKitAccount, username: account.username, userId: account.id, serverUrl: account.serverUrl
        ))
        while let page = observer.page, !observer.isComplete {
            try await observer.enumerateItemsPage(page: page)
        }

        #expect(remoteInterface.paginatedReadTokens.allSatisfy { $0 == nil }, "No page went out with the token.")
        #expect(!observer.items.map(\.itemIdentifier.rawValue).contains("f2"), "The listing shifted between the pages.")
        #expect(manager.itemMetadata(ocId: "f2")?.deleted == false, "f2 is still on the server.")
        for ocId in ["gone", "goneDir", "deep"] {
            #expect(manager.itemMetadata(ocId: ocId)?.deleted == false, "A listing made of two listings concludes no deletion.")
        }
    }

    /// - Parameter field: What the build which handed over the token did not record about the listing start.
    @Test(arguments: ["startedAt", "syncTimeCorrection"])
    func aContinuationWhichDidNotRecordTheListingStartTombstonesNothing(field: String) async throws {
        _ = seedStaleChildren()
        let observer = try MockEnumerationObserver(enumerator: makeEnumerator())
        try await observer.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
        let handedPage = try #require(observer.page)
        var token = try #require(try JSONSerialization.jsonObject(with: handedPage.rawValue) as? [String: Any])
        token.removeValue(forKey: field)
        let continuation = try NSFileProviderPage(JSONSerialization.data(withJSONObject: token))

        // A build which did not record it handed over this token; the rows of its first page cannot be told apart from stale ones.
        try await observer.enumerateItemsPage(page: continuation)
        while let page = observer.page, !observer.isComplete {
            try await observer.enumerateItemsPage(page: page)
        }

        #expect(observer.isComplete)
        for ocId in ["gone", "goneDir", "deep"] {
            #expect(manager.itemMetadata(ocId: ocId)?.deleted == false)
        }
    }

    @Test func aClockSetBackDuringTheListingKeepsTheListedChildren() async throws {
        _ = seedStaleChildren()
        seed(folder.children[2].toItemMetadata(account: account))
        // One entry per page, so the first page holds the folder alone and every child is written after the clock was set back.
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: NSFileProviderItemIdentifier(folder.identifier), account: account, remoteInterface: remoteInterface,
            dbManager: manager, pageSize: 1, log: FileProviderLogMock()
        )
        let observer = try MockEnumerationObserver(enumerator: enumerator)
        try await observer.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
        let handedPage = try #require(observer.page)
        var token = try #require(try JSONSerialization.jsonObject(with: handedPage.rawValue) as? [String: Any])
        // The first page was requested before the clock was set back.
        let clockSetBack: TimeInterval = 600
        token["startedAt"] = Date(timeIntervalSinceNow: clockSetBack).timeIntervalSinceReferenceDate

        try await observer.enumerateItemsPage(page: NSFileProviderPage(JSONSerialization.data(withJSONObject: token)))
        while let page = observer.page, !observer.isComplete {
            try await observer.enumerateItemsPage(page: page)
        }

        #expect(observer.isComplete)
        for index in 0 ..< 7 {
            #expect(manager.itemMetadata(ocId: "f\(index)")?.deleted == false, "f\(index) was listed.")
        }
        for ocId in ["gone", "goneDir"] {
            #expect(manager.itemMetadata(ocId: ocId)?.deleted == false, "A listing which finds the clock set back to before its start concludes no deletion.")
        }
    }

    /// - Parameter clockCatchesUp: Whether the clock passes the listing start again before the next page, rather than staying behind it.
    @Test(arguments: [false, true])
    func aListingBegunWhileTheClockWasAheadKeepsWhatItListedAfterTheStoreOpensAgain(clockCatchesUp: Bool) async throws {
        _ = seedStaleChildren()
        let observer = try MockEnumerationObserver(enumerator: makeEnumerator())
        try await observer.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
        // The listing started, and wrote its first page, while the clock was a second or ten minutes ahead.
        let ahead = Date(timeIntervalSinceNow: clockCatchesUp ? 1 : 600)
        for item in observer.items {
            var row = try #require(manager.itemMetadata(ocId: item.itemIdentifier.rawValue))
            row.syncTime = ahead
            manager.addItemMetadata(row)
        }
        let handedPage = try #require(observer.page)
        var token = try #require(try JSONSerialization.jsonObject(with: handedPage.rawValue) as? [String: Any])
        token["startedAt"] = ahead.timeIntervalSinceReferenceDate
        // The clock was set back, and the extension started again before the next page.
        let url = try #require(manager.databaseURL)
        let reopened = try FilesDatabaseManager(
            account: account,
            databaseDirectory: url.deletingLastPathComponent(),
            fileProviderDomainIdentifier: .init(url.deletingPathExtension().lastPathComponent),
            log: FileProviderLogMock(),
            defaults: DatabaseTestSuites.defaults
        )
        let stamps = try observer.items.map { try #require(reopened.itemMetadata(ocId: $0.itemIdentifier.rawValue)).syncTime }
        try #require(stamps.allSatisfy { $0 < ahead }, "The store set the first page's stamps back to before the listing start.")
        if clockCatchesUp {
            // The clock passes the listing start again before the next page.
            while Date() <= ahead {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let continuation = try MockEnumerationObserver(enumerator: Enumerator(
            enumeratedItemIdentifier: NSFileProviderItemIdentifier(folder.identifier), account: account, remoteInterface: remoteInterface,
            dbManager: reopened, pageSize: Self.pageSize, log: FileProviderLogMock()
        ))

        try await continuation.enumerateItemsPage(page: NSFileProviderPage(JSONSerialization.data(withJSONObject: token)))
        while let page = continuation.page, !continuation.isComplete {
            try await continuation.enumerateItemsPage(page: page)
        }

        #expect(continuation.isComplete)
        for index in 0 ..< 7 {
            let row = try #require(reopened.itemMetadata(ocId: "f\(index)"))
            #expect(!row.deleted, "f\(index) was listed.")
            #expect(row.syncTime <= Date(), "f\(index) carries no stamp from the future.")
        }
        #expect(reopened.itemMetadata(ocId: "gone")?.deleted == false, "A listing which may hold stamps set back concludes no deletion.")
    }

    /// - Parameter clockSetBack: Whether the clock was set back after the first page, by less than the wait for the next one.
    @Test(arguments: [false, true])
    func theLastPageTombstonesOnlyIfNoStampWasSetBackDuringTheListing(clockSetBack: Bool) async throws {
        _ = seedStaleChildren()
        let observer = try MockEnumerationObserver(enumerator: makeEnumerator())
        try await observer.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
        let firstPage = observer.items.map(\.itemIdentifier.rawValue)
        try #require(firstPage == ["f0", "f1"], "The first page holds the folder and two files.")
        let handedPage = try #require(observer.page)
        var token = try #require(try JSONSerialization.jsonObject(with: handedPage.rawValue) as? [String: Any])
        if clockSetBack {
            // The listing started, and its first page was written, right before the clock was set back by a second.
            let listingStart = Date(timeIntervalSinceNow: 1)
            token["startedAt"] = listingStart.timeIntervalSinceReferenceDate
            for ocId in firstPage {
                var row = try #require(manager.itemMetadata(ocId: ocId))
                row.syncTime = listingStart
                manager.addItemMetadata(row)
            }
            notificationCenter.post(name: .NSSystemClockDidChange, object: nil)
            let stamps = try firstPage.map { try #require(manager.itemMetadata(ocId: $0)).syncTime }
            try #require(stamps.allSatisfy { $0 < listingStart }, "The store set the first page's stamps back to before the listing start.")
            // The clock passes the listing start again before the next page.
            while Date() <= listingStart {
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        try await observer.enumerateItemsPage(page: NSFileProviderPage(JSONSerialization.data(withJSONObject: token)))
        while let page = observer.page, !observer.isComplete {
            try await observer.enumerateItemsPage(page: page)
        }

        #expect(observer.isComplete)
        let reportedDeletions = try #require(manager.pendingWorkingSetChanges(since: old)).deleted.map(\.ocId)
        for ocId in firstPage {
            #expect(manager.itemMetadata(ocId: ocId)?.deleted == false, "\(ocId) was on the first page.")
            #expect(!reportedDeletions.contains(ocId), "\(ocId) was on the first page.")
        }
        #expect(manager.itemMetadata(ocId: "gone")?.deleted == !clockSetBack, "Only a listing during which no stamp was set back concludes that a child in no page is gone.")
    }

    @Test func theLastPageConcludesNoDeletionIfTheClockIsSetWhileItIsRead() async throws {
        _ = seedStaleChildren()
        let observer = try MockEnumerationObserver(enumerator: makeEnumerator())
        try await observer.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
        try await observer.enumerateItemsPage(page: #require(observer.page))
        let center = notificationCenter
        remoteInterface.enumerateHandler = {
            center.post(name: .NSSystemClockDidChange, object: nil)
        }

        try await observer.enumerateItemsPage(page: #require(observer.page))

        #expect(observer.isComplete, "Seven files at three per page.")
        #expect(manager.itemMetadata(ocId: "gone")?.deleted == false, "The store may have set the stamps of the earlier pages back while the server answered the last one.")
    }

    @Test func aDownloadFinishingDuringTheListingDoesNotLoseTheRow() async throws {
        _ = seedStaleChildren()
        // The third file sits on the second of three pages; its row predates the listing like the stale ones.
        let before = folder.children[3].toItemMetadata(account: account)
        seed(before)
        let observer = try MockEnumerationObserver(enumerator: makeEnumerator())
        try await observer.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
        try await observer.enumerateItemsPage(page: #require(observer.page))

        // A download which started before the page rewrote the row stores the row it fetched, downloaded now.
        var finished = before
        finished.downloaded = true
        finished.uploaded = true
        manager.addItemMetadata(finished)
        while let page = observer.page, !observer.isComplete {
            try await observer.enumerateItemsPage(page: page)
        }

        let row = try #require(manager.itemMetadata(ocId: "f3"))
        #expect(!row.deleted, "The row's stamp never goes backwards, so the drop still sees the page's write.")
        #expect(row.downloaded)
        #expect(manager.itemMetadata(ocId: "gone")?.deleted == true)
    }

    @Test func anItemMovedIntoTheFolderDuringTheListingIsKept() async throws {
        _ = seedStaleChildren()
        var elsewhere = DatabaseTestSuites.makeFile(ocId: "moved", fileName: "moved.txt", serverUrl: rootItem.remotePath + "/elsewhere", account: account)
        elsewhere.downloaded = true
        seed(elsewhere)
        let observer = try MockEnumerationObserver(enumerator: makeEnumerator())
        try await observer.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)

        manager.renameItemMetadata(ocId: "moved", newServerUrl: folder.remotePath, newFileName: "moved.txt")
        while let page = observer.page, !observer.isComplete {
            try await observer.enumerateItemsPage(page: page)
        }

        let row = try #require(manager.itemMetadata(ocId: "moved"))
        #expect(!row.deleted, "A move stamps the row, so a listing started before it does not take it for a stale one.")
        #expect(row.serverUrl == folder.remotePath)
    }

    @Test func anItemWhoseMoveIsReconciledDuringTheListingIsKept() async throws {
        _ = seedStaleChildren()
        var elsewhere = DatabaseTestSuites.makeFile(ocId: "moved", fileName: "moved.txt", serverUrl: rootItem.remotePath + "/elsewhere", account: account)
        elsewhere.downloaded = true
        seed(elsewhere)
        let observer = try MockEnumerationObserver(enumerator: makeEnumerator())
        try await observer.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)

        _ = try await manager.reconcileCompletedMove(
            ocId: "moved", sourcePath: elsewhere.remotePath(), newServerUrl: folder.remotePath, newFileName: "moved.txt", isCancelled: { false }
        )
        while let page = observer.page, !observer.isComplete {
            try await observer.enumerateItemsPage(page: page)
        }

        let row = try #require(manager.itemMetadata(ocId: "moved"))
        #expect(!row.deleted, "A move recovered after the server already made it stamps the row like a rename.")
        #expect(row.serverUrl == folder.remotePath)
    }

    @Test func aContinuationWithoutAListingStartReconcilesNothingEither() async throws {
        var folderRow = folder.toItemMetadata(account: account)
        folderRow.visitedDirectory = true
        seed(folderRow)
        var gone = DatabaseTestSuites.makeFile(ocId: "gone", fileName: "gone.txt", serverUrl: folder.remotePath, account: account)
        gone.downloaded = true
        seed(gone)
        let rootEnumerator = try Enumerator(
            enumeratedItemIdentifier: .rootContainer, account: account, remoteInterface: remoteInterface, dbManager: manager, log: FileProviderLogMock()
        )
        try await MockEnumerationObserver(enumerator: rootEnumerator).enumerateItems()
        let observer = try MockEnumerationObserver(enumerator: makeEnumerator())
        try await observer.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
        let handedPage = try #require(observer.page)
        var token = try #require(try JSONSerialization.jsonObject(with: handedPage.rawValue) as? [String: Any])
        token.removeValue(forKey: "startedAt")

        try await observer.enumerateItemsPage(page: NSFileProviderPage(JSONSerialization.data(withJSONObject: token)))
        while let page = observer.page, !observer.isComplete {
            try await observer.enumerateItemsPage(page: page)
        }

        #expect(manager.itemMetadata(ocId: "gone")?.deleted == false)
        #expect(manager.scannedRemoteStateForTesting(ocId: folder.identifier) == nil, "Nothing compared the stale file with the server; the scan has to.")
    }

    @Test func aFolderMovedToAParentListedLaterKeepsItsContents() async throws {
        let destination = MockRemoteItem(
            identifier: "destination", name: "destination", remotePath: rootItem.remotePath + "/destination", directory: true,
            account: account.ncKitAccount, username: account.username, userId: account.id, serverUrl: account.serverUrl
        )
        rootItem.addChild(destination)
        let moving = MockRemoteItem(
            identifier: "moving", name: "moving", remotePath: folder.remotePath + "/moving", directory: true,
            account: account.ncKitAccount, username: account.username, userId: account.id, serverUrl: account.serverUrl
        )
        folder.addChild(moving)
        let inside = MockRemoteItem(
            identifier: "inside", name: "inside.txt", remotePath: moving.remotePath + "/inside.txt", data: Data([1]),
            account: account.ncKitAccount, username: account.username, userId: account.id, serverUrl: account.serverUrl
        )
        moving.addChild(inside)
        var folderRow = folder.toItemMetadata(account: account)
        folderRow.visitedDirectory = true
        seed(folderRow)
        seed(destination.toItemMetadata(account: account))
        var movingRow = moving.toItemMetadata(account: account)
        movingRow.visitedDirectory = true
        seed(movingRow)
        var insideRow = inside.toItemMetadata(account: account)
        insideRow.downloaded = true
        seed(insideRow)
        _ = await remoteInterface.move(remotePathSource: moving.remotePath, remotePathDestination: destination.remotePath + "/moving", account: account)

        // The old parent is listed before the new one.
        try await MockEnumerationObserver(enumerator: makeEnumerator()).enumerateItems()
        #expect(manager.itemMetadata(ocId: "moving")?.deleted == true, "The old parent no longer lists the folder.")
        let destinationEnumerator = try Enumerator(
            enumeratedItemIdentifier: NSFileProviderItemIdentifier(destination.identifier), account: account, remoteInterface: remoteInterface,
            dbManager: manager, pageSize: Self.pageSize, log: FileProviderLogMock()
        )
        try await MockEnumerationObserver(enumerator: destinationEnumerator).enumerateItems()

        #expect(manager.itemMetadata(ocId: "moving")?.deleted == false)
        let row = try #require(manager.itemMetadata(ocId: "inside"))
        #expect(!row.deleted, "The file moved with its folder.")
        #expect(row.serverUrl == destination.remotePath + "/moving")
        #expect(row.downloaded)
    }

    @Test func aChildWhichArrivesOnALaterPageIsKept() async throws {
        _ = seedStaleChildren()
        // The seventh file sits alone on the last page; its row predates the listing like the stale ones.
        var lastFile = folder.children[6].toItemMetadata(account: account)
        lastFile.downloaded = true
        seed(lastFile)
        let observer = try MockEnumerationObserver(enumerator: makeEnumerator())

        try await observer.enumerateItems()

        let row = try #require(manager.itemMetadata(ocId: "f6"))
        #expect(!row.deleted)
        #expect(row.downloaded, "The page rewrote the row and kept its local state.")
        #expect(manager.itemMetadata(ocId: "gone")?.deleted == true)
    }
}
