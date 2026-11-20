//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
@testable import TestInterface
import XCTest

final class EnumeratorTests: NextcloudFileProviderKitTestCase {
    static let account = Account(
        user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd"
    )

    var rootItem: MockRemoteItem!
    var remoteFolder: MockRemoteItem!
    var remoteItemA: MockRemoteItem!
    var remoteItemB: MockRemoteItem!
    var remoteItemC: MockRemoteItem!

    var rootTrashItem: MockRemoteItem!
    var remoteTrashItemA: MockRemoteItem!
    var remoteTrashItemB: MockRemoteItem!
    var remoteTrashItemC: MockRemoteItem!

    static let dbManager = try! FilesDatabaseManager(account: account, databaseDirectory: makeDatabaseDirectory(), fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"), log: FileProviderLogMock())
    static let acknowledgementTimeout: TimeInterval = 5

    override func setUp() {
        super.setUp()
        try! Self.dbManager.removeAllRowsForTesting()

        rootItem = MockRemoteItem.rootItem(account: Self.account)

        remoteFolder = MockRemoteItem(
            identifier: "folder",
            versionIdentifier: "NEW",
            name: "folder",
            remotePath: Self.account.davFilesUrl + "/folder",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )

        remoteItemA = MockRemoteItem(
            identifier: "itemA",
            versionIdentifier: "NEW",
            name: "itemA",
            remotePath: Self.account.davFilesUrl + "/folder/itemA",
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )

        remoteItemB = MockRemoteItem(
            identifier: "itemB",
            name: "itemB",
            remotePath: Self.account.davFilesUrl + "/folder/itemB",
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )

        remoteItemC = MockRemoteItem(
            identifier: "itemC",
            name: "itemC",
            remotePath: Self.account.davFilesUrl + "/folder/itemC",
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )

        rootItem.children = [remoteFolder]
        remoteFolder.parent = rootItem
        remoteFolder.children = [remoteItemA, remoteItemB]
        remoteItemA.parent = remoteFolder
        remoteItemB.parent = remoteFolder
        remoteItemC.parent = nil

        rootTrashItem = MockRemoteItem.rootTrashItem(account: Self.account)

        remoteTrashItemA = MockRemoteItem(
            identifier: "trashItemA",
            name: "a.txt",
            remotePath: Self.account.trashUrl + "/a.txt",
            data: Data(repeating: 1, count: 32),
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )

        remoteTrashItemB = MockRemoteItem(
            identifier: "trashItemB",
            name: "b.txt",
            remotePath: Self.account.trashUrl + "/b.txt",
            data: Data(repeating: 1, count: 69),
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )

        remoteTrashItemC = MockRemoteItem(
            identifier: "trashItemC",
            name: "c.txt",
            remotePath: Self.account.trashUrl + "/c.txt",
            data: Data(repeating: 1, count: 100),
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )

        rootTrashItem.children = [remoteTrashItemA, remoteTrashItemB, remoteTrashItemC]
        remoteTrashItemA.parent = rootTrashItem
        remoteTrashItemB.parent = rootTrashItem
        remoteTrashItemC.parent = rootTrashItem
    }

    func testRootEnumeration() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)
        try await observer.enumerateItems()
        XCTAssertEqual(observer.items.count, 2)

        let retrievedRootItem = try XCTUnwrap(observer.items.first)
        XCTAssertEqual(retrievedRootItem.itemIdentifier.rawValue, rootItem.identifier)

        let retrievedFolderItem = try XCTUnwrap(observer.items.last)
        XCTAssertEqual(retrievedFolderItem.itemIdentifier.rawValue, remoteFolder.identifier)
        XCTAssertEqual(retrievedFolderItem.filename, remoteFolder.name)
        XCTAssertEqual(retrievedFolderItem.parentItemIdentifier.rawValue, rootItem.identifier)
        XCTAssertEqual(retrievedFolderItem.creationDate, remoteFolder.creationDate)
        XCTAssertEqual(
            Int(retrievedFolderItem.contentModificationDate??.timeIntervalSince1970 ?? 0),
            Int(remoteFolder.modificationDate.timeIntervalSince1970)
        )

        let dbFolder = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: remoteFolder.identifier))
        XCTAssertEqual(dbFolder.etag, remoteFolder.versionIdentifier)
        XCTAssertEqual(dbFolder.fileName, remoteFolder.name)
        XCTAssertEqual(dbFolder.fileNameView, remoteFolder.name)
        XCTAssertEqual(dbFolder.serverUrl + "/" + dbFolder.fileName, remoteFolder.remotePath)
        XCTAssertEqual(dbFolder.account, Self.account.ncKitAccount)
        XCTAssertEqual(dbFolder.user, Self.account.username)
        XCTAssertEqual(dbFolder.userId, Self.account.id)
        XCTAssertEqual(dbFolder.urlBase, Self.account.serverUrl)

        let storedFolderItemMaybe = await Item.storedItem(
            identifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let storedFolderItem = try XCTUnwrap(storedFolderItemMaybe)
        XCTAssertEqual(storedFolderItem.itemIdentifier.rawValue, remoteFolder.identifier)
        XCTAssertEqual(storedFolderItem.filename, remoteFolder.name)
        XCTAssertEqual(storedFolderItem.parentItemIdentifier.rawValue, rootItem.identifier)
        XCTAssertEqual(storedFolderItem.creationDate, remoteFolder.creationDate)
        XCTAssertEqual(
            Int(storedFolderItem.contentModificationDate?.timeIntervalSince1970 ?? 0),
            Int(remoteFolder.modificationDate.timeIntervalSince1970)
        )
        // Not read yet, so the count is unknown rather than zero — see `Item.childItemCount`.
        XCTAssertNil(storedFolderItem.childItemCount)
    }

    func testWorkingSetEnumeration() async throws {
        // This test verifies that the working set enumerator correctly returns ONLY the
        // items that are "materialised" (downloaded files or visited directories) from the database

        // Item 1: A downloaded file (should be in working set)
        var downloadedFile = remoteItemA.toItemMetadata(account: Self.account)
        downloadedFile.downloaded = true
        Self.dbManager.addItemMetadata(downloadedFile)

        // Item 2: A visited directory (should be in working set)
        var visitedDir = remoteFolder.toItemMetadata(account: Self.account)
        visitedDir.visitedDirectory = true
        Self.dbManager.addItemMetadata(visitedDir)

        // Item 3: A file that is in the DB but not downloaded (should NOT be in working set)
        var notDownloadedFile = remoteItemB.toItemMetadata(account: Self.account)
        notDownloadedFile.downloaded = false
        Self.dbManager.addItemMetadata(notDownloadedFile)

        // Item 4: A directory that is in the DB but not visited (should NOT be in working set)
        var notVisitedDir = remoteItemC.toItemMetadata(account: Self.account)
        notVisitedDir.directory = true
        notVisitedDir.visitedDirectory = false
        Self.dbManager.addItemMetadata(notVisitedDir)

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: MockRemoteInterface(account: Self.account),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)

        // 2. Act
        try await observer.enumerateItems()

        // 3. Assert
        XCTAssertNil(observer.error, "Enumeration should complete without error.")
        XCTAssertEqual(observer.items.count, 2, "Should only enumerate the 2 materialized items.")

        let enumeratedIds = Set(observer.items.map(\.itemIdentifier.rawValue))
        XCTAssertTrue(
            enumeratedIds.contains(downloadedFile.ocId),
            "The downloaded file should be in the working set."
        )
        XCTAssertTrue(
            enumeratedIds.contains(visitedDir.ocId),
            "The visited directory should be in the working set."
        )

        XCTAssertFalse(
            enumeratedIds.contains(notDownloadedFile.ocId),
            "The non-downloaded file should NOT be in the working set."
        )
        XCTAssertFalse(
            enumeratedIds.contains(notVisitedDir.ocId),
            "The non-visited directory should NOT be in the working set."
        )
    }

    func testWorkingSetEnumerationWhenNoMaterialisedItems() async throws {
        // This test verifies that the enumerator behaves correctly when there are
        // no materialized items in the database.

        // 1. Arrange

        // Add items to the DB, but none are materialised.
        var notDownloadedFile = remoteItemA.toItemMetadata(account: Self.account)
        notDownloadedFile.downloaded = false
        Self.dbManager.addItemMetadata(notDownloadedFile)

        var notVisitedDir = remoteFolder.toItemMetadata(account: Self.account)
        notVisitedDir.visitedDirectory = false
        Self.dbManager.addItemMetadata(notVisitedDir)

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: MockRemoteInterface(account: Self.account),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)

        // 2. Act
        try await observer.enumerateItems()

        // 3. Assert
        XCTAssertNil(observer.error, "Enumeration should complete without error.")
        XCTAssertTrue(observer.items.isEmpty, "Result should be empty when no items materialised.")
    }

    func testFolderListingKeepsThePermissionsReportedByItsParent() throws {
        let manager = Self.dbManager
        var storedFolder = remoteFolder.toItemMetadata(account: Self.account)
        storedFolder.permissions = "RMGCK"
        storedFolder.visitedDirectory = true
        manager.addItemMetadata(storedFolder)
        var folder = storedFolder
        folder.permissions = "RMGDNVCK"

        var child = DatabaseTestSuites.makeFile(
            ocId: "permission-child",
            fileName: "subfolder",
            serverUrl: folder.remotePath(),
            account: Self.account
        )
        child.directory = true
        child.permissions = "RMGDNVCK"
        child.uploaded = true
        manager.addItemMetadata(child)
        child.permissions = "RMGCK"

        func saveListing() throws {
            _ = try manager.saveDepth1Listing(
                account: Self.account.ncKitAccount,
                serverUrl: folder.remotePath(),
                updatedMetadatas: [folder, child],
                keepExistingDownloadState: true,
                preserveDeletedTarget: false,
                readStartedAt: Date()
            )
        }

        try saveListing()
        XCTAssertEqual(manager.itemMetadata(ocId: folder.ocId)?.permissions, "RMGCK")
        XCTAssertEqual(manager.itemMetadata(ocId: child.ocId)?.permissions, "RMGCK")

        let firstWrite = manager.itemMetadata(ocId: folder.ocId)?.syncTime
        try saveListing()
        XCTAssertEqual(manager.itemMetadata(ocId: folder.ocId)?.syncTime, firstWrite)
    }

    func testRootFolderListingUsesItsOwnPermissions() throws {
        let manager = Self.dbManager
        var root = MockRemoteItem.rootItem(account: Self.account).toNKFile().toItemMetadata()
        let permissions = ["RGDNVCK", "RGCK"]
        for value in permissions {
            root.permissions = value
            _ = try manager.saveDepth1Listing(
                account: Self.account.ncKitAccount,
                serverUrl: Self.account.davFilesUrl,
                updatedMetadatas: [root],
                keepExistingDownloadState: true,
                preserveDeletedTarget: false,
                readStartedAt: Date()
            )
        }

        XCTAssertEqual(manager.itemMetadata(ocId: root.ocId)?.permissions, "RGCK")
    }

    func testWorkingSetEnumerateChanges() async throws {
        // This test verifies that `enumerateChanges` for the working set correctly
        // queries the local database for changes since the provided sync anchor date.

        let anchorDate = Date().addingTimeInterval(-300) // 5 minutes ago
        let tenMinutesAgo = Date().addingTimeInterval(-600)
        let now = Date()

        // Build a version-tagged sync anchor at the chosen date. The same helper is used by the
        // production code, so the anchor round-trips cleanly through `enumerateChanges` without
        // tripping the syncAnchorExpired branch added for nextcloud/desktop#10065.
        let anchor = Enumerator.syncAnchor(at: anchorDate, storeIdentity: Self.dbManager.storeIdentity)

        // Setup remote interface with the items we're testing
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.enumerateCallHandler = { [folderPath = remoteFolder.remotePath] path, depth, _, _, _, _, options, _ in
            XCTAssertEqual(path, folderPath)
            XCTAssertEqual(depth, .targetAndDirectChildren)
            XCTAssertFalse(options.paginate)
        }

        // --- Database State ---
        var rootMetadata = rootItem.toNKFile().toItemMetadata()
        rootMetadata.syncTime = tenMinutesAgo
        Self.dbManager.addItemMetadata(rootMetadata)

        var folderMetadata = remoteFolder.toNKFile().toItemMetadata()
        folderMetadata.syncTime = tenMinutesAgo
        Self.dbManager.addItemMetadata(folderMetadata)

        // Item synced BEFORE the anchor date (should not be reported).
        var oldItem = remoteItemA.toNKFile().toItemMetadata()
        oldItem.downloaded = true // Materialised
        oldItem.syncTime = tenMinutesAgo
        Self.dbManager.addItemMetadata(oldItem)

        // Item synced AFTER the anchor date (should be reported as updated).
        var updatedItem = remoteItemB.toNKFile().toItemMetadata()
        updatedItem.downloaded = true // Materialised
        updatedItem.deleted = false
        updatedItem.syncTime = now
        Self.dbManager.addItemMetadata(updatedItem)

        // Item marked as deleted AFTER the anchor date (should be reported as deleted).
        var deletedItem = remoteItemC.toItemMetadata(account: Self.account)
        deletedItem.downloaded = true // Materialised
        deletedItem.deleted = true
        deletedItem.syncTime = now
        Self.dbManager.addItemMetadata(deletedItem)

        // Non-materialised item synced after anchor date (should be ignored).
        var nonMaterialisedItem = MockRemoteItem(
            identifier: "non-mat",
            name: "non-mat.txt",
            remotePath: Self.account.davFilesUrl + "/non-mat.txt",
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        ).toItemMetadata(account: Self.account)
        nonMaterialisedItem.downloaded = false
        nonMaterialisedItem.syncTime = now
        Self.dbManager.addItemMetadata(nonMaterialisedItem)

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)

        // 2. Act
        try await observer.enumerateChanges(from: anchor)

        // 3. Assert
        XCTAssertNil(observer.error, "Enumeration should complete without error.")
        XCTAssertEqual(remoteInterface.readOperationCount, 1)
        XCTAssertEqual(observer.changedItems.map(\.itemIdentifier.rawValue), [updatedItem.ocId])

        // Check for deleted items
        XCTAssertEqual(observer.deletedItemIdentifiers.count, 1, "There should be one deleted item.")
        XCTAssertEqual(observer.deletedItemIdentifiers.first?.rawValue, deletedItem.ocId, "The correct item should be reported as deleted.")
    }

    func testWorkingSetReadsVisitedDirectoriesEvenWhenETagsAreUnchanged() async throws {
        // 1. Setup: Create a directory hierarchy with a parent and child directory

        // Create a child directory within remoteFolder
        let remoteChildFolder = MockRemoteItem(
            identifier: "childFolder",
            versionIdentifier: "CHILD_V1",
            name: "childFolder",
            remotePath: Self.account.davFilesUrl + "/folder/childFolder",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )

        remoteChildFolder.parent = remoteFolder
        remoteFolder.children.append(remoteChildFolder)

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let reads = [
            remoteFolder.remotePath: expectation(description: "Listed the parent directory"),
            remoteChildFolder.remotePath: expectation(description: "Listed the child directory")
        ]
        remoteInterface.enumerateCallHandler = { path, depth, _, _, _, _, options, _ in
            XCTAssertEqual(depth, .targetAndDirectChildren)
            XCTAssertFalse(options.paginate)
            guard let read = reads[path] else {
                XCTFail("Unexpected folder request \(path)")
                return
            }
            read.fulfill()
        }

        // Add parent folder to database with a specific ETag and mark as visited
        var parentFolderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        parentFolderMetadata.visitedDirectory = true
        parentFolderMetadata.etag = remoteFolder.versionIdentifier // Current ETag matches server
        Self.dbManager.addItemMetadata(parentFolderMetadata)

        // Add child folder to database and mark as visited (materialized)
        var childFolderMetadata = remoteChildFolder.toItemMetadata(account: Self.account)
        childFolderMetadata.visitedDirectory = true
        childFolderMetadata.etag = remoteChildFolder.versionIdentifier
        Self.dbManager.addItemMetadata(childFolderMetadata)

        // Create a sync anchor from before now using the production helper so it carries the
        // version prefix expected by the syncAnchorExpired check (nextcloud/desktop#10065).
        let anchorDate = Date().addingTimeInterval(-300) // 5 minutes ago
        let anchor = Enumerator.syncAnchor(at: anchorDate, storeIdentity: Self.dbManager.storeIdentity)

        // Update sync times to be after the anchor (so they would be checked)
        let now = Date()
        parentFolderMetadata.syncTime = now
        childFolderMetadata.syncTime = now
        Self.dbManager.addItemMetadata(parentFolderMetadata)
        Self.dbManager.addItemMetadata(childFolderMetadata)

        // 2. Act: Enumerate changes for the working set
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        let observer = MockChangeObserver(enumerator: enumerator)

        try await observer.enumerateChanges(from: anchor)
        await fulfillment(of: Array(reads.values), timeout: Self.acknowledgementTimeout)

        XCTAssertNil(observer.error, "Enumeration should complete without error.")
        XCTAssertEqual(remoteInterface.readOperationCount, 2)
        let expectedIds = Set([remoteFolder.identifier, remoteChildFolder.identifier, remoteItemA.identifier, remoteItemB.identifier])
        XCTAssertEqual(Set(observer.changedItems.map(\.itemIdentifier.rawValue)), expectedIds)
        XCTAssertEqual(
            observer.deletedItemIdentifiers.count,
            0,
            "No items should be reported as deleted"
        )

        // Verify the metadata in the database remains correct
        let finalParentMetadata = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: remoteFolder.identifier)
        )
        XCTAssertEqual(
            finalParentMetadata.etag,
            remoteFolder.versionIdentifier,
            "Parent folder ETag should remain unchanged"
        )

        let finalChildMetadata = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: remoteChildFolder.identifier)
        )
        XCTAssertEqual(
            finalChildMetadata.etag,
            remoteChildFolder.versionIdentifier,
            "Child folder ETag should remain unchanged"
        )
    }

    func testFolderEnumeration() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        let oldEtag = "OLD"
        var folderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        folderMetadata.etag = oldEtag

        Self.dbManager.addItemMetadata(folderMetadata)
        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: remoteFolder.identifier))

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)
        try await observer.enumerateItems()
        XCTAssertEqual(observer.items.count, 3)

        // A pass of enumerating a target should update the target too. Let's check.
        let dbFolderMetadata = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: remoteFolder.identifier)
        )
        let storedFolderItemMaybe = await Item.storedItem(
            identifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let storedFolderItem = try XCTUnwrap(storedFolderItemMaybe)
        XCTAssertEqual(dbFolderMetadata.etag, remoteFolder.versionIdentifier)
        XCTAssertNotEqual(dbFolderMetadata.etag, oldEtag)
        XCTAssertEqual(storedFolderItem.childItemCount?.intValue, remoteFolder.children.count)
        XCTAssertEqual(storedFolderItem.isUploaded, true)

        let retrievedItemA = try XCTUnwrap(
            observer.items.first(where: { $0.itemIdentifier.rawValue == remoteItemA.identifier })
        )
        XCTAssertEqual(retrievedItemA.itemIdentifier.rawValue, remoteItemA.identifier)
        XCTAssertEqual(retrievedItemA.filename, remoteItemA.name)
        XCTAssertEqual(retrievedItemA.parentItemIdentifier.rawValue, remoteFolder.identifier)
        XCTAssertEqual(retrievedItemA.creationDate, remoteItemA.creationDate)
        XCTAssertEqual(
            Int(retrievedItemA.contentModificationDate??.timeIntervalSince1970 ?? 0),
            Int(remoteItemA.modificationDate.timeIntervalSince1970)
        )
        XCTAssertEqual(retrievedItemA.isDownloaded, false)
        XCTAssertEqual(retrievedItemA.isUploaded, true)
    }

    func testEnumerateFile() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        let folderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        var itemAMetadata = remoteItemA.toItemMetadata(account: Self.account)
        itemAMetadata.downloaded = true

        Self.dbManager.addItemMetadata(folderMetadata)
        Self.dbManager.addItemMetadata(itemAMetadata)
        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: remoteFolder.identifier))
        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: remoteItemA.identifier))

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(remoteItemA.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)
        try await observer.enumerateItems()
        XCTAssertEqual(observer.items.count, 1)

        let retrievedItemAItem = try XCTUnwrap(observer.items.first)
        XCTAssertEqual(retrievedItemAItem.itemIdentifier.rawValue, remoteItemA.identifier)
        XCTAssertEqual(retrievedItemAItem.filename, remoteItemA.name)
        XCTAssertEqual(retrievedItemAItem.parentItemIdentifier.rawValue, remoteFolder.identifier)
        XCTAssertEqual(retrievedItemAItem.creationDate, remoteItemA.creationDate)
        XCTAssertEqual(
            Int(retrievedItemAItem.contentModificationDate??.timeIntervalSince1970 ?? 0),
            Int(remoteItemA.modificationDate.timeIntervalSince1970)
        )
        XCTAssertEqual(retrievedItemAItem.isDownloaded, true)
        XCTAssertEqual(retrievedItemAItem.isUploaded, true)

        let dbItemAMetadata = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: remoteItemA.identifier)
        )
        XCTAssertEqual(dbItemAMetadata.ocId, remoteItemA.identifier)
        XCTAssertEqual(dbItemAMetadata.etag, remoteItemA.versionIdentifier)
        XCTAssertTrue(dbItemAMetadata.downloaded)

        // Check download state is not just always true
        Self.dbManager.addItemMetadata(remoteItemB.toItemMetadata(account: Self.account))
        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: remoteItemB.identifier))
        let enumerator2 = try Enumerator(
            enumeratedItemIdentifier: .init(remoteItemB.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer2 = MockEnumerationObserver(enumerator: enumerator2)
        try await observer2.enumerateItems()
        XCTAssertEqual(observer2.items.count, 1)

        let dbItemBMetadata = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: remoteItemB.identifier)
        )
        XCTAssertEqual(dbItemBMetadata.ocId, remoteItemB.identifier)
        XCTAssertEqual(dbItemBMetadata.etag, remoteItemB.versionIdentifier)
        XCTAssertFalse(dbItemBMetadata.downloaded)
    }

    func testFolderAndContentsChangeEnumeration() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        remoteFolder.children.removeAll(where: { $0.identifier == remoteItemB.identifier })
        remoteFolder.children.append(remoteItemC)
        remoteItemC.parent = remoteFolder

        let oldFolderEtag = "OLD"
        var folderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        folderMetadata.etag = oldFolderEtag
        folderMetadata.downloaded = true // Test downloaded state is properly retained

        let oldItemAEtag = "OLD"
        var itemAMetadata = remoteItemA.toItemMetadata(account: Self.account)
        itemAMetadata.etag = oldItemAEtag
        itemAMetadata.downloaded = true // Test downloaded state is properly retained

        let itemBMetadata = remoteItemB.toItemMetadata(account: Self.account)

        Self.dbManager.addItemMetadata(folderMetadata)
        Self.dbManager.addItemMetadata(itemAMetadata)
        Self.dbManager.addItemMetadata(itemBMetadata)
        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: remoteFolder.identifier))
        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: remoteItemA.identifier))
        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: remoteItemB.identifier))

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges()
        // There are four changes: changed folder, changed Item A, removed Item B, added Item C
        XCTAssertEqual(observer.changedItems.count, 3)
        XCTAssertTrue(observer.changedItems.contains(
            where: { $0.itemIdentifier.rawValue == remoteItemA.identifier }
        ))
        XCTAssertTrue(observer.changedItems.contains(
            where: { $0.itemIdentifier.rawValue == remoteItemC.identifier }
        ))
        XCTAssertEqual(observer.deletedItemIdentifiers.count, 1)
        XCTAssertTrue(observer.deletedItemIdentifiers.contains(
            where: { $0.rawValue == remoteItemB.identifier }
        ))

        // A pass of enumerating a target should update the target too. Let's check.
        let dbFolderMetadata = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: remoteFolder.identifier)
        )
        let dbItemAMetadata = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: remoteItemA.identifier)
        )
        let dbItemCMetadata = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: remoteItemC.identifier)
        )
        let itemBIdentifier = remoteItemB.identifier
        await waitForAcknowledgement("The deleted item is removed.") {
            Self.dbManager.itemMetadata(ocId: itemBIdentifier) == nil
        }
        XCTAssertEqual(dbFolderMetadata.etag, remoteFolder.versionIdentifier)
        XCTAssertTrue(dbFolderMetadata.downloaded)
        XCTAssertEqual(dbItemAMetadata.etag, remoteItemA.versionIdentifier)
        XCTAssertNotEqual(dbItemAMetadata.etag, oldItemAEtag)
        XCTAssertTrue(dbItemAMetadata.downloaded)
        XCTAssertEqual(dbItemCMetadata.ocId, remoteItemC.identifier)
        XCTAssertEqual(dbItemCMetadata.etag, remoteItemC.versionIdentifier)
        XCTAssertEqual(dbItemCMetadata.fileName, remoteItemC.name)
        XCTAssertEqual(dbItemCMetadata.fileNameView, remoteItemC.name)
        XCTAssertEqual(dbItemCMetadata.serverUrl, remoteFolder.remotePath)
        XCTAssertEqual(dbItemCMetadata.account, Self.account.ncKitAccount)
        XCTAssertEqual(dbItemCMetadata.user, Self.account.username)
        XCTAssertEqual(dbItemCMetadata.userId, Self.account.id)
        XCTAssertEqual(dbItemCMetadata.urlBase, Self.account.serverUrl)
        XCTAssertFalse(dbItemCMetadata.downloaded)

        let storedFolderItemMaybe = await Item.storedItem(
            identifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        XCTAssertNotNil(storedFolderItemMaybe)

        let retrievedItemA = try XCTUnwrap(observer.changedItems.first(
            where: { $0.itemIdentifier.rawValue == remoteItemA.identifier }
        ))
        XCTAssertEqual(retrievedItemA.itemIdentifier.rawValue, remoteItemA.identifier)
        XCTAssertEqual(retrievedItemA.filename, remoteItemA.name)
        XCTAssertEqual(retrievedItemA.parentItemIdentifier.rawValue, remoteFolder.identifier)
        XCTAssertEqual(retrievedItemA.creationDate, remoteItemA.creationDate)
        XCTAssertEqual(
            Int(retrievedItemA.contentModificationDate??.timeIntervalSince1970 ?? 0),
            Int(remoteItemA.modificationDate.timeIntervalSince1970)
        )

        let retrievedItemC = try XCTUnwrap(observer.changedItems.first(
            where: { $0.itemIdentifier.rawValue == remoteItemC.identifier }
        ))
        XCTAssertEqual(retrievedItemC.itemIdentifier.rawValue, remoteItemC.identifier)
        XCTAssertEqual(retrievedItemC.filename, remoteItemC.name)
        XCTAssertEqual(retrievedItemC.parentItemIdentifier.rawValue, remoteFolder.identifier)
        XCTAssertEqual(retrievedItemC.creationDate, remoteItemC.creationDate)
        XCTAssertEqual(
            Int(retrievedItemC.contentModificationDate??.timeIntervalSince1970 ?? 0),
            Int(remoteItemC.modificationDate.timeIntervalSince1970)
        )
    }

    func testFileMoveChangeEnumeration() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        remoteFolder.children.removeAll(where: { $0.identifier == remoteItemA.identifier })
        rootItem.children.append(remoteItemA)
        remoteItemA.parent = rootItem
        remoteItemA.remotePath = rootItem.remotePath + "/\(remoteItemA.name)"

        var folderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        folderMetadata.etag = "OLD"

        let oldEtag = "OLD"
        let oldServerUrl = remoteFolder.remotePath
        let oldName = "oldItemA"
        var itemAMetadata = remoteItemA.toItemMetadata(account: Self.account)
        itemAMetadata.etag = oldEtag
        itemAMetadata.name = oldName
        itemAMetadata.fileName = oldName
        itemAMetadata.fileNameView = oldName
        itemAMetadata.serverUrl = oldServerUrl

        let itemBMetadata = remoteItemB.toItemMetadata(account: Self.account)

        Self.dbManager.addItemMetadata(folderMetadata)
        Self.dbManager.addItemMetadata(itemAMetadata)
        Self.dbManager.addItemMetadata(itemBMetadata)
        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: remoteFolder.identifier))
        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: remoteItemA.identifier))
        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: remoteItemB.identifier))

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges()
        // rootContainer has changed, folder has changed, itemA has changed
        XCTAssertEqual(observer.changedItems.count, 3)
        XCTAssertTrue(observer.deletedItemIdentifiers.isEmpty)

        let retrievedItemA = try XCTUnwrap(observer.changedItems.first(
            where: { $0.itemIdentifier.rawValue == remoteItemA.identifier }
        ))
        XCTAssertEqual(retrievedItemA.itemIdentifier.rawValue, remoteItemA.identifier)
        XCTAssertEqual(retrievedItemA.filename, remoteItemA.name)
        XCTAssertEqual(retrievedItemA.parentItemIdentifier.rawValue, rootItem.identifier)
        XCTAssertEqual(retrievedItemA.creationDate, remoteItemA.creationDate)
        XCTAssertEqual(
            Int(retrievedItemA.contentModificationDate??.timeIntervalSince1970 ?? 0),
            Int(remoteItemA.modificationDate.timeIntervalSince1970)
        )

        let storedItemAMaybe = await Item.storedItem(
            identifier: .init(remoteItemA.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let storedItemA = try XCTUnwrap(storedItemAMaybe)
        XCTAssertEqual(storedItemA.itemIdentifier.rawValue, remoteItemA.identifier)
        XCTAssertEqual(storedItemA.filename, remoteItemA.name)
        XCTAssertEqual(storedItemA.parentItemIdentifier.rawValue, rootItem.identifier)
        XCTAssertEqual(storedItemA.creationDate, remoteItemA.creationDate)
        XCTAssertEqual(
            Int(storedItemA.contentModificationDate?.timeIntervalSince1970 ?? 0),
            Int(remoteItemA.modificationDate.timeIntervalSince1970)
        )

        let storedRootItem = await Item.rootContainer(
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            remoteSupportsTrash: remoteInterface.supportsTrash(account: Self.account),
            log: FileProviderLogMock()
        )
        print(storedRootItem.metadata.serverUrl)
        // Direct children of the root only: the folder and the item just moved out of it, not
        // `itemB` inside the folder and not the root's own row.
        XCTAssertEqual(storedRootItem.childItemCount?.intValue, 2)

        let storedFolderMaybe = await Item.storedItem(
            identifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let storedFolder = try XCTUnwrap(storedFolderMaybe)
        XCTAssertEqual(storedFolder.childItemCount?.intValue, remoteFolder.children.count)
    }

    func testFileLockStateEnumeration() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        remoteFolder.children.append(remoteItemC)
        remoteItemC.parent = remoteFolder

        remoteItemA.locked = true
        remoteItemA.lockOwner = Self.account.username
        remoteItemA.lockTimeOut = Date.now.advanced(by: 1_000_000_000_000)

        remoteItemB.locked = true
        remoteItemB.lockOwner = "other different account"
        remoteItemB.lockTimeOut = Date.now.advanced(by: 1_000_000_000_000)

        remoteItemC.locked = true
        remoteItemC.lockOwner = "other different account"
        remoteItemC.lockTimeOut = Date.now.advanced(by: -1_000_000_000_000)

        var folderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        folderMetadata.etag = "OLD"

        Self.dbManager.addItemMetadata(folderMetadata)
        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: remoteFolder.identifier))

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges()
        XCTAssertEqual(observer.changedItems.count, 4)

        let dbItemAMetadata = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: remoteItemA.identifier)
        )
        let dbItemBMetadata = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: remoteItemB.identifier)
        )
        let dbItemCMetadata = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: remoteItemC.identifier)
        )

        XCTAssertEqual(dbItemAMetadata.lock, remoteItemA.locked)
        XCTAssertEqual(dbItemAMetadata.lockOwner, remoteItemA.lockOwner)
        XCTAssertEqual(dbItemAMetadata.lockTimeOut, remoteItemA.lockTimeOut)

        XCTAssertEqual(dbItemBMetadata.lock, remoteItemB.locked)
        XCTAssertEqual(dbItemBMetadata.lockOwner, remoteItemB.lockOwner)
        XCTAssertEqual(dbItemBMetadata.lockTimeOut, remoteItemB.lockTimeOut)

        XCTAssertEqual(dbItemCMetadata.lock, remoteItemC.locked)
        XCTAssertEqual(dbItemCMetadata.lockOwner, remoteItemC.lockOwner)
        XCTAssertEqual(dbItemCMetadata.lockTimeOut, remoteItemC.lockTimeOut)

        let storedItemAMaybe = await Item.storedItem(
            identifier: .init(remoteItemA.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let storedItemA = try XCTUnwrap(storedItemAMaybe)
        let storedItemBMaybe = await Item.storedItem(
            identifier: .init(remoteItemB.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let storedItemB = try XCTUnwrap(storedItemBMaybe)
        let storedItemCMaybe = await Item.storedItem(
            identifier: .init(remoteItemC.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let storedItemC = try XCTUnwrap(storedItemCMaybe)

        // Should be able to write to files locked by self
        XCTAssertTrue(storedItemA.fileSystemFlags.contains(.userWritable))
        // Should not be able to write to files locked by someone else
        XCTAssertFalse(storedItemB.fileSystemFlags.contains(.userWritable))
        // Should be able to write to files with an expired lock
        XCTAssertTrue(storedItemC.fileSystemFlags.contains(.userWritable))
    }

    /// File Provider system will panic if we give it an NSFileProviderItem with an empty filename.
    /// Test that we have a fallback to avoid this, even if something catastrophic happens in the
    /// server and the file has no filename
    func testEnsureNoEmptyItemNameEnumeration() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        remoteItemA.name = ""
        remoteItemA.parent = remoteInterface.rootItem
        rootItem.children = [remoteItemA]

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges()
        // rootContainer has changed, itemA has changed
        XCTAssertEqual(observer.changedItems.count, 2)

        let dbItemAMetadata = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: remoteItemA.identifier)
        )
        XCTAssertEqual(dbItemAMetadata.ocId, remoteItemA.identifier)
        XCTAssertEqual(dbItemAMetadata.fileName, remoteItemA.name)

        let storedItemAMaybe = await Item.storedItem(
            identifier: .init(remoteItemA.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let storedItemA = try XCTUnwrap(storedItemAMaybe)
        XCTAssertEqual(storedItemA.itemIdentifier.rawValue, remoteItemA.identifier)
        XCTAssertNotEqual(storedItemA.filename, remoteItemA.name)
        XCTAssertFalse(storedItemA.filename.isEmpty)
    }

    func testTrashEnumeration() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .trashContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)
        try await observer.enumerateItems()
    }

    func testTrashChangeEnumeration() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        rootTrashItem.children = [remoteTrashItemA]
        remoteTrashItemA.parent = rootTrashItem
        remoteTrashItemB.parent = nil
        remoteTrashItemC.parent = nil

        Self.dbManager.addItemMetadata(
            remoteTrashItemA.toNKTrash().toItemMetadata(account: Self.account)
        )
        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: remoteTrashItemA.identifier))

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .trashContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges()
        XCTAssertEqual(observer.changedItems.count, 0)
        observer.reset()

        rootTrashItem.children = [remoteTrashItemA, remoteTrashItemB]
        remoteTrashItemB.parent = rootTrashItem
        try await observer.enumerateChanges()
        XCTAssertEqual(observer.changedItems.count, 0)
        observer.reset()

        rootTrashItem.children = [remoteTrashItemB, remoteTrashItemC]
        remoteTrashItemA.parent = nil
        remoteTrashItemC.parent = rootTrashItem
        try await observer.enumerateChanges()
        XCTAssertEqual(observer.changedItems.count, 0)
        XCTAssertEqual(observer.deletedItemIdentifiers.count, 1)
        let trashItemIdentifier = remoteTrashItemA.identifier
        await waitForAcknowledgement("The orphaned trash item is marked deleted.") {
            Self.dbManager.itemMetadata(ocId: trashItemIdentifier)?.deleted == true
        }
    }

    func testTrashItemEnumerationFailWhenNoTrashInCapabilities() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        XCTAssert(remoteInterface.capabilities.contains(##""undelete": true,"##))
        remoteInterface.capabilities =
            remoteInterface.capabilities.replacingOccurrences(of: ##""undelete": true,"##, with: "")

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .trashContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)
        do {
            try await observer.enumerateItems()
            XCTFail("Item enumeration should have failed!")
        } catch {
            XCTAssertEqual((error as NSError?)?.code, NSFeatureUnsupportedError)
        }
    }

    func testKeepDownloadedRetainedDuringEnumeration() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        let existingFolder = remoteFolder.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(existingFolder)

        // Setup existing item with keepDownloaded = true
        var existingItem = remoteItemA.toItemMetadata(account: Self.account)
        existingItem.keepDownloaded = true
        existingItem.downloaded = true
        Self.dbManager.addItemMetadata(existingItem)

        // Simulate server response with updated etag but no keepDownloaded
        remoteFolder.versionIdentifier = "NEW"
        remoteItemA.versionIdentifier = "NEW_ETAG"

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges()

        // Verify the updated metadata
        let updatedMetadata = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: remoteItemA.identifier)
        )
        XCTAssertTrue(updatedMetadata.keepDownloaded, "keepDownloaded should remain true after enumeration")
        XCTAssertEqual(updatedMetadata.etag, "NEW_ETAG", "Etag should be updated")
        XCTAssertTrue(updatedMetadata.downloaded, "Downloaded state should be preserved")
    }

    func testSingleFileReadReportsMergedExistingMetadata() async throws {
        let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let expectedPath = remoteItemA.remotePath
        remote.enumerateCallHandler = { path, depth, _, _, _, account, options, _ in
            XCTAssertEqual(path, expectedPath)
            XCTAssertEqual(depth, .targetAndDirectChildren)
            XCTAssertEqual(account, Self.account)
            XCTAssertFalse(options.paginate)
        }
        var parent = remoteFolder.toItemMetadata(account: Self.account)
        parent.keepDownloaded = true
        try Self.dbManager.insertForTesting(parent)
        let versionCases: [(Bool, String?)] = [(false, nil), (false, "stored-version"), (true, nil), (true, "stored-version")]
        for storedValue in [false, true] {
            for (unchangedEtag, storedVersion) in versionCases {
                var existing = remoteItemA.toNKFile().toItemMetadata()
                existing.serverUrl = Self.account.davFilesUrl + "/old-parent"
                existing.apply(fileName: "old-name.txt")
                existing.etag = unchangedEtag ? remoteItemA.versionIdentifier : "old-etag"
                existing.fileProviderContentVersion = storedVersion
                existing.downloaded = storedValue
                existing.keepDownloaded = storedValue
                existing.visitedDirectory = true
                existing.lockToken = "stored-lock"
                try Self.dbManager.insertForTesting(existing)
                let previousReadCount = remote.readOperationCount

                let result = await Enumerator.readServerUrl(
                    remoteItemA.remotePath, account: Self.account, remoteInterface: remote,
                    dbManager: Self.dbManager, log: FileProviderLogMock()
                )

                XCTAssertNil(result.error)
                XCTAssertEqual(remote.readOperationCount, previousReadCount + 1)
                let metadata = try XCTUnwrap(result.metadatas?.first)
                let changes = try XCTUnwrap(result.changes)
                let reported = try XCTUnwrap(changes.updated.first)
                XCTAssertEqual(result.metadatas?.count, 1)
                XCTAssertEqual(changes.updated.count, 1)
                XCTAssertTrue(changes.created.isEmpty)
                XCTAssertTrue(changes.deleted.isEmpty)
                XCTAssertEqual(metadata.downloaded, storedValue)
                XCTAssertEqual(metadata.keepDownloaded, storedValue)
                XCTAssertFalse(metadata.visitedDirectory)
                XCTAssertEqual(metadata.lockToken, existing.lockToken)
                XCTAssertEqual(metadata.fileProviderContentVersion, unchangedEtag ? storedVersion : nil)
                XCTAssertEqual(metadata.etag, remoteItemA.versionIdentifier)
                XCTAssertEqual(metadata.remotePath(), remoteItemA.remotePath)
                XCTAssertEqual(Self.dbManager.itemMetadata(ocId: metadata.ocId), metadata)
                XCTAssertEqual(reported, metadata)
            }
        }
    }

    func testSingleFileReadReportsInheritedParentPin() async throws {
        let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        for parentPinned in [false, true] {
            try Self.dbManager.removeAllRowsForTesting()
            var parent = remoteFolder.toItemMetadata(account: Self.account)
            parent.keepDownloaded = parentPinned
            try Self.dbManager.insertForTesting(parent)

            let result = await Enumerator.readServerUrl(
                remoteItemA.remotePath, account: Self.account, remoteInterface: remote,
                dbManager: Self.dbManager, depth: .target, log: FileProviderLogMock()
            )

            XCTAssertNil(result.error)
            let metadata = try XCTUnwrap(result.metadatas?.first)
            let changes = try XCTUnwrap(result.changes)
            let created = try XCTUnwrap(changes.created.first)
            XCTAssertEqual(changes.created.count, 1)
            XCTAssertTrue(changes.updated.isEmpty)
            XCTAssertTrue(changes.deleted.isEmpty)
            XCTAssertEqual(metadata.keepDownloaded, parentPinned)
            XCTAssertFalse(metadata.downloaded)
            XCTAssertFalse(metadata.visitedDirectory)
            XCTAssertNil(metadata.lockToken)
            XCTAssertEqual(metadata.etag, remoteItemA.versionIdentifier)
            XCTAssertEqual(Self.dbManager.itemMetadata(ocId: metadata.ocId), metadata)
            XCTAssertEqual(created, metadata)
        }
    }

    func testDirectoryTargetReadReportsMergedExistingMetadata() async throws {
        let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let expectedPath = remoteFolder.remotePath
        remote.enumerateCallHandler = { path, depth, _, _, _, account, options, _ in
            XCTAssertEqual(path, expectedPath)
            XCTAssertEqual(depth, .target)
            XCTAssertEqual(account, Self.account)
            XCTAssertFalse(options.paginate)
        }
        let cases: [(
            downloaded: Bool, keepDownloaded: Bool, visitedDirectory: Bool,
            lockToken: String?, unchangedEtag: Bool, contentVersion: String?
        )] = [
            (false, false, false, nil, true, nil),
            (false, true, true, "stored-lock", true, "stored-version"),
            (true, false, true, nil, false, "stored-version"),
            (true, true, false, "stored-lock", false, nil)
        ]
        for testCase in cases {
            var parent = rootItem.toItemMetadata(account: Self.account)
            parent.keepDownloaded = !testCase.keepDownloaded
            try Self.dbManager.insertForTesting(parent)
            var existing = remoteFolder.toNKFile().toItemMetadata()
            existing.downloaded = testCase.downloaded
            existing.keepDownloaded = testCase.keepDownloaded
            existing.visitedDirectory = testCase.visitedDirectory
            existing.lockToken = testCase.lockToken
            existing.etag = testCase.unchangedEtag ? remoteFolder.versionIdentifier : "stored-etag"
            existing.fileProviderContentVersion = testCase.contentVersion
            try Self.dbManager.insertForTesting(existing)
            let previousReadCount = remote.readOperationCount

            let result = await Enumerator.readServerUrl(
                remoteFolder.remotePath, account: Self.account, remoteInterface: remote,
                dbManager: Self.dbManager, depth: .target, log: FileProviderLogMock()
            )

            XCTAssertNil(result.error)
            XCTAssertEqual(remote.readOperationCount, previousReadCount + 1)
            let metadata = try XCTUnwrap(result.metadatas?.first)
            let changes = try XCTUnwrap(result.changes)
            let reported = try XCTUnwrap(changes.updated.first)
            XCTAssertEqual(result.metadatas?.count, 1)
            XCTAssertEqual(changes.updated.count, 1)
            XCTAssertTrue(changes.created.isEmpty)
            XCTAssertTrue(changes.deleted.isEmpty)
            XCTAssertTrue(metadata.directory)
            XCTAssertEqual(metadata.downloaded, testCase.downloaded)
            XCTAssertEqual(metadata.keepDownloaded, testCase.keepDownloaded)
            XCTAssertEqual(metadata.visitedDirectory, testCase.visitedDirectory)
            XCTAssertEqual(metadata.lockToken, testCase.lockToken)
            XCTAssertEqual(metadata.fileProviderContentVersion, testCase.unchangedEtag ? testCase.contentVersion : nil)
            XCTAssertEqual(metadata.etag, remoteFolder.versionIdentifier)
            XCTAssertEqual(metadata.remotePath(), remoteFolder.remotePath)
            XCTAssertEqual(Self.dbManager.itemMetadata(ocId: metadata.ocId), metadata)
            XCTAssertEqual(reported, metadata)
        }
    }

    func testDirectoryTargetReadReportsInheritedParentPin() async throws {
        let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let expectedPath = remoteFolder.remotePath
        remote.enumerateCallHandler = { path, depth, _, _, _, account, options, _ in
            XCTAssertEqual(path, expectedPath)
            XCTAssertEqual(depth, .target)
            XCTAssertEqual(account, Self.account)
            XCTAssertFalse(options.paginate)
        }
        for parentPinned in [false, true] {
            try Self.dbManager.removeAllRowsForTesting()
            var parent = rootItem.toItemMetadata(account: Self.account)
            parent.keepDownloaded = parentPinned
            try Self.dbManager.insertForTesting(parent)
            let previousReadCount = remote.readOperationCount

            let result = await Enumerator.readServerUrl(
                remoteFolder.remotePath, account: Self.account, remoteInterface: remote,
                dbManager: Self.dbManager, depth: .target, log: FileProviderLogMock()
            )

            XCTAssertNil(result.error)
            XCTAssertEqual(remote.readOperationCount, previousReadCount + 1)
            let metadata = try XCTUnwrap(result.metadatas?.first)
            let changes = try XCTUnwrap(result.changes)
            let created = try XCTUnwrap(changes.created.first)
            XCTAssertEqual(result.metadatas?.count, 1)
            XCTAssertEqual(changes.created.count, 1)
            XCTAssertTrue(changes.updated.isEmpty)
            XCTAssertTrue(changes.deleted.isEmpty)
            XCTAssertTrue(metadata.directory)
            XCTAssertEqual(metadata.keepDownloaded, parentPinned)
            XCTAssertFalse(metadata.downloaded)
            XCTAssertFalse(metadata.visitedDirectory)
            XCTAssertNil(metadata.lockToken)
            XCTAssertNil(metadata.fileProviderContentVersion)
            XCTAssertEqual(metadata.etag, remoteFolder.versionIdentifier)
            XCTAssertEqual(metadata.remotePath(), remoteFolder.remotePath)
            XCTAssertEqual(Self.dbManager.itemMetadata(ocId: metadata.ocId), metadata)
            XCTAssertEqual(created, metadata)
        }
    }

    func testTrashChangeEnumerationFailWhenNoTrashInCapabilities() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        XCTAssert(remoteInterface.capabilities.contains(##""undelete": true,"##))
        remoteInterface.capabilities =
            remoteInterface.capabilities.replacingOccurrences(of: ##""undelete": true,"##, with: "")

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .trashContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        do {
            try await observer.enumerateChanges()
            XCTFail("Item enumeration should have failed!")
        } catch {
            XCTAssertEqual((error as NSError?)?.code, NSFeatureUnsupportedError)
        }
    }

    func testRemoteLockFilesNotEnumerated() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)

        rootItem.children = [remoteFolder]
        remoteFolder.parent = rootItem

        let remoteLockFileItem = MockRemoteItem(
            identifier: "lock-file",
            name: "~$lock-file.docx",
            remotePath: Self.account.davFilesUrl + "/" + remoteFolder.name + "/~$lock-file.docx",
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        rootItem.children.append(remoteLockFileItem)
        remoteLockFileItem.parent = rootItem

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)
        try await observer.enumerateItems()
        XCTAssertEqual(observer.items.count, 2)
        XCTAssertFalse(
            observer.items.contains(where: { $0.itemIdentifier.rawValue == "lock-file" })
        )
    }

    /// Tests situation where we are enumerating files and we can no longer find the parent item
    /// in the database. So we need to simulate a situation where this takes place.
    func testCorrectEnumerateFileWithMissingParentInDb() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        var itemAMetadata = remoteItemA.toItemMetadata(account: Self.account)
        itemAMetadata.etag = "OLD"

        Self.dbManager.addItemMetadata(itemAMetadata)
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: remoteFolder.identifier))
        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: remoteItemA.identifier))

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(remoteItemA.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges()
        XCTAssertEqual(observer.changedItems.count, 2) // Must include the folder that was missing
        XCTAssertTrue(observer.deletedItemIdentifiers.isEmpty)

        let retrievedItemA = try XCTUnwrap(observer.changedItems.first(
            where: { $0.itemIdentifier.rawValue == remoteItemA.identifier }
        ))
        XCTAssertEqual(retrievedItemA.itemIdentifier.rawValue, remoteItemA.identifier)
        XCTAssertEqual(retrievedItemA.filename, remoteItemA.name)
        XCTAssertEqual(retrievedItemA.parentItemIdentifier.rawValue, remoteFolder.identifier)
        XCTAssertEqual(retrievedItemA.creationDate, remoteItemA.creationDate)
        XCTAssertEqual(
            Int(retrievedItemA.contentModificationDate??.timeIntervalSince1970 ?? 0),
            Int(remoteItemA.modificationDate.timeIntervalSince1970)
        )

        let storedItemAMaybe = await Item.storedItem(
            identifier: .init(remoteItemA.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let storedItemA = try XCTUnwrap(storedItemAMaybe)
        XCTAssertEqual(storedItemA.itemIdentifier.rawValue, remoteItemA.identifier)
        XCTAssertEqual(storedItemA.filename, remoteItemA.name)
        XCTAssertEqual(storedItemA.parentItemIdentifier.rawValue, remoteFolder.identifier)
        XCTAssertEqual(storedItemA.creationDate, remoteItemA.creationDate)
        XCTAssertEqual(
            Int(storedItemA.contentModificationDate?.timeIntervalSince1970 ?? 0),
            Int(remoteItemA.modificationDate.timeIntervalSince1970)
        )
    }

    func testFolderEnumerationPagesOneCompleteListing() async throws {
        remoteFolder.children = []
        for i in 0 ... 20 {
            let childItem = MockRemoteItem(
                identifier: "folderChild\(i)",
                name: "folderChild\(i).txt",
                remotePath: remoteFolder.remotePath + "/folderChild\(i).txt",
                directory: i % 5 == 0,
                account: Self.account.ncKitAccount,
                username: Self.account.username,
                userId: Self.account.id,
                serverUrl: Self.account.serverUrl
            )
            childItem.parent = remoteFolder
            remoteFolder.children.append(childItem)
        }

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.enumerateCallHandler = { [folderPath = remoteFolder.remotePath] path, depth, _, _, _, _, options, _ in
            XCTAssertEqual(path, folderPath)
            XCTAssertEqual(depth, .targetAndDirectChildren)
            XCTAssertFalse(options.paginate)
        }

        let oldEtag = "OLD"
        var folderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        folderMetadata.etag = oldEtag

        Self.dbManager.addItemMetadata(folderMetadata)
        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: remoteFolder.identifier))

        let pinnedChildren = [remoteFolder.children[1], remoteFolder.children[19]]
        for child in pinnedChildren {
            var metadata = child.toItemMetadata(account: Self.account)
            metadata.etag = oldEtag
            metadata.keepDownloaded = true
            Self.dbManager.addItemMetadata(metadata)
        }

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            pageSize: 5,
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)
        observer.suggestedPageSize = 4
        let initialPage = NSFileProviderPage.initialPageSortedByName as NSFileProviderPage
        try await observer.enumerateItemsPage(page: initialPage)
        XCTAssertEqual(observer.items.count, 4)
        XCTAssertNotNil(observer.page)
        XCTAssertEqual(remoteInterface.readOperationCount, 1)
        let childIds = remoteFolder.children.map(\.identifier)
        for childId in childIds {
            XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: childId), "The first Finder page must follow a complete listing.")
        }

        // Continuations keep the original listing even when the server changes between calls.
        remoteFolder.children.removeLast()
        while let page = observer.page {
            let previousCount = observer.items.count
            try await observer.enumerateItemsPage(page: page)
            XCTAssertLessThanOrEqual(observer.items.count - previousCount, observer.suggestedPageSize)
        }
        XCTAssertEqual(remoteInterface.readOperationCount, 1)
        XCTAssertEqual(observer.items.count, 22)
        XCTAssertEqual(Set(observer.items.map(\.itemIdentifier.rawValue)), Set([remoteFolder.identifier] + childIds))
        for child in pinnedChildren {
            XCTAssertEqual(Self.dbManager.itemMetadata(ocId: child.identifier)?.keepDownloaded, true)
            let item = observer.items.first { $0.itemIdentifier.rawValue == child.identifier } as? Item
            XCTAssertEqual(item?.contentPolicy, .downloadEagerlyAndKeepDownloaded)
        }
        let unpinnedChild = observer.items.first { $0.itemIdentifier.rawValue == childIds[2] } as? Item
        XCTAssertEqual(unpinnedChild?.contentPolicy, .inherited)
    }

    func testFolderEnumerationRejectsAnOlderContinuation() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        Self.dbManager.addItemMetadata(remoteFolder.toItemMetadata(account: Self.account))
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            pageSize: 1,
            log: FileProviderLogMock()
        )
        let first = MockEnumerationObserver(enumerator: enumerator)
        let newer = MockEnumerationObserver(enumerator: enumerator)
        let initialPage = NSFileProviderPage.initialPageSortedByName as NSFileProviderPage
        try await first.enumerateItemsPage(page: initialPage)
        let oldPage = try XCTUnwrap(first.page)
        try await newer.enumerateItemsPage(page: initialPage)

        do {
            try await first.enumerateItemsPage(page: oldPage)
            XCTFail("A continuation from an older listing must expire.")
        } catch {
            XCTAssertEqual((error as? NSFileProviderError)?.code, .pageExpired)
        }
        XCTAssertEqual(first.items.count, 1)
        XCTAssertEqual(remoteInterface.readOperationCount, 2)
    }

    func testFolderEnumerationRejectsDifferentDirectoryAtTheSamePath() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let original = remoteFolder.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(original)
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(original.ocId),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        remoteFolder.identifier = "replacement-folder"
        let observer = MockEnumerationObserver(enumerator: enumerator)
        let initialPage = NSFileProviderPage.initialPageSortedByName as NSFileProviderPage

        do {
            try await observer.enumerateItemsPage(page: initialPage)
            XCTFail("The enumerator must reject a listing for a different folder.")
        } catch {
            XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
        }

        XCTAssertTrue(observer.items.isEmpty)
        XCTAssertNil(observer.page)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: original.ocId), original)
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: remoteFolder.identifier))
        XCTAssertEqual(remoteInterface.readOperationCount, 1)
    }

    func testEmptyFolderPaginatedEnumeration() async throws {
        // 1. Setup: remoteFolder exists in the DB but has no children.
        // Ensure the folder itself is in the database, as the enumerator for a specific item
        // will try to fetch its metadata.
        remoteFolder.children = [] // Ensure it's empty for this test
        Self.dbManager.addItemMetadata(remoteFolder.toItemMetadata(account: Self.account))
        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: remoteFolder.identifier), "Folder metadata should be in DB for enumeration.")

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        // 2. Create enumerator for the empty folder with a specific pageSize.
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: NSFileProviderItemIdentifier(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            pageSize: 5, // Page size can be anything, as the folder is empty
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)

        // 3. Enumerate items.
        try await observer.enumerateItems()

        // 4. Assertions.
        // When enumerating a folder (even an empty one) with depth .targetAndDirectChildren,
        // the folder item itself should be returned.
        XCTAssertEqual(observer.items.count, 1, "Should enumerate nothing.")

        // For an empty folder, there's only one "page" of results (the folder itself).
        XCTAssertEqual(observer.observedPages.count, 1, "Should be one page call for an empty folder.")

        // Verify the folder's metadata in the database is up-to-date.
        // This ensures the enumeration process also updates the target item's metadata if necessary
        let dbFolderMetadata =
            try XCTUnwrap(Self.dbManager.itemMetadata(ocId: remoteFolder.identifier))
        XCTAssertEqual(
            dbFolderMetadata.etag,
            remoteFolder.versionIdentifier,
            "Folder ETag should be updated in DB if changed by enumeration."
        )
        let storedFolderItem = Item(
            metadata: dbFolderMetadata,
            parentItemIdentifier: .init(rootItem.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        // 0, not nil: the enumeration above read this folder, so the empty result is knowledge.
        let childItemCount = storedFolderItem.childItemCount as? Int
        XCTAssertEqual(childItemCount, remoteFolder.children.count)
    }

    func testFolderWithFewItemsPaginatedEnumeration() async throws {
        // 1. Setup: remoteFolder with 3 children (fewer than pageSize 5).
        // Add folder metadata to DB.
        remoteFolder.children = []
        for i in 0 ..< 3 {
            let childItem = MockRemoteItem(
                identifier: "fewItems-child\(i)",
                name: "child\(i).txt",
                remotePath: remoteFolder.remotePath + "/child\(i).txt",
                account: Self.account.ncKitAccount,
                username: Self.account.username,
                userId: Self.account.id,
                serverUrl: Self.account.serverUrl
            )
            childItem.parent = remoteFolder
            remoteFolder.children.append(childItem)
        }
        Self.dbManager.addItemMetadata(remoteFolder.toItemMetadata(account: Self.account))
        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: remoteFolder.identifier))

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        // 2. Create enumerator with pageSize > number of children.
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: NSFileProviderItemIdentifier(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            pageSize: 5,
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)

        // 3. Enumerate items.
        try await observer.enumerateItems()

        // 4. Assertions.
        // Expected items: 1 (folder itself) + 3 children = 3 items.
        XCTAssertEqual(observer.items.count, 4, "Should enumerate the folder and 3 children.")
        XCTAssertTrue(
            observer.items.contains(where: { $0.itemIdentifier.rawValue == remoteFolder.identifier }),
            "Folder itself should be enumerated."
        )
        for i in 0 ..< 3 {
            XCTAssertTrue(
                observer.items.contains(where: { $0.itemIdentifier.rawValue == "fewItems-child\(i)" }),
                "Child item fewItems-child\(i) should be enumerated."
            )
        }

        // All items fit on one page.
        XCTAssertEqual(
            observer.observedPages.count,
            1,
            "Should be one page call as all items fit in the first page."
        )

        // Verify folder metadata in DB.
        let dbFolderMetadata =
            try XCTUnwrap(Self.dbManager.itemMetadata(ocId: remoteFolder.identifier))
        XCTAssertEqual(dbFolderMetadata.etag, remoteFolder.versionIdentifier)
        // Ensure all children are also in the DB after enumeration
        for i in 0 ..< 3 {
            XCTAssertNotNil(
                Self.dbManager.itemMetadata(ocId: "fewItems-child\(i)"),
                "Child item fewItems-child\(i) metadata should be in DB."
            )
        }
    }

    func testVisitedDirectoryStatePreservedDuringUpdate() async throws {
        // This test verifies that visitedDirectory state is preserved when updating
        // existing folder metadata during enumeration, addressing the fix in FilesDatabaseManager
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        // Setup root container metadata in database (required for enumeration)
        Self.dbManager.addItemMetadata(rootItem.toItemMetadata(account: Self.account))

        // 1. Setup: Create a folder that has already been visited (visitedDirectory = true)
        var existingFolderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        existingFolderMetadata.visitedDirectory = true
        existingFolderMetadata.etag = "OLD_ETAG"
        Self.dbManager.addItemMetadata(existingFolderMetadata)

        // Verify initial state
        let initialMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: remoteFolder.identifier))
        XCTAssertTrue(initialMetadata.visitedDirectory, "Folder should initially be marked as visited")
        XCTAssertEqual(initialMetadata.etag, "OLD_ETAG")

        // 2. Act: Enumerate the folder, which will trigger an update
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)
        try await observer.enumerateItems()

        // 3. Assert: Verify that visitedDirectory state is preserved after update
        let updatedMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: remoteFolder.identifier))
        XCTAssertTrue(updatedMetadata.visitedDirectory,
                      "visitedDirectory state should be preserved during update")
        XCTAssertEqual(updatedMetadata.etag, remoteFolder.versionIdentifier,
                       "ETag should be updated to new value")
        XCTAssertNotEqual(updatedMetadata.etag, "OLD_ETAG",
                          "ETag should have changed from old value")
    }

    func testVisitedDirectorySetDuringDirectoryRead() async throws {
        // This test verifies that visitedDirectory is correctly set to true
        // when a directory is the target of a depth-1 read operation
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        // Setup root container metadata in database (required for enumeration)
        Self.dbManager.addItemMetadata(rootItem.toItemMetadata(account: Self.account))

        // 1. Setup: Create a new folder that hasn't been visited yet
        var newFolderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        newFolderMetadata.visitedDirectory = false
        newFolderMetadata.keepDownloaded = true
        newFolderMetadata.etag = "INITIAL_ETAG"
        Self.dbManager.addItemMetadata(newFolderMetadata)

        // Verify initial state
        let initialMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: remoteFolder.identifier))
        XCTAssertFalse(initialMetadata.visitedDirectory, "Folder should initially not be marked as visited")

        // 2. Act: Enumerate the folder (depth-1 read)
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)
        try await observer.enumerateItems()

        // 3. Assert: Verify that visitedDirectory is now set to true
        let updatedMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: remoteFolder.identifier))
        XCTAssertTrue(updatedMetadata.visitedDirectory,
                      "visitedDirectory should be set to true after directory enumeration")
        XCTAssertTrue(updatedMetadata.keepDownloaded)
        XCTAssertEqual(updatedMetadata.etag, remoteFolder.versionIdentifier,
                       "ETag should be updated")
    }

    func testVisitedDirectoryStateInWorkingSet() async throws {
        // This test verifies that folders marked as visitedDirectory appear in working set
        // and that the state is preserved correctly across operations
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        // Setup root container metadata in database (required for enumeration)
        Self.dbManager.addItemMetadata(rootItem.toItemMetadata(account: Self.account))

        // 1. Setup: Create folders with different visited states
        var visitedFolder = remoteFolder.toItemMetadata(account: Self.account)
        visitedFolder.visitedDirectory = true
        visitedFolder.downloaded = false // Not downloaded, but visited
        Self.dbManager.addItemMetadata(visitedFolder)

        var notVisitedFolder = MockRemoteItem(
            identifier: "notVisitedFolder",
            versionIdentifier: "V1",
            name: "NotVisitedFolder",
            remotePath: Self.account.davFilesUrl + "/NotVisitedFolder",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        ).toItemMetadata(account: Self.account)
        notVisitedFolder.visitedDirectory = false
        notVisitedFolder.downloaded = false
        Self.dbManager.addItemMetadata(notVisitedFolder)

        // 2. Act: Enumerate working set
        let workingSetEnumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let workingSetObserver = MockEnumerationObserver(enumerator: workingSetEnumerator)
        try await workingSetObserver.enumerateItems()

        // 3. Assert: Only visited folder should be in working set
        let workingSetIds = Set(workingSetObserver.items.map(\.itemIdentifier.rawValue))
        XCTAssertTrue(workingSetIds.contains(visitedFolder.ocId),
                      "Visited folder should be in working set")
        XCTAssertFalse(workingSetIds.contains(notVisitedFolder.ocId),
                       "Non-visited folder should not be in working set")

        // 4. Act: Now enumerate the not-visited folder to make it visited
        // Add the not-visited folder to the remote structure for enumeration
        let notVisitedRemoteFolder = MockRemoteItem(
            identifier: notVisitedFolder.ocId,
            versionIdentifier: "V2",
            name: notVisitedFolder.fileName,
            remotePath: notVisitedFolder.serverUrl + "/" + notVisitedFolder.fileName,
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        rootItem.children.append(notVisitedRemoteFolder)
        notVisitedRemoteFolder.parent = rootItem

        let folderEnumerator = try Enumerator(
            enumeratedItemIdentifier: .init(notVisitedFolder.ocId),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let folderObserver = MockEnumerationObserver(enumerator: folderEnumerator)
        try await folderObserver.enumerateItems()

        // 5. Assert: Verify the folder is now marked as visited
        let updatedNotVisitedMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: notVisitedFolder.ocId))
        XCTAssertTrue(updatedNotVisitedMetadata.visitedDirectory,
                      "Folder should now be marked as visited after enumeration")

        // 6. Act: Enumerate working set again
        let workingSetEnumerator2 = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let workingSetObserver2 = MockEnumerationObserver(enumerator: workingSetEnumerator2)
        try await workingSetObserver2.enumerateItems()

        // 7. Assert: Both folders should now be in working set
        let workingSetIds2 = Set(workingSetObserver2.items.map(\.itemIdentifier.rawValue))
        XCTAssertTrue(workingSetIds2.contains(visitedFolder.ocId),
                      "Original visited folder should still be in working set")
        XCTAssertTrue(workingSetIds2.contains(notVisitedFolder.ocId),
                      "Newly visited folder should now be in working set")
    }

    // MARK: - Local pagination

    func testFolderEnumerationUsesDefaultLocalPageSize() async throws {
        // Setup a folder with children
        remoteFolder.children = []
        for i in 0 ..< 10 {
            let childItem = MockRemoteItem(
                identifier: "oldServerChild\(i)",
                name: "file_\(i).txt",
                remotePath: Self.account.davFilesUrl + "/folder/file_\(i).txt",
                data: Data(repeating: UInt8(i % 256), count: 50),
                account: Self.account.ncKitAccount,
                username: Self.account.username,
                userId: Self.account.id,
                serverUrl: Self.account.serverUrl
            )
            childItem.parent = remoteFolder
            remoteFolder.children.append(childItem)
        }

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        Self.dbManager.addItemMetadata(remoteFolder.toItemMetadata(account: Self.account))

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            pageSize: 5,
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)
        try await observer.enumerateItems()

        XCTAssertEqual(observer.items.count, 11)
        XCTAssertEqual(observer.observedPages.count, 3)
        XCTAssertEqual(remoteInterface.readOperationCount, 1)

        // Verify all items are in database
        for i in 0 ..< 10 {
            XCTAssertNotNil(
                Self.dbManager.itemMetadata(ocId: "oldServerChild\(i)"),
                "Child item oldServerChild\(i) should be in the database."
            )
        }
    }

    func testLockChangeDetectedByRemoteStateComparison() {
        var local = SendableItemMetadata(
            ocId: "file1",
            account: Self.account.ncKitAccount,
            classFile: "",
            contentType: "",
            creationDate: Date(),
            directory: false,
            e2eEncrypted: false,
            etag: "v1",
            fileId: "file1",
            fileName: "file.txt",
            fileNameView: "file.txt",
            ownerId: "",
            ownerDisplayName: "",
            path: "",
            serverUrl: Self.account.davFilesUrl,
            size: 0,
            urlBase: Self.account.serverUrl,
            user: Self.account.username,
            userId: Self.account.id
        )
        var remote = local

        XCTAssertTrue(local.isInSameDatabaseStoreableRemoteState(remote))

        remote.lock = true
        XCTAssertFalse(
            local.isInSameDatabaseStoreableRemoteState(remote),
            "A lock state change must be detected as a remote state difference"
        )

        local.lock = true
        XCTAssertTrue(local.isInSameDatabaseStoreableRemoteState(remote))
    }

    func testLockTokenPreservedDuringTargetDepthRead() async throws {
        let remoteFile = MockRemoteItem(
            identifier: "lockTokenTestFile",
            versionIdentifier: "V1",
            name: "lockTokenTestFile.txt",
            remotePath: Self.account.davFilesUrl + "/lockTokenTestFile.txt",
            locked: true,
            lockOwner: Self.account.username,
            lockTimeOut: Date.now.advanced(by: 1_000_000),
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )

        rootItem.children = [remoteFile]
        remoteFile.parent = rootItem

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        var fileMetadata = remoteFile.toItemMetadata(account: Self.account)
        fileMetadata.lockToken = "local-lock-token-123"
        fileMetadata.downloaded = true
        Self.dbManager.addItemMetadata(fileMetadata)

        let readResult = await Enumerator.readServerUrl(
            Self.account.davFilesUrl + "/lockTokenTestFile.txt",
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            depth: .target,
            log: FileProviderLogMock()
        )

        XCTAssertNil(readResult.error)

        let postRead = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "lockTokenTestFile"))
        XCTAssertEqual(
            postRead.lockToken,
            "local-lock-token-123",
            "lockToken must be preserved across target-depth reads"
        )
    }

    func testNewFileInheritsItsParentsPinDuringTargetDepthRead() async {
        let remoteFolder = MockRemoteItem(
            identifier: "pinnedFolder",
            name: "pinnedFolder",
            remotePath: Self.account.davFilesUrl + "/pinnedFolder",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        let remoteFile = MockRemoteItem(
            identifier: "newFileInPinnedFolder",
            name: "new.txt",
            remotePath: remoteFolder.remotePath + "/new.txt",
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )

        rootItem.children = [remoteFolder]
        remoteFolder.parent = rootItem
        remoteFolder.children = [remoteFile]
        remoteFile.parent = remoteFolder

        var folderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        folderMetadata.keepDownloaded = true
        Self.dbManager.addItemMetadata(folderMetadata)

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let readResult = await Enumerator.readServerUrl(
            remoteFile.remotePath,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            depth: .target,
            log: FileProviderLogMock()
        )

        XCTAssertNil(readResult.error)
        XCTAssertEqual(readResult.changes?.created.map(\.ocId), ["newFileInPinnedFolder"])
        XCTAssertEqual(readResult.changes?.updated.isEmpty, true)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: "newFileInPinnedFolder")?.keepDownloaded, true, "A new file read on its own must inherit its parent's pin.")
    }

    // MARK: - Batched enumeration (nextcloud/desktop #10266: >20000 items in one batch crash)

    /// Seed `count` materialised files directly under the root, present unchanged on the server, all
    /// synced just now so both the working-set scan and the pending-changes re-derivation report them.
    @discardableResult
    private func seedMaterialisedWorkingSetFiles(count: Int, syncTime: Date) -> Set<String> {
        for directory in [rootItem!, remoteFolder!] {
            var metadata = directory.toNKFile().toItemMetadata()
            metadata.syncTime = .distantPast
            Self.dbManager.addItemMetadata(metadata)
        }

        var expectedOcIds = Set<String>()
        for i in 0 ..< count {
            let item = MockRemoteItem(
                identifier: "wsItem\(i)",
                name: "wsItem\(i).txt",
                remotePath: Self.account.davFilesUrl + "/wsItem\(i).txt",
                account: Self.account.ncKitAccount,
                username: Self.account.username,
                userId: Self.account.id,
                serverUrl: Self.account.serverUrl
            )
            item.parent = rootItem
            rootItem.children.append(item)

            var metadata = item.toItemMetadata(account: Self.account)
            metadata.downloaded = true // materialised
            metadata.syncTime = syncTime
            Self.dbManager.addItemMetadata(metadata)
            expectedOcIds.insert(metadata.ocId)
        }
        return expectedOcIds
    }

    func testWorkingSetChangesDeliveredInBatchesRespectingSuggestedBatchSize() async throws {
        // The crash this fixes: the working-set change set was reported in a single batch, which the
        // framework rejects past 100× the suggested size (≈20000). It must now be split into batches no
        // larger than the suggested size, with no change dropped or duplicated, and without re-running the
        // destructive scan on the framework's moreComing re-invocations.

        let anchorDate = Date().addingTimeInterval(-300)
        let anchor = Enumerator.syncAnchor(at: anchorDate, storeIdentity: Self.dbManager.storeIdentity)
        let itemCount = 10
        let batchSize = 3

        let expectedOcIds = seedMaterialisedWorkingSetFiles(count: itemCount, syncTime: Date())

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        observer.suggestedBatchSize = batchSize

        try await observer.enumerateChanges(from: anchor)

        XCTAssertNil(observer.error, "Enumeration should complete without error.")

        // Every change delivered exactly once, none dropped, none duplicated.
        let reportedOcIds = observer.changedItems.map(\.itemIdentifier.rawValue)
        XCTAssertEqual(reportedOcIds.count, itemCount, "No change should be duplicated across batches.")
        XCTAssertEqual(Set(reportedOcIds), expectedOcIds, "Every change must be delivered across the batches.")

        // Split into more than one batch.
        XCTAssertGreaterThan(observer.finishes.count, 1, "A change set larger than the batch size must be split.")

        // No batch exceeds the suggested size — this is what keeps the framework from asserting.
        var previousTotal = 0
        for total in observer.reportedCountsAtFinish {
            XCTAssertLessThanOrEqual(total - previousTotal, batchSize, "No single batch may exceed the suggested batch size.")
            previousTotal = total
        }

        // Intermediate batches use distinct continuation anchors; only the final batch advances the sync point.
        let intermediateAnchors = observer.finishes.dropLast().map(\.anchor.rawValue)
        for finish in observer.finishes.dropLast() {
            XCTAssertTrue(finish.moreComing, "Non-final batches must report moreComing == true.")
            XCTAssertNotEqual(finish.anchor.rawValue, anchor.rawValue, "Intermediate batches must return a continuation anchor.")
        }
        XCTAssertEqual(Set(intermediateAnchors).count, intermediateAnchors.count, "Continuation anchors must be unique.")
        let finalFinish = try XCTUnwrap(observer.finishes.last)
        XCTAssertFalse(finalFinish.moreComing, "The final batch must report moreComing == false.")
        XCTAssertNotEqual(finalFinish.anchor.rawValue, anchor.rawValue, "The final batch must advance the working-set sync anchor.")

        XCTAssertEqual(
            remoteInterface.readOperationCount,
            1,
            "Continuation batches must reuse the complete working-set folder listing."
        )
    }

    /// Run one working-set change request on a fresh enumerator from `anchor` and wait until it finished or failed.
    private func enumerateWorkingSetChanges(from anchor: NSFileProviderSyncAnchor, remoteInterface: MockRemoteInterface, batchSize: Int = 2) async throws -> MockChangeObserver {
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        observer.suggestedBatchSize = batchSize
        enumerator.enumerateChanges(for: observer, from: anchor)

        for _ in 0 ..< 5000 {
            if !observer.finishes.isEmpty || observer.error != nil {
                break
            }
            try await Task.sleep(nanoseconds: 1_000_000)
        }

        return observer
    }

    /// Deliver the first of three working-set batches and wait for its acknowledgement, so the stored session waits at the returned continuation anchor.
    private func deliverFirstWorkingSetBatch(remoteInterface: MockRemoteInterface) async throws -> (anchor: NSFileProviderSyncAnchor, key: String) {
        let anchor = Enumerator.syncAnchor(at: Date().addingTimeInterval(-300), storeIdentity: Self.dbManager.storeIdentity)
        _ = seedMaterialisedWorkingSetFiles(count: 6, syncTime: Date())

        let firstObserver = try await enumerateWorkingSetChanges(from: anchor, remoteInterface: remoteInterface)

        XCTAssertNil(firstObserver.error)
        let firstFinish = try XCTUnwrap(firstObserver.finishes.first)
        XCTAssertTrue(firstFinish.moreComing)

        // The acknowledgement runs after the finish; wait until the session points at the continuation.
        let continuationKey = try XCTUnwrap(String(data: firstFinish.anchor.rawValue, encoding: .utf8))
        for _ in 0 ..< 5000 {
            if try Self.dbManager.changeDeliverySession(forContinuationKey: continuationKey, containerKey: NSFileProviderItemIdentifier.workingSet.rawValue)?.currentAnchorKey == continuationKey {
                break
            }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        let session = try XCTUnwrap(try Self.dbManager.changeDeliverySession(forContinuationKey: continuationKey, containerKey: NSFileProviderItemIdentifier.workingSet.rawValue))
        XCTAssertEqual(session.nextSequence, 2)

        return (firstFinish.anchor, continuationKey)
    }

    func testWorkingSetContinuationFinishesWithAnErrorWhenStoredChangesCannotBeRead() async throws {
        // After an intermediate batch was acknowledged, the next batch is read from the stored session. If
        // that read fails, the enumeration must end with an error and keep the session, not finish on an
        // empty batch and acknowledge the changes which were never delivered.
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let continuation = try await deliverFirstWorkingSetBatch(remoteInterface: remoteInterface)

        try Self.dbManager.breakTableForTesting(ChangeDeliveryItemRecord.databaseTableName)
        defer { Self.dbManager.recreateTablesForTesting() }

        let nextObserver = try await enumerateWorkingSetChanges(from: continuation.anchor, remoteInterface: remoteInterface)

        XCTAssertEqual((nextObserver.error as? NSError)?.code, NSFileProviderError.cannotSynchronize.rawValue)
        XCTAssertTrue(nextObserver.finishes.isEmpty, "An unreadable batch must not be reported as finished.")
        XCTAssertTrue(nextObserver.changedItems.isEmpty)
        let keptSession = try XCTUnwrap(try Self.dbManager.changeDeliverySession(forContinuationKey: continuation.key, containerKey: NSFileProviderItemIdentifier.workingSet.rawValue))
        XCTAssertEqual(keptSession.nextSequence, 2, "The session still waits at the undelivered changes.")
    }

    func testWorkingSetContinuationFinishesWithAnErrorWhenTheStoredSessionCannotBeRead() async throws {
        // A continuation anchor whose session cannot be read must not pass for an unknown anchor: the
        // enumeration would then expire the anchor or derive the changes anew and drop the stored remainder.
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let continuation = try await deliverFirstWorkingSetBatch(remoteInterface: remoteInterface)
        let readsBefore = remoteInterface.readOperationCount

        try Self.dbManager.breakTableForTesting(ChangeDeliverySessionRecord.databaseTableName)
        defer { Self.dbManager.recreateTablesForTesting() }

        let nextObserver = try await enumerateWorkingSetChanges(from: continuation.anchor, remoteInterface: remoteInterface)

        XCTAssertEqual((nextObserver.error as? NSError)?.code, NSFileProviderError.cannotSynchronize.rawValue)
        XCTAssertTrue(nextObserver.finishes.isEmpty)
        XCTAssertTrue(nextObserver.changedItems.isEmpty)
        XCTAssertEqual(remoteInterface.readOperationCount, readsBefore, "Nothing is derived while the stored session cannot be read.")
    }

    func testWorkingSetChangesFinishWithAnErrorWhenTheStoredSessionCannotBeRead() async throws {
        // A failed read of the stored session must not pass for "no session": the enumeration would then
        // derive the changes anew and finish on the current anchor without ever delivering them.
        let anchor = Enumerator.syncAnchor(at: Date().addingTimeInterval(-300), storeIdentity: Self.dbManager.storeIdentity)
        _ = seedMaterialisedWorkingSetFiles(count: 6, syncTime: Date())
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        try Self.dbManager.breakTableForTesting(ChangeDeliverySessionRecord.databaseTableName)
        defer { Self.dbManager.recreateTablesForTesting() }

        let observer = try await enumerateWorkingSetChanges(from: anchor, remoteInterface: remoteInterface)

        XCTAssertEqual((observer.error as? NSError)?.code, NSFileProviderError.cannotSynchronize.rawValue)
        XCTAssertTrue(observer.finishes.isEmpty, "Finishing on the current anchor would lose the changes.")
        XCTAssertTrue(observer.changedItems.isEmpty)
        XCTAssertEqual(remoteInterface.readOperationCount, 0, "Nothing is derived while the stored session cannot be read.")
    }

    func testWorkingSetChangesResumeAcrossNewEnumeratorInstances() async throws {
        // fileproviderd may invalidate the enumerator after an intermediate batch. The continuation must
        // therefore resume from durable state when the next request is handled by a new Enumerator.

        let anchor = Enumerator.syncAnchor(at: Date().addingTimeInterval(-300), storeIdentity: Self.dbManager.storeIdentity)
        let itemCount = 10
        let batchSize = 3
        let expectedOcIds = seedMaterialisedWorkingSetFiles(count: itemCount, syncTime: Date())
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        let firstEnumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let firstObserver = MockChangeObserver(enumerator: firstEnumerator)
        firstObserver.suggestedBatchSize = batchSize
        firstEnumerator.enumerateChanges(for: firstObserver, from: anchor)

        for _ in 0 ..< 5000 {
            if !firstObserver.finishes.isEmpty || firstObserver.error != nil {
                break
            }
            try await Task.sleep(nanoseconds: 1_000_000)
        }

        XCTAssertNil(firstObserver.error)
        let firstFinish = try XCTUnwrap(firstObserver.finishes.first)
        XCTAssertTrue(firstFinish.moreComing)

        var reportedOcIds = firstObserver.changedItems.map(\.itemIdentifier.rawValue)
        var currentAnchor = firstFinish.anchor
        var continuationAnchors = Set<Data>([currentAnchor.rawValue])
        var batchCount = 1
        var moreComing = firstFinish.moreComing

        while moreComing, batchCount < 10 {
            let nextEnumerator = try Enumerator(
                enumeratedItemIdentifier: .workingSet,
                account: Self.account,
                remoteInterface: remoteInterface,
                dbManager: Self.dbManager,
                log: FileProviderLogMock()
            )
            let nextObserver = MockChangeObserver(enumerator: nextEnumerator)
            nextObserver.suggestedBatchSize = batchSize
            nextEnumerator.enumerateChanges(for: nextObserver, from: currentAnchor)

            for _ in 0 ..< 5000 {
                if !nextObserver.finishes.isEmpty || nextObserver.error != nil {
                    break
                }
                try await Task.sleep(nanoseconds: 1_000_000)
            }

            XCTAssertNil(nextObserver.error)
            let finish = try XCTUnwrap(nextObserver.finishes.first)
            reportedOcIds += nextObserver.changedItems.map(\.itemIdentifier.rawValue)
            XCTAssertTrue(
                continuationAnchors.insert(finish.anchor.rawValue).inserted,
                "Each intermediate continuation must identify a distinct durable cursor."
            )
            currentAnchor = finish.anchor
            batchCount += 1
            moreComing = finish.moreComing
        }

        XCTAssertEqual(batchCount, 4, "Ten items with a batch size of three require four batches.")
        XCTAssertEqual(reportedOcIds.count, itemCount)
        XCTAssertEqual(Set(reportedOcIds), expectedOcIds)
        XCTAssertNotEqual(currentAnchor.rawValue, anchor.rawValue)
        XCTAssertEqual(
            remoteInterface.readOperationCount,
            1,
            "New enumerator instances must reuse the persisted snapshot."
        )
    }

    func testWorkingSetChangesReportSingleBatchWhenUnderCap() async throws {
        // With no system suggestion the default batch size applies, so a small change set is delivered in
        // exactly one batch — preserving the pre-existing single-batch behaviour and the final anchor.

        let anchorDate = Date().addingTimeInterval(-300)
        let anchor = Enumerator.syncAnchor(at: anchorDate, storeIdentity: Self.dbManager.storeIdentity)
        let expectedOcIds = seedMaterialisedWorkingSetFiles(count: 3, syncTime: Date())

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)

        try await observer.enumerateChanges(from: anchor)

        XCTAssertNil(observer.error)
        XCTAssertEqual(Set(observer.changedItems.map(\.itemIdentifier.rawValue)), expectedOcIds)
        XCTAssertEqual(observer.finishes.count, 1, "A change set under the cap must be a single batch.")
        XCTAssertEqual(observer.finishes.first?.moreComing, false)
    }

    func testWorkingSetChangesEmptyReportsSingleFinalBatch() async throws {
        // No materialised items, no changes: exactly one finish, moreComing == false, advancing the anchor.

        let anchor = Enumerator.syncAnchor(at: Date().addingTimeInterval(-300), storeIdentity: Self.dbManager.storeIdentity)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)

        try await observer.enumerateChanges(from: anchor)

        XCTAssertNil(observer.error)
        XCTAssertTrue(observer.changedItems.isEmpty)
        XCTAssertTrue(observer.deletedItemIdentifiers.isEmpty)
        XCTAssertEqual(observer.finishes.count, 1)
        XCTAssertEqual(observer.finishes.first?.moreComing, false)
    }

    func testWorkingSetItemsArePaginatedUnderSuggestedPageSize() async throws {
        // The working-set item enumeration read all materialised items in a single page. It must now be
        // paged under the suggested page size, delivering every item exactly once across the pages.

        let itemCount = 7
        let expectedOcIds = seedMaterialisedWorkingSetFiles(count: itemCount, syncTime: Date())

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: MockRemoteInterface(account: Self.account, rootItem: rootItem),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)
        observer.suggestedPageSize = 2

        try await observer.enumerateItems()

        XCTAssertNil(observer.error)
        let reportedOcIds = observer.items.map(\.itemIdentifier.rawValue)
        XCTAssertEqual(reportedOcIds.count, itemCount, "No item should be duplicated across pages.")
        XCTAssertEqual(Set(reportedOcIds), expectedOcIds, "Every materialised item must be delivered across the pages.")
        XCTAssertGreaterThan(observer.observedPages.count, 1, "A materialised set larger than the page size must be paged.")
        for page in observer.observedPages {
            XCTAssertLessThanOrEqual(page.rawValue.count, 500, "Continuation pages must stay within the 500-byte limit.")
        }
    }

    func testContainerChangesDeliveredInBatches() async throws {
        // A regular container's change set must also batch under the suggested size.

        // Folder known locally (unchanged etag) with several brand-new children on the server.
        var folderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        folderMetadata.downloaded = true
        Self.dbManager.addItemMetadata(folderMetadata)

        let childCount = 8
        let batchSize = 3
        remoteFolder.children = []
        var expectedChildIds = Set<String>()
        for i in 0 ..< childCount {
            let child = MockRemoteItem(
                identifier: "newChild\(i)",
                name: "newChild\(i).txt",
                remotePath: Self.account.davFilesUrl + "/folder/newChild\(i).txt",
                account: Self.account.ncKitAccount,
                username: Self.account.username,
                userId: Self.account.id,
                serverUrl: Self.account.serverUrl
            )
            child.parent = remoteFolder
            remoteFolder.children.append(child)
            expectedChildIds.insert(child.identifier)
        }

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: MockRemoteInterface(account: Self.account, rootItem: rootItem),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        observer.suggestedBatchSize = batchSize

        try await observer.enumerateChanges()

        XCTAssertNil(observer.error)

        // Every new child reported.
        let reportedIds = Set(observer.changedItems.map(\.itemIdentifier.rawValue))
        XCTAssertTrue(reportedIds.isSuperset(of: expectedChildIds), "Every new child must be reported.")

        // Split into batches, none exceeding the cap.
        XCTAssertGreaterThan(observer.finishes.count, 1, "A container change set larger than the batch size must be split.")
        var previousTotal = 0
        for total in observer.reportedCountsAtFinish {
            XCTAssertLessThanOrEqual(total - previousTotal, batchSize, "No container-change batch may exceed the suggested batch size.")
            previousTotal = total
        }
        XCTAssertEqual(observer.finishes.last?.moreComing, false)
    }

    func testWorkingSetChangesBatchMixingUpdatesAndDeletions() async throws {
        // An overflowing change set containing BOTH updates and deletions: exercises takeBatch's combined
        // update+delete budget, deletions landing in later batches, and the per-batch hard-removal of
        // delivered deletions across batch boundaries.

        let anchorDate = Date().addingTimeInterval(-300)
        let anchor = Enumerator.syncAnchor(at: anchorDate, storeIdentity: Self.dbManager.storeIdentity)
        let now = Date()
        let batchSize = 3

        // Updates: materialised files present unchanged on the server.
        let expectedUpdated = seedMaterialisedWorkingSetFiles(count: 4, syncTime: now)

        // Deletions: materialised files soft-deleted in the DB after the anchor. The scan skips deleted
        // rows, so these surface only via pendingWorkingSetChanges; they need not exist on the server.
        var expectedDeleted = Set<String>()
        for i in 0 ..< 4 {
            let item = MockRemoteItem(
                identifier: "wsDel\(i)",
                name: "wsDel\(i).txt",
                remotePath: Self.account.davFilesUrl + "/wsDel\(i).txt",
                account: Self.account.ncKitAccount,
                username: Self.account.username,
                userId: Self.account.id,
                serverUrl: Self.account.serverUrl
            )
            var metadata = item.toItemMetadata(account: Self.account)
            metadata.downloaded = true // materialised
            metadata.deleted = true
            metadata.syncTime = now
            Self.dbManager.addItemMetadata(metadata)
            expectedDeleted.insert(metadata.ocId)
        }

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: MockRemoteInterface(account: Self.account, rootItem: rootItem),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        observer.suggestedBatchSize = batchSize

        try await observer.enumerateChanges(from: anchor)

        XCTAssertNil(observer.error)

        // Updates and deletions both delivered in full, exactly once.
        XCTAssertEqual(Set(observer.changedItems.map(\.itemIdentifier.rawValue)), expectedUpdated)
        XCTAssertEqual(observer.changedItems.count, expectedUpdated.count, "No update duplicated across batches.")
        XCTAssertEqual(Set(observer.deletedItemIdentifiers.map(\.rawValue)), expectedDeleted)
        XCTAssertEqual(observer.deletedItemIdentifiers.count, expectedDeleted.count, "No deletion duplicated across batches.")

        // Split into batches, each within the cap (combined updates + deletions).
        XCTAssertGreaterThan(observer.finishes.count, 1)
        var previousTotal = 0
        for total in observer.reportedCountsAtFinish {
            XCTAssertLessThanOrEqual(total - previousTotal, batchSize, "No batch may exceed the cap, counting updates and deletions together.")
            previousTotal = total
        }

        // Every delivered deletion's row is hard-removed across batch boundaries.
        let deletedOcIds = expectedDeleted
        await waitForAcknowledgement("Delivered deletions are hard-removed.") {
            deletedOcIds.allSatisfy { Self.dbManager.itemMetadata(ocId: $0) == nil }
        }

        // Anchors stay within the framework's 500-byte page/anchor limit.
        for finish in observer.finishes {
            XCTAssertLessThanOrEqual(finish.anchor.rawValue.count, 500, "Sync anchors must stay under the 500-byte limit.")
        }
    }

    func testEffectiveBatchSizeClampsAndFallsBack() throws {
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: MockRemoteInterface(account: Self.account),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        XCTAssertEqual(enumerator.effectiveBatchSize(suggested: nil), 1000, "Unset falls back to the default.")
        XCTAssertEqual(enumerator.effectiveBatchSize(suggested: 0), 1000, "Zero falls back to the default.")
        XCTAssertEqual(enumerator.effectiveBatchSize(suggested: -5), 1000, "Negative falls back to the default.")
        XCTAssertEqual(enumerator.effectiveBatchSize(suggested: 200), 200, "A sane suggestion is honoured verbatim.")
        XCTAssertEqual(enumerator.effectiveBatchSize(suggested: 99999), 4000, "A huge suggestion is clamped below the framework ceiling.")
    }

    func testTrashChangesDeliveredInBatches() async throws {
        // A large permanent purge of trash items must batch its deletions under the suggested size.

        let remoteInterface = MockRemoteInterface(
            account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem
        )
        // Remote trash empty → every local trash row is orphaned (permanently deleted remotely).
        rootTrashItem.children = []

        let trashCount = 8
        let batchSize = 3
        var expectedOcIds = Set<String>()
        for i in 0 ..< trashCount {
            let item = MockRemoteItem(
                identifier: "trashBatch\(i)",
                name: "trashBatch\(i).txt",
                remotePath: Self.account.trashUrl + "/trashBatch\(i).txt",
                data: Data(repeating: 1, count: 8),
                account: Self.account.ncKitAccount,
                username: Self.account.username,
                userId: Self.account.id,
                serverUrl: Self.account.serverUrl
            )
            let metadata = item.toNKTrash().toItemMetadata(account: Self.account)
            Self.dbManager.addItemMetadata(metadata)
            expectedOcIds.insert(metadata.ocId)
        }

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .trashContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        observer.suggestedBatchSize = batchSize

        try await observer.enumerateChanges()

        XCTAssertNil(observer.error)
        XCTAssertTrue(observer.changedItems.isEmpty, "Trash reports only deletions.")
        XCTAssertEqual(Set(observer.deletedItemIdentifiers.map(\.rawValue)), expectedOcIds, "Every orphan must be reported.")
        XCTAssertEqual(observer.deletedItemIdentifiers.count, trashCount, "No orphan duplicated across batches.")

        XCTAssertGreaterThan(observer.finishes.count, 1, "A large purge must be split into batches.")
        var previousTotal = 0
        for total in observer.reportedCountsAtFinish {
            XCTAssertLessThanOrEqual(total - previousTotal, batchSize, "No trash batch may exceed the suggested batch size.")
            previousTotal = total
        }
        XCTAssertEqual(observer.finishes.last?.moreComing, false)

        // Delivered orphans are soft-deleted.
        let orphanOcIds = expectedOcIds
        await waitForAcknowledgement("Delivered trash orphans are soft-deleted.") {
            orphanOcIds.allSatisfy { Self.dbManager.itemMetadata(ocId: $0)?.deleted == true }
        }
    }

    ///
    /// Wait for database state which the enumerator writes when it acknowledges a batch. That happens only after
    /// the observer received the batch, so it can still be pending when `enumerateChanges()` returns.
    ///
    private func waitForAcknowledgement(_ description: String, _ condition: @escaping @Sendable () -> Bool) async {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: NSObject())
        expectation.expectationDescription = description
        await fulfillment(of: [expectation], timeout: Self.acknowledgementTimeout)
    }
}
