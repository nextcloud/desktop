//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import os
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
        XCTAssertEqual(observer.items.count, 1)

        let retrievedFolderItem = try XCTUnwrap(observer.items.first)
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

    func testReadServerUrlFollowUpPagination() async throws {
        // 1. Arrange: Setup a folder with enough children to require multiple pages.
        remoteFolder.children = []
        for i in 0 ..< 10 {
            let childItem = MockRemoteItem(
                identifier: "folderChild\(i)",
                name: "folderChild\(i).txt",
                remotePath: Self.account.davFilesUrl + "/folder/folderChild\(i).txt",
                account: Self.account.ncKitAccount,
                username: Self.account.username,
                userId: Self.account.id,
                serverUrl: Self.account.serverUrl
            )
            childItem.parent = remoteFolder
            remoteFolder.children.append(childItem)
        }

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, pagination: true)

        // Pre-populate the folder's metadata with an old etag to verify it gets updated
        // on the initial call.
        let oldEtag = "OLD_ETAG"
        var folderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        folderMetadata.etag = oldEtag
        Self.dbManager.addItemMetadata(folderMetadata)

        // --- Scenario A: Initial Paginated Request (isFollowUpPaginatedRequest == false) ---

        // 2. Act: Call readServerUrl for the first page.
        let initialReadResult = await Enumerator.readServerUrl(
            remoteFolder.remotePath,
            pageSettings: (page: nil, index: 0, size: 5), // index is 0
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let initialMetadatas = initialReadResult.metadatas
        let initialNextPage = initialReadResult.nextPage
        let initialError = initialReadResult.error

        // 3. Assert: Verify the initial request's behavior.
        XCTAssertNil(initialError)
        XCTAssertNotNil(initialNextPage, "Should receive a next page token for the initial request")

        // The first request for a folder returns the folder itself plus the first page of children.
        XCTAssertEqual(
            initialMetadatas?.count,
            4,
            """
            Should get target + first page of children,
            but the target should not be included in the first page,
            so count is (4).
            """
        )

        XCTAssertFalse(initialMetadatas?.contains(where: { $0.ocId == remoteFolder.identifier }) ?? false, "The folder itself should not be in the initial results.")

        // The logic inside `if !isFollowUpPaginatedRequest` should have run,
        // updating the folder's metadata.
        let updatedFolderMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: remoteFolder.identifier))
        XCTAssertNotEqual(updatedFolderMetadata.etag, oldEtag, "The folder's etag should have been updated.")
        XCTAssertEqual(updatedFolderMetadata.etag, remoteFolder.versionIdentifier)

        // --- Scenario B: Follow-up Paginated Request (isFollowUpPaginatedRequest == true) ---

        // 4. Act: Call readServerUrl for the second page using the received page token.
        let followUpPage = try NSFileProviderPage(XCTUnwrap(initialNextPage?.token?.data(using: .utf8)))

        let followUpReadResult = await Enumerator.readServerUrl(
            remoteFolder.remotePath,
            pageSettings: (page: followUpPage, index: 1, size: 5), // index > 0 and page is non-nil
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let followUpMetadatas = followUpReadResult.metadatas
        let finalNextPage = followUpReadResult.nextPage
        let followUpError = followUpReadResult.error

        // 5. Assert: Verify the follow-up request's behavior.
        XCTAssertNil(followUpError)
        XCTAssertNotNil(finalNextPage, "Should receive a next page token for the second request.")
        // A follow-up request should *only* contain the children for that page.
        XCTAssertEqual(
            followUpMetadatas?.count, 5, "Should get only the second page of children (5)."
        )
        XCTAssertFalse(
            followUpMetadatas?.contains(where: { $0.ocId == remoteFolder.identifier }) ?? true,
            "The folder itself should NOT be in the follow-up page results."
        )

        // This confirms the `if !isFollowUpPaginatedRequest` block was correctly skipped, as it'd
        // have processed the first item of the result array (`folderChild5`) as the parent folder,
        // which would lead to incorrect data or errors.
        let child5Metadata = Self.dbManager.itemMetadata(ocId: "folderChild5")
        XCTAssertNotNil(
            child5Metadata, "Metadata for the items on the second page should be in the database."
        )
    }

    private func lockReplacement(using remote: MockRemoteInterface, status: Status = .normal, type: NKLockType = .token) async throws -> Error? {
        remote.lockUnlockResult = NKLock(
            owner: Self.account.id,
            ownerEditor: "",
            ownerType: type,
            ownerDisplayName: Self.account.username,
            time: nil,
            timeOut: nil,
            token: type == .user ? nil : "files_lock/new-token",
            etag: "after-lock"
        )
        let folder = remoteFolder.toNKFile().toItemMetadata()
        try Self.dbManager.insertForTesting(folder)
        var old = remoteItemA.toNKFile().toItemMetadata()
        old.ocId = "old-id"
        old.fileId = old.ocId
        old.keepDownloaded = true
        old.downloaded = true
        old.status = status.rawValue
        try Self.dbManager.insertForTesting(old)

        let error = await createLockFile(using: remote, manager: Self.dbManager)
        XCTAssertTrue(remoteItemA.locked)
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: old.ocId)?.lockToken)
        return error
    }

    private func createLockFile(using remote: MockRemoteInterface, manager: FilesDatabaseManager) async -> Error? {
        let template = Item(
            metadata: SendableItemMetadata(ocId: "lock", fileName: ".~lock.\(remoteItemA.name)#", account: Self.account),
            parentItemIdentifier: NSFileProviderItemIdentifier(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remote,
            dbManager: manager
        )
        let (_, error) = await Item.create(
            basedOn: template,
            contents: nil,
            account: Self.account,
            remoteInterface: remote,
            progress: Progress(),
            dbManager: manager,
            log: FileProviderLogMock()
        )
        return error
    }

    func testPagedReadAfterLockingAReplacementBeforeItsFirstListing() async throws {
        let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let target = try XCTUnwrap(remoteItemA)
        remote.enumerateCallHandler = { path, depth, _, _, body, _, options, _ in
            XCTAssertTrue(target.locked)
            XCTAssertEqual(path, target.remotePath)
            XCTAssertEqual(depth, .target)
            XCTAssertEqual(options.customHeader?["Cache-Control"], "no-cache")
            XCTAssertTrue(String(decoding: body ?? Data(), as: UTF8.self).contains("nc:lock-token"))
        }
        let error = try await lockReplacement(using: remote)
        XCTAssertNil(error)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: remoteItemA.identifier)?.lockToken, "files_lock/new-token")

        let page = Enumerator.handlePagedReadResults(
            files: [remoteFolder.toNKFile(), remoteItemA.toNKFile()],
            pageIndex: 0,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        XCTAssertNil(page.error)
        let replacement = try XCTUnwrap(page.metadatas?.first)
        let stored = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: remoteItemA.identifier))
        for metadata in [replacement, stored] {
            XCTAssertEqual(metadata.ocId, remoteItemA.identifier)
            XCTAssertEqual(metadata.lockToken, "files_lock/new-token")
            XCTAssertTrue(metadata.keepDownloaded)
            XCTAssertFalse(metadata.downloaded)
            XCTAssertNil(metadata.fileProviderContentVersion)
        }
        let item = Item(
            metadata: replacement,
            parentItemIdentifier: NSFileProviderItemIdentifier(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remote,
            dbManager: Self.dbManager
        )
        XCTAssertTrue(item.capabilities.contains(.allowsWriting))
    }

    func testLockVerificationAcceptsAUserLockWithoutGrantingTokenOwnership() async throws {
        let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let error = try await lockReplacement(using: remote, type: .user)
        XCTAssertNil(error)
        let stored = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: remoteItemA.identifier))
        XCTAssertTrue(stored.lock)
        XCTAssertEqual(stored.lockOwner, Self.account.id)
        XCTAssertEqual(stored.lockOwnerType, NKLockType.user.rawValue)
        XCTAssertNil(stored.lockToken)
        XCTAssertFalse(stored.downloaded)
    }

    func testLockVerificationRejectsMissingOrDifferentToken() async throws {
        for token in [nil, "files_lock/other-client"] {
            try Self.dbManager.removeAllRowsForTesting()
            let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
            let target = try XCTUnwrap(remoteItemA)
            remote.enumerateCallHandler = { _, _, _, _, _, _, _, _ in
                target.lockToken = token
            }
            let error = try await lockReplacement(using: remote)
            XCTAssertNotNil(error)
            XCTAssertNil(Self.dbManager.itemMetadata(ocId: remoteItemA.identifier)?.lockToken)
        }
    }

    func testLockVerificationRejectsChangedContents() async throws {
        let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let target = try XCTUnwrap(remoteItemA)
        remote.enumerateCallHandler = { _, _, _, _, _, _, _, _ in
            target.versionIdentifier = "new-content"
        }
        let error = try await lockReplacement(using: remote)
        XCTAssertNotNil(error)
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: target.identifier))
    }

    func testLockVerificationRetriesATransientReadWithoutRelocking() async throws {
        let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remote.enumerateCallHandler = { [weak remote] path, _, _, _, _, _, _, _ in
            guard let remote else { return }
            remote.enumerateErrorBySuffix[path] = remote.readOperationCount == 1
                ? NKError(errorCode: NSURLErrorTimedOut, errorDescription: "Timeout")
                : nil
        }

        let error = try await lockReplacement(using: remote)
        XCTAssertNil(error)
        XCTAssertEqual(remote.lockRequestCount, 1)
        XCTAssertEqual(remote.readOperationCount, 2)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: remoteItemA.identifier)?.lockToken, remote.lockUnlockResult?.token)
    }

    func testLockVerificationResumesAfterReopeningTheDatabase() async throws {
        let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remote.enumerateErrorBySuffix[remoteItemA.remotePath] = NKError(errorCode: NSURLErrorTimedOut, errorDescription: "Timeout")
        let error = try await lockReplacement(using: remote)
        XCTAssertNotNil(error)
        XCTAssertEqual(remote.readOperationCount, 2)
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: remoteItemA.identifier))

        let url = try XCTUnwrap(Self.dbManager.databaseURL)
        let reopened = try FilesDatabaseManager(
            account: Self.account,
            databaseDirectory: url.deletingLastPathComponent(),
            fileProviderDomainIdentifier: .init(url.deletingPathExtension().lastPathComponent),
            log: FileProviderLogMock()
        )
        remote.enumerateErrorBySuffix = [:]
        remote.lockUnlockError = .invalidResponseError
        let retryError = await createLockFile(using: remote, manager: reopened)
        XCTAssertNil(retryError)
        XCTAssertEqual(remote.lockRequestCount, 1)
        XCTAssertEqual(remote.readOperationCount, 3)
        let stored = try XCTUnwrap(reopened.itemMetadata(ocId: remoteItemA.identifier))
        XCTAssertEqual(stored.lockToken, remote.lockUnlockResult?.token)
        XCTAssertNil(reopened.itemMetadata(ocId: "old-id")?.lockToken)
        XCTAssertNil(reopened.itemMetadata(ocId: "lock")?.lockToken)
    }

    func testLockVerificationRetryRejectsAnotherClientsToken() async throws {
        let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remote.enumerateErrorBySuffix[remoteItemA.remotePath] = .urlError
        let error = try await lockReplacement(using: remote)
        XCTAssertNotNil(error)

        remote.enumerateErrorBySuffix = [:]
        remoteItemA.lockToken = "files_lock/other-client"
        let retryError = await createLockFile(using: remote, manager: Self.dbManager)
        XCTAssertNotNil(retryError)
        XCTAssertEqual(remote.lockRequestCount, 1)
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: remoteItemA.identifier)?.lockToken)
        XCTAssertEqual(remoteItemA.lockToken, "files_lock/other-client")
    }

    func testLockVerificationDiscardsTheResultAfterLockFileDeletion() async throws {
        let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remote.enumerateCallHandler = { _, _, _, _, _, _, _, _ in
            XCTAssertTrue(Self.dbManager.deleteItemMetadata(ocId: "lock"))
        }

        let error = try await lockReplacement(using: remote)
        XCTAssertNotNil(error)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: "lock")?.deleted, true)
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: remoteItemA.identifier))
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: "old-id")?.deleted, false)
    }

    func testLockVerificationReadFailureDoesNotAssignTokenByPath() async throws {
        let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remote.enumerateErrorBySuffix[remoteItemA.remotePath] = .urlError
        let error = try await lockReplacement(using: remote)
        XCTAssertNotNil(error)
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: remoteItemA.identifier))
    }

    func testLockVerificationAcceptsAConcurrentListingOnlyForTheSameLock() async throws {
        let target = try XCTUnwrap(remoteItemA)
        let folder = try XCTUnwrap(remoteFolder)
        for sameLock in [true, false] {
            try Self.dbManager.removeAllRowsForTesting()
            let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
            remote.enumerateCallHandler = { _, _, _, _, _, _, _, _ in
                var listed = target.toNKFile()
                if !sameLock {
                    listed.lockOwner = "another-user"
                }
                let page = Enumerator.handlePagedReadResults(
                    files: [folder.toNKFile(), listed],
                    pageIndex: 0,
                    dbManager: Self.dbManager,
                    log: FileProviderLogMock()
                )
                XCTAssertNil(page.error)
            }

            let error = try await lockReplacement(using: remote)
            XCTAssertEqual(error == nil, sameLock)
            let stored = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: target.identifier))
            XCTAssertEqual(stored.lockOwner, sameLock ? Self.account.id : "another-user")
            XCTAssertEqual(stored.lockToken, sameLock ? remote.lockUnlockResult?.token : nil)
            XCTAssertNil(stored.fileProviderContentVersion)
        }
    }

    func testLockVerificationDoesNotOverwriteANewerListing() async throws {
        let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let target = try XCTUnwrap(remoteItemA)
        remote.enumerateCallHandler = { _, _, _, _, _, _, _, _ in
            var newer = target.toNKFile().toItemMetadata()
            newer.ocId = "newer-id"
            newer.fileId = newer.ocId
            Self.dbManager.addItemMetadata(newer)
        }
        let error = try await lockReplacement(using: remote)
        XCTAssertNotNil(error)
        let newer = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "newer-id"))
        XCTAssertFalse(newer.deleted)
        XCTAssertNil(newer.lockToken)
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: remoteItemA.identifier))
    }

    func testLockVerificationDoesNotDisplaceAnUpload() async throws {
        let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let error = try await lockReplacement(using: remote, status: .uploading)
        XCTAssertNotNil(error)
        let pending = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "old-id"))
        XCTAssertFalse(pending.deleted)
        XCTAssertEqual(pending.status, Status.uploading.rawValue)
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: remoteItemA.identifier))
    }

    func testPagedReadPreservesTheLocalLockTokenOnlyForTheSameItem() throws {
        let remote = MockRemoteInterface(account: Self.account)

        func check(_ listed: NKFile, sameID: Bool, sameEtag: Bool, lockOwner: String) throws {
            try Self.dbManager.removeAllRowsForTesting()
            var file = listed
            file.permissions = file.directory ? "GCK" : "GW"
            file.lock = true
            file.lockOwnerType = NKLockType.token.rawValue
            file.lockOwner = lockOwner

            var original = file.toItemMetadata()
            if !sameID {
                original.ocId = "previous-id"
                original.fileId = "previous-id"
            }
            original.etag = sameEtag ? file.etag : "previous-etag"
            original.lockOwner = Self.account.id
            original.lockToken = "files_lock/previous-token"
            original.keepDownloaded = true
            original.downloaded = true
            try Self.dbManager.insertForTesting(original)

            let result = Enumerator.handlePagedReadResults(
                files: [file],
                pageIndex: file.directory ? 0 : 1,
                dbManager: Self.dbManager,
                log: FileProviderLogMock()
            )

            let context = "directory=\(file.directory), sameID=\(sameID), sameEtag=\(sameEtag), owner=\(lockOwner)"
            XCTAssertNil(result.error, context)
            let page = try XCTUnwrap(result.metadatas)
            let stored = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: file.ocId))
            XCTAssertEqual(page, file.directory ? [] : [stored], context)
            XCTAssertEqual(stored.lockOwner, lockOwner, context)
            XCTAssertEqual(stored.lockToken, sameID ? original.lockToken : nil, context)
            XCTAssertTrue(stored.keepDownloaded, context)
            XCTAssertEqual(stored.downloaded, sameID, context)
            XCTAssertEqual(stored.visitedDirectory, file.directory, context)

            let item = Item(
                metadata: stored,
                parentItemIdentifier: file.directory ? .rootContainer : NSFileProviderItemIdentifier(remoteFolder.identifier),
                account: Self.account,
                remoteInterface: remote,
                dbManager: Self.dbManager
            )
            XCTAssertEqual(item.capabilities.contains(.allowsWriting), sameID, context)
            XCTAssertEqual(item.fileSystemFlags.contains(.userWritable), sameID, context)
        }

        for listed in [remoteFolder.toNKFile(), remoteItemA.toNKFile()] {
            for sameEtag in [true, false] {
                try check(listed, sameID: true, sameEtag: sameEtag, lockOwner: Self.account.id)
                try check(listed, sameID: false, sameEtag: sameEtag, lockOwner: Self.account.id)
                try check(listed, sameID: false, sameEtag: sameEtag, lockOwner: "another-user")
            }
        }
    }

    func testHandlePagedReadResults() {
        // 1. Arrange
        let dbManager = Self.dbManager

        let parentNKFile = remoteFolder.toNKFile()
        let childrenNKFiles = (0 ..< 5).map { i in
            MockRemoteItem(
                identifier: "pagedChild\(i)",
                name: "pagedChild\(i).txt",
                remotePath: Self.account.davFilesUrl + "/folder/pagedChild\(i).txt",
                account: Self.account.ncKitAccount,
                username: Self.account.username,
                userId: Self.account.id,
                serverUrl: Self.account.serverUrl
            ).toNKFile()
        }
        let followUpChildrenNKFiles = (5 ..< 10).map { i in
            MockRemoteItem(
                identifier: "pagedChild\(i)",
                name: "pagedChild\(i).txt",
                remotePath: Self.account.davFilesUrl + "/folder/pagedChild\(i).txt",
                account: Self.account.ncKitAccount,
                username: Self.account.username,
                userId: Self.account.id,
                serverUrl: Self.account.serverUrl
            ).toNKFile()
        }

        // --- Scenario A: First Page (pageIndex == 0) ---
        // 2. Act
        let firstPageFiles = [parentNKFile] + childrenNKFiles
        let (firstPageResult, firstPageError) = Enumerator.handlePagedReadResults(
            files: firstPageFiles, pageIndex: 0, dbManager: dbManager, log: FileProviderLogMock()
        )

        // 3. Assert
        XCTAssertNil(firstPageError)
        // Result should only contain the children, not the parent.
        XCTAssertEqual(
            firstPageResult?.count, 5, "First page result should only contain children."
        )
        // The parent's metadata should be processed and saved to the DB.
        let parentMetadataFromDB = dbManager.itemMetadata(ocId: parentNKFile.ocId)
        XCTAssertNotNil(
            parentMetadataFromDB, "Parent folder metadata should be saved to DB from first page."
        )
        XCTAssertEqual(parentMetadataFromDB?.etag, parentNKFile.etag, "Parent etag should match.")
        // The children's metadata should also be saved.
        let childMetadataFromDB = dbManager.itemMetadata(ocId: "pagedChild0")
        XCTAssertNotNil(
            childMetadataFromDB, "Child metadata should be saved to DB from first page."
        )

        // --- Scenario B: Follow-up Page (pageIndex > 0) ---
        // 4. Act
        let (followUpPageResult, followUpPageError) = Enumerator.handlePagedReadResults(
            files: followUpChildrenNKFiles, pageIndex: 1, dbManager: dbManager, log: FileProviderLogMock()
        )

        // 5. Assert
        XCTAssertNil(followUpPageError)
        // Result should contain all items passed in, as the parent is not included.
        XCTAssertEqual(
            followUpPageResult?.count, 5, "Follow-up page result should contain all its items."
        )
        let followUpChildMetadata = dbManager.itemMetadata(ocId: "pagedChild5")
        XCTAssertNotNil(
            followUpChildMetadata, "Child metadata should be saved to DB from follow-up page."
        )

        // --- Scenario C: Root Folder (should not be ingested) ---
        // 6. Act
        var rootNKFile = MockRemoteItem.rootItem(account: Self.account).toNKFile()
        // The check is based on URL string matching.
        rootNKFile.path = Self.account.davFilesUrl

        let (rootResult, rootError) = Enumerator.handlePagedReadResults(
            files: [rootNKFile], pageIndex: 0, dbManager: dbManager, log: FileProviderLogMock()
        )

        // 7. Assert
        XCTAssertNil(rootError)
        // The result should be empty as there are no children.
        XCTAssertEqual(
            rootResult?.count, 0, "Root folder enumeration should yield no children."
        )
        // Metadata should be saved for the root folder ID itself.
        XCTAssertNotNil(
            dbManager.itemMetadata(ocId: rootNKFile.ocId),
            "Metadata for the root folder itself should be saved."
        )
    }

    ///
    /// Children persisted by a page-0 paginated read must keep their existing
    /// ``keepDownloaded`` flag. Before the fix for #9923 the bulk write at the
    /// end of ``Enumerator.handlePagedReadResults`` used ``addItemMetadata``
    /// which replaces the entire row, silently clearing flags set by a prior
    /// "Always keep downloaded" enable.
    ///
    /// The metadatas returned to the enumeration observer must also reflect
    /// the preserved state: the framework builds `Item.contentPolicy` from
    /// `metadata.keepDownloaded` on whatever metadata we hand it, so reporting
    /// the pre-merge fresh-from-server metadata would leave the OS view of
    /// pinned descendants stuck on `.inherited` even though the database row
    /// is correct. (Symptom observed in #9923 for `/Documents/Documenter`.)
    ///
    func testHandlePagedReadResultsPreservesKeepDownloadedOnPageZeroChildren() {
        let dbManager = Self.dbManager

        // Seed two of the upcoming page-0 children as already pinned. The
        // third stays unseeded so we can also assert the flag does not leak
        // onto items that never had it.
        let pinnedChildren = ["pagedChild0", "pagedChild2"]
        for ocId in pinnedChildren {
            var seeded = SendableItemMetadata(ocId: ocId, fileName: "\(ocId).txt", account: Self.account)
            seeded.keepDownloaded = true
            dbManager.addItemMetadata(seeded)
        }

        let parentNKFile = remoteFolder.toNKFile()
        let childrenNKFiles = (0 ..< 3).map { i in
            MockRemoteItem(
                identifier: "pagedChild\(i)",
                name: "pagedChild\(i).txt",
                remotePath: Self.account.davFilesUrl + "/folder/pagedChild\(i).txt",
                account: Self.account.ncKitAccount,
                username: Self.account.username,
                userId: Self.account.id,
                serverUrl: Self.account.serverUrl
            ).toNKFile()
        }

        let (returnedMetadatas, error) = Enumerator.handlePagedReadResults(
            files: [parentNKFile] + childrenNKFiles, pageIndex: 0, dbManager: dbManager, log: FileProviderLogMock()
        )
        XCTAssertNil(error)

        for ocId in pinnedChildren {
            let stored = dbManager.itemMetadata(ocId: ocId)
            XCTAssertEqual(
                stored?.keepDownloaded, true,
                "Page-0 child \(ocId) must retain keepDownloaded across the paginated write (#9923)."
            )
            let returned = returnedMetadatas?.first(where: { $0.ocId == ocId })
            XCTAssertEqual(
                returned?.keepDownloaded, true,
                "Page-0 child \(ocId) reported back to the enumeration observer must also reflect the preserved keepDownloaded — the framework builds contentPolicy from this value."
            )
        }
        XCTAssertEqual(
            dbManager.itemMetadata(ocId: "pagedChild1")?.keepDownloaded, false,
            "Children that were never pinned must not gain the flag from the paginated write."
        )
    }

    ///
    /// Same protection on follow-up pages: a paginated read with `pageIndex > 0`
    /// must not clobber ``keepDownloaded`` on any of its items. This is the
    /// path most likely to land on already-pinned descendants because the
    /// recursive enable of "Always keep downloaded" runs without pagination
    /// while the OS-driven enumeration that follows uses pagination.
    ///
    func testHandlePagedReadResultsPreservesKeepDownloadedOnFollowUpPage() {
        let dbManager = Self.dbManager

        var seeded = SendableItemMetadata(ocId: "pagedChild5", fileName: "pagedChild5.txt", account: Self.account)
        seeded.keepDownloaded = true
        dbManager.addItemMetadata(seeded)

        let followUpChildrenNKFiles = (5 ..< 8).map { i in
            MockRemoteItem(
                identifier: "pagedChild\(i)",
                name: "pagedChild\(i).txt",
                remotePath: Self.account.davFilesUrl + "/folder/pagedChild\(i).txt",
                account: Self.account.ncKitAccount,
                username: Self.account.username,
                userId: Self.account.id,
                serverUrl: Self.account.serverUrl
            ).toNKFile()
        }

        let (returnedMetadatas, error) = Enumerator.handlePagedReadResults(
            files: followUpChildrenNKFiles, pageIndex: 1, dbManager: dbManager, log: FileProviderLogMock()
        )
        XCTAssertNil(error)

        XCTAssertEqual(
            dbManager.itemMetadata(ocId: "pagedChild5")?.keepDownloaded, true,
            "Follow-up page child must retain keepDownloaded across the paginated write (#9923)."
        )
        XCTAssertEqual(
            returnedMetadatas?.first(where: { $0.ocId == "pagedChild5" })?.keepDownloaded, true,
            "Follow-up page child reported back to the enumeration observer must also reflect the preserved keepDownloaded."
        )
    }

    ///
    /// The page-0 target directory must continue to be marked as visited
    /// after the preservation refactor — the original inline path applied
    /// `visitedDirectory = true` unconditionally, and that behaviour must
    /// survive even when a previous DB row carries `visitedDirectory = false`.
    /// Previously-set ``keepDownloaded`` on the directory must also survive.
    ///
    func testHandlePagedReadResultsTargetDirectoryRecordsVisitAndKeepsKeepDownloaded() {
        let dbManager = Self.dbManager

        var seeded = remoteFolder.toItemMetadata(account: Self.account)
        seeded.keepDownloaded = true
        seeded.visitedDirectory = false
        dbManager.addItemMetadata(seeded)

        let parentNKFile = remoteFolder.toNKFile()
        let (_, error) = Enumerator.handlePagedReadResults(
            files: [parentNKFile], pageIndex: 0, dbManager: dbManager, log: FileProviderLogMock()
        )
        XCTAssertNil(error)

        let stored = dbManager.itemMetadata(ocId: parentNKFile.ocId)
        XCTAssertEqual(
            stored?.visitedDirectory, true,
            "Page-0 target directory must be flagged as visited by the current request."
        )
        XCTAssertEqual(
            stored?.keepDownloaded, true,
            "Page-0 target directory must retain its existing keepDownloaded flag."
        )
    }

    /// A mount point read page by page keeps the permissions its parent listed, while a subfolder on the same page still takes the listed value.
    func testHandlePagedReadResultsTargetDirectoryKeepsPermissionsListedByParent() throws {
        let dbManager = Self.dbManager
        let subfolder = MockRemoteItem(
            identifier: "subfolder",
            name: "subfolder",
            remotePath: Self.account.davFilesUrl + "/folder/subfolder",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        subfolder.parent = remoteFolder

        var listedFolder = remoteFolder.toItemMetadata(account: Self.account)
        listedFolder.permissions = "RMGCK"
        dbManager.addItemMetadata(listedFolder)
        var staleSubfolder = subfolder.toItemMetadata(account: Self.account)
        staleSubfolder.permissions = "RMGDNVCK"
        dbManager.addItemMetadata(staleSubfolder)

        var ownRead = remoteFolder.toNKFile()
        ownRead.permissions = "RMGDNVCK"
        var listedChild = subfolder.toNKFile()
        listedChild.permissions = "RMGCK"

        let (_, error) = Enumerator.handlePagedReadResults(
            files: [ownRead, listedChild], pageIndex: 0, dbManager: dbManager, log: FileProviderLogMock()
        )

        XCTAssertNil(error)
        XCTAssertEqual(dbManager.itemMetadata(ocId: remoteFolder.identifier)?.permissions, "RMGCK", "The folder's own read must keep the permissions its parent listed.")
        XCTAssertEqual(dbManager.itemMetadata(ocId: subfolder.identifier)?.permissions, "RMGCK", "A listed subfolder must take the permissions from the listing.")

        let firstWrite = try XCTUnwrap(dbManager.itemMetadata(ocId: remoteFolder.identifier))
        _ = Enumerator.handlePagedReadResults(files: [ownRead, listedChild], pageIndex: 0, dbManager: dbManager, log: FileProviderLogMock())
        let secondWrite = try XCTUnwrap(dbManager.itemMetadata(ocId: remoteFolder.identifier))
        XCTAssertTrue(secondWrite.isInSameDatabaseStoreableRemoteState(firstWrite), "Re-reading an unchanged mount point must not rewrite its row.")
        XCTAssertEqual(secondWrite.permissions, "RMGCK", "The permissions its parent listed survive the second read.")
    }

    /// The root container has no parent listing, so a paged read of it must still store its own permissions.
    func testHandlePagedReadResultsRootTakesPermissionsFromItsOwnRead() {
        let dbManager = Self.dbManager
        var rootRead = MockRemoteItem.rootItem(account: Self.account).toNKFile()

        rootRead.permissions = "RGDNVCK"
        _ = Enumerator.handlePagedReadResults(files: [rootRead], pageIndex: 0, dbManager: dbManager, log: FileProviderLogMock())
        rootRead.permissions = "RGCK"
        _ = Enumerator.handlePagedReadResults(files: [rootRead], pageIndex: 0, dbManager: dbManager, log: FileProviderLogMock())

        XCTAssertEqual(dbManager.itemMetadata(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue)?.permissions, "RGCK")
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

        // --- Database State ---
        var rootMetadata = rootItem.toItemMetadata(account: Self.account)
        rootMetadata.syncTime = now
        Self.dbManager.addItemMetadata(rootMetadata)

        var folderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        folderMetadata.syncTime = now
        Self.dbManager.addItemMetadata(folderMetadata)

        // Item synced BEFORE the anchor date (should not be reported).
        var oldItem = remoteItemA.toItemMetadata(account: Self.account)
        oldItem.downloaded = true // Materialised
        oldItem.syncTime = tenMinutesAgo
        Self.dbManager.addItemMetadata(oldItem)

        // Item synced AFTER the anchor date (should be reported as updated).
        var updatedItem = remoteItemB.toItemMetadata(account: Self.account)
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

        // Non-materialised item synced after anchor date (should be ignored). It exists on the server, so the root listing does not reconcile it away.
        let nonMaterialisedRemoteItem = MockRemoteItem(
            identifier: "non-mat",
            name: "non-mat.txt",
            remotePath: Self.account.davFilesUrl + "/non-mat.txt",
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        nonMaterialisedRemoteItem.parent = rootItem
        rootItem.children.append(nonMaterialisedRemoteItem)
        var nonMaterialisedItem = nonMaterialisedRemoteItem.toItemMetadata(account: Self.account)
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

        // Check for updated items. The item unchanged on the server and synced before the anchor is not read on its own any more, so it is not reported.
        XCTAssertEqual(observer.changedItems.map(\.itemIdentifier.rawValue), [updatedItem.ocId], "Only the item whose stored state is newer than the anchor is reported.")
        _ = oldItem

        // Check for deleted items
        XCTAssertEqual(observer.deletedItemIdentifiers.count, 1, "There should be one deleted item.")
        XCTAssertEqual(observer.deletedItemIdentifiers.first?.rawValue, deletedItem.ocId, "The correct item should be reported as deleted.")
    }

    ///
    /// Avoid enumeration of child directories and their content when their parent directory's ETag has not changed.
    ///
    /// When checking the working set for changes, the file provider extension requests the latest state of every locally materialized directory from the server.
    /// Based on this the file provider extension can report changed items to the file provider framework.
    /// Because an unchanged directory ETag indicates the lack of changes in any of its descendants (no matter how far down the hierarchy) on the server, unnecessary requests for the server-side state of its descendants can be avoided.
    /// This test implements the verification of this expected optimization.
    ///
    func testChildDirectoriesOfAnUnchangedServerDirectoryShouldNotBeEnumerated() async throws {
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

        // Track how many times the remote interface is queried for each directory
        let initialReadCount = remoteInterface.readOperationCount

        try await observer.enumerateChanges(from: anchor)

        // 3. Assert: Verify optimization behavior
        XCTAssertNil(observer.error, "Enumeration should complete without error.")

        // The first pass has no reconciled state to go by, so it lists the root and both visited
        // directories once, whatever their etags.
        let coldReads = remoteInterface.readOperationCount - initialReadCount
        XCTAssertEqual(coldReads, 3, "A directory never reconciled is listed once.")

        XCTAssertEqual(
            observer.changedItems.count,
            4,
            "When checking the remote folder for changes on the server but there are none, still all 4 items in the local client database should be updated."
        )
        XCTAssertEqual(
            observer.deletedItemIdentifiers.count,
            0,
            "No items should be reported as deleted"
        )

        // From then on an unchanged subtree costs nothing beyond the root listing: the child folder
        // is not read while its parent's etag, and its own, are what the scan last reconciled.
        let warmAnchor = try XCTUnwrap(observer.finishes.last?.anchor)
        let warmEnumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let warmObserver = MockChangeObserver(enumerator: warmEnumerator)
        let warmInitialReadCount = remoteInterface.readOperationCount
        try await warmObserver.enumerateChanges(from: warmAnchor)
        XCTAssertNil(warmObserver.error)
        XCTAssertEqual(
            remoteInterface.readOperationCount - warmInitialReadCount,
            1,
            "Child directory should not be enumerated when parent ETag is unchanged"
        )
        // Rows the first pass wrote carry a `syncTime` after its anchor, which has second precision, so the
        // local derivation may echo them once; what matters here is that no directory was read again.
        XCTAssertTrue(warmObserver.deletedItemIdentifiers.isEmpty)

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
        XCTAssertEqual(observer.items.count, 2)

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

    ///
    /// On servers without pagination the folder listing is written in one depth-1 pass. The items handed to the
    /// observer must carry the stored local flags, not the server defaults of the fresh conversion.
    ///
    func testFolderEnumerationHandsOverTheStoredLocalState() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        XCTAssertFalse(remoteInterface.capabilities.contains(##""major": 31"##), "The non-paginated path is under test.")

        var folderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        folderMetadata.keepDownloaded = true
        Self.dbManager.addItemMetadata(folderMetadata)

        // Unchanged on the server, so the depth-1 write leaves the row alone.
        var pinnedItemA = remoteItemA.toItemMetadata(account: Self.account)
        pinnedItemA.keepDownloaded = true
        pinnedItemA.downloaded = true
        pinnedItemA.lockToken = "token-a"
        Self.dbManager.addItemMetadata(pinnedItemA)

        // Changed on the server, so the depth-1 write rewrites the row and merges the flags.
        var pinnedItemB = remoteItemB.toItemMetadata(account: Self.account)
        pinnedItemB.etag = "STALE"
        pinnedItemB.keepDownloaded = true
        pinnedItemB.downloaded = true
        Self.dbManager.addItemMetadata(pinnedItemB)

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)
        try await observer.enumerateItems()
        XCTAssertNil(observer.error)

        XCTAssertFalse(observer.items.contains { $0.itemIdentifier.rawValue == remoteFolder.identifier })
        let storedFolder = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: remoteFolder.identifier))
        XCTAssertTrue(storedFolder.keepDownloaded)
        XCTAssertTrue(storedFolder.visitedDirectory)

        let handedItemA = try XCTUnwrap(observer.items.first(where: { $0.itemIdentifier.rawValue == remoteItemA.identifier }) as? Item)
        XCTAssertTrue(handedItemA.metadata.keepDownloaded)
        XCTAssertTrue(handedItemA.isDownloaded)
        XCTAssertEqual(handedItemA.metadata.lockToken, "token-a")

        let handedItemB = try XCTUnwrap(observer.items.first(where: { $0.itemIdentifier.rawValue == remoteItemB.identifier }) as? Item)
        XCTAssertEqual(handedItemB.metadata.etag, remoteItemB.versionIdentifier)
        XCTAssertTrue(handedItemB.metadata.keepDownloaded)
        XCTAssertTrue(handedItemB.isDownloaded)
        XCTAssertEqual(handedItemB.metadata, try XCTUnwrap(Self.dbManager.itemMetadata(ocId: remoteItemB.identifier)))
    }

    ///
    /// The depth-1 write leaves a row whose download failed as it was. When the server renamed the item since, the
    /// system must still receive the listed name and version, with the stored local state.
    ///
    func testFolderEnumerationHandsOverTheListedNameOfAnItemWhoseDownloadFailed() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        Self.dbManager.addItemMetadata(remoteFolder.toItemMetadata(account: Self.account))

        var failedItemB = remoteItemB.toItemMetadata(account: Self.account)
        failedItemB.apply(fileName: "itemB-before-rename")
        failedItemB.etag = "STALE"
        failedItemB.keepDownloaded = true
        failedItemB.lockToken = "token-b"
        failedItemB.status = Status.downloadError.rawValue
        Self.dbManager.addItemMetadata(failedItemB)

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)
        try await observer.enumerateItems()
        XCTAssertNil(observer.error)

        let handedItemB = try XCTUnwrap(observer.items.first(where: { $0.itemIdentifier.rawValue == remoteItemB.identifier }) as? Item)
        XCTAssertEqual(handedItemB.metadata.fileName, remoteItemB.name)
        XCTAssertEqual(handedItemB.metadata.etag, remoteItemB.versionIdentifier)
        XCTAssertTrue(handedItemB.metadata.keepDownloaded)
        XCTAssertNil(handedItemB.metadata.lockToken, "A token held at the old path does not follow the rename.")
        XCTAssertEqual(handedItemB.metadata.status, Status.downloadError.rawValue)
        let storedItemB = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: remoteItemB.identifier))
        XCTAssertEqual(storedItemB.fileName, failedItemB.fileName)
        XCTAssertEqual(storedItemB.etag, failedItemB.etag)
    }

    ///
    /// The depth-1 write leaves a row alone when the state it compares is unchanged, so a stored row can lag behind
    /// the listing in other fields. An item the server marked as encrypted without a new ETag is handed over as
    /// listed, so the enumeration leaves it out.
    ///
    func testStoredRowsHandOverTheListedEncryption() {
        let storedFolder = remoteFolder.toItemMetadata(account: Self.account)
        var storedA = remoteItemA.toItemMetadata(account: Self.account)
        var listedA = storedA
        listedA.e2eEncrypted = true
        // A later read stored the item as unencrypted, with the same ETag and a newer stamp.
        storedA.syncTime = listedA.syncTime.addingTimeInterval(60)
        Self.dbManager.addItemMetadata(storedFolder)
        Self.dbManager.addItemMetadata(storedA)
        var listedFolder = storedFolder
        listedFolder.e2eEncrypted = true

        let handedOver = Enumerator.storedRows(for: [listedFolder, listedA], dbManager: Self.dbManager)

        XCTAssertTrue(handedOver[0].e2eEncrypted)
        XCTAssertTrue(handedOver[1].e2eEncrypted)
        XCTAssertEqual(handedOver[1].syncTime, listedA.syncTime, "The encrypted state the system skips does not take the stamp of the unencrypted one stored later.")
    }

    ///
    /// An upload which starts between the depth-1 write and the read-back is handed over with its status and its
    /// upload flag together, never as in transit and complete at once.
    ///
    func testStoredRowsHandOverTheTransferStatusWithItsUploadFlag() {
        let folder = remoteFolder.toItemMetadata(account: Self.account)
        var listedB = remoteItemB.toItemMetadata(account: Self.account)
        listedB.uploaded = true
        Self.dbManager.addItemMetadata(folder)
        var uploadingB = listedB
        uploadingB.status = Status.uploading.rawValue
        uploadingB.uploaded = false
        Self.dbManager.addItemMetadata(uploadingB)

        let handedOver = Enumerator.storedRows(for: [folder, listedB], dbManager: Self.dbManager)

        XCTAssertEqual(handedOver[1].status, Status.uploading.rawValue)
        XCTAssertFalse(handedOver[1].uploaded)
    }

    ///
    /// A row at the listed location in the same stored remote state, stamped after the listing was converted, keeps its
    /// stamp, so the state handed over is not taken for older than the store holds. An older row takes the listing's stamp.
    ///
    func testStoredRowsKeepTheNewerStampOfARowInTheListedState() {
        let folder = remoteFolder.toItemMetadata(account: Self.account)
        var listedA = remoteItemA.toItemMetadata(account: Self.account)
        var listedB = remoteItemB.toItemMetadata(account: Self.account)
        let listingTime = Date()
        listedA.syncTime = listingTime
        listedB.syncTime = listingTime
        Self.dbManager.addItemMetadata(folder)
        var stampedLaterA = listedA
        stampedLaterA.syncTime = listingTime.addingTimeInterval(60)
        Self.dbManager.addItemMetadata(stampedLaterA)
        var stampedEarlierB = listedB
        stampedEarlierB.syncTime = listingTime.addingTimeInterval(-60)
        Self.dbManager.addItemMetadata(stampedEarlierB)

        let handedOver = Enumerator.storedRows(for: [folder, listedA, listedB], dbManager: Self.dbManager)

        XCTAssertEqual(handedOver[1].syncTime, try XCTUnwrap(Self.dbManager.itemMetadata(ocId: listedA.ocId)).syncTime)
        XCTAssertEqual(handedOver[2].syncTime, listingTime)
    }

    ///
    /// Another write can change the stored rows between the depth-1 write and the read-back. The listed names are
    /// kept, so two items never reach the system under one name.
    ///
    func testStoredRowsKeepTheListedNamesWhenTheStoreChangedSinceTheWrite() {
        let folder = remoteFolder.toItemMetadata(account: Self.account)
        let listedA = remoteItemA.toItemMetadata(account: Self.account)
        let listedB = remoteItemB.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(folder)

        // A later write recorded that itemA was deleted and itemB took its name.
        var deletedA = listedA
        deletedA.deleted = true
        Self.dbManager.addItemMetadata(deletedA)
        var renamedB = listedB
        renamedB.apply(fileName: listedA.fileName)
        renamedB.keepDownloaded = true
        renamedB.syncTime = listedB.syncTime.addingTimeInterval(60)
        Self.dbManager.addItemMetadata(renamedB)

        let handedOver = Enumerator.storedRows(for: [folder, listedA, listedB], dbManager: Self.dbManager)

        XCTAssertEqual(handedOver.map(\.fileName), [folder.fileName, listedA.fileName, listedB.fileName])
        XCTAssertTrue(handedOver[2].keepDownloaded)
        XCTAssertEqual(handedOver[2].syncTime, listedB.syncTime, "The listed name goes over with the listing's stamp, not the later write's.")
    }

    ///
    /// The folder read keeps its listed name and version, takes the permissions its parent listed, and keeps its
    /// stored local state, when the write left its row as it was.
    ///
    func testStoredRowsHandOverTheListedFolderWithThePermissionsItsParentListed() throws {
        var listedFolder = remoteFolder.toItemMetadata(account: Self.account)
        listedFolder.visitedDirectory = true

        var storedFolder = listedFolder
        storedFolder.apply(fileName: "folder-before-rename")
        storedFolder.etag = "STALE"
        storedFolder.permissions = "RGD"
        storedFolder.keepDownloaded = true
        storedFolder.status = Status.downloading.rawValue
        Self.dbManager.addItemMetadata(storedFolder)

        let handedFolder = try XCTUnwrap(Enumerator.storedRows(for: [listedFolder], dbManager: Self.dbManager).first)

        XCTAssertEqual(handedFolder.fileName, listedFolder.fileName)
        XCTAssertEqual(handedFolder.etag, listedFolder.etag)
        XCTAssertEqual(handedFolder.permissions, "RGD")
        XCTAssertTrue(handedFolder.keepDownloaded)
        XCTAssertEqual(handedFolder.status, Status.downloading.rawValue)
    }

    ///
    /// A folder page handed to the observer marks every item of it at its stored revision, so the
    /// working-set derivation can skip state the system already has.
    ///
    func testFolderEnumerationMarksTheHandedOverItems() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        Self.dbManager.addItemMetadata(remoteFolder.toItemMetadata(account: Self.account))

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)
        try await observer.enumerateItems()
        XCTAssertEqual(observer.items.count, 2)

        XCTAssertNil(Self.dbManager.revisionsForTesting(ocId: remoteFolder.identifier)?.reported)
        for ocId in [remoteItemA.identifier, remoteItemB.identifier] {
            XCTAssertTrue(Self.dbManager.isReportedForTesting(ocId: ocId), "\(ocId) was handed over as stored, so it is marked before the observer took the page.")
        }
    }

    ///
    /// Working-set item pages are hand-overs too.
    ///
    func testWorkingSetItemEnumerationMarksItsPages() async throws {
        var downloaded = remoteItemA.toItemMetadata(account: Self.account)
        downloaded.downloaded = true
        Self.dbManager.addItemMetadata(remoteFolder.toItemMetadata(account: Self.account))
        Self.dbManager.addItemMetadata(downloaded)

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: MockRemoteInterface(account: Self.account, rootItem: rootItem),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)
        try await observer.enumerateItems()
        XCTAssertEqual(observer.items.map(\.itemIdentifier.rawValue), [remoteItemA.identifier])

        XCTAssertTrue(Self.dbManager.isReportedForTesting(ocId: remoteItemA.identifier))
        XCTAssertNil(Self.dbManager.revisionsForTesting(ocId: remoteFolder.identifier)?.reported, "The folder was not materialised and not handed over.")
    }

    ///
    /// A page for an enumerator the framework invalidated before the page was handed over may never be
    /// ingested, so it is not marked.
    ///
    func testAnInvalidatedEnumerationMarksNothing() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        Self.dbManager.addItemMetadata(remoteFolder.toItemMetadata(account: Self.account))

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)
        enumerator.invalidate()
        try await observer.enumerateItems()
        XCTAssertEqual(observer.items.count, 2)

        for ocId in [remoteFolder.identifier, remoteItemA.identifier, remoteItemB.identifier] {
            XCTAssertNil(Self.dbManager.revisionsForTesting(ocId: ocId)?.reported, "\(ocId) must stay pending.")
        }
    }

    ///
    /// A page whose reported state cannot be recorded is not handed over, so the system asks again
    /// instead of holding state the database does not know it has.
    ///
    func testAPageWhoseMarkCannotBeWrittenIsNotHandedOver() async throws {
        let dbManager = try FilesDatabaseManager(account: Self.account, databaseDirectory: makeDatabaseDirectory(), fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("unmarkable"), log: FileProviderLogMock())
        dbManager.addItemMetadata(remoteFolder.toItemMetadata(account: Self.account))
        try dbManager.refuseReportedStateWritesForTesting()

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: MockRemoteInterface(account: Self.account, rootItem: rootItem),
            dbManager: dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)

        do {
            try await observer.enumerateItems()
            XCTFail("The enumeration must fail.")
        } catch {
            XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
        }
        XCTAssertTrue(observer.items.isEmpty, "Nothing is handed over.")
    }

    ///
    /// A buffered working-set snapshot which differs from state the system received since is left out of
    /// the batch, so the newer state is not overwritten. A snapshot of the reported state is still delivered.
    ///
    func testWorkingSetChangeDeliverySkipsSnapshotsOlderThanTheReportedState() async throws {
        let anchor = Enumerator.syncAnchor(at: Date().addingTimeInterval(-300), storeIdentity: Self.dbManager.storeIdentity)
        let anchorKey = try XCTUnwrap(String(data: anchor.rawValue, encoding: .utf8))
        Self.dbManager.addItemMetadata(rootItem.toItemMetadata(account: Self.account))
        Self.dbManager.addItemMetadata(remoteFolder.toItemMetadata(account: Self.account))

        var current = remoteItemA.toItemMetadata(account: Self.account)
        current.downloaded = true
        current.syncTime = Date()
        Self.dbManager.addItemMetadata(current)
        Self.dbManager.markReported([current])
        var staleSnapshot = current
        staleSnapshot.etag = "STALE"

        var equal = remoteItemB.toItemMetadata(account: Self.account)
        equal.downloaded = true
        equal.syncTime = Date()
        Self.dbManager.addItemMetadata(equal)
        Self.dbManager.markReported([equal])

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: MockRemoteInterface(account: Self.account, rootItem: rootItem),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        enumerator.changeBuffer.prime(key: anchorKey, finalAnchorRawValue: anchor.rawValue, updated: [staleSnapshot, equal], deleted: [])

        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges(from: anchor)

        XCTAssertNil(observer.error)
        XCTAssertEqual(observer.changedItems.map(\.itemIdentifier.rawValue), [remoteItemB.identifier])
        XCTAssertEqual(observer.finishes.count, 1)
        XCTAssertTrue(Self.dbManager.isReportedForTesting(ocId: remoteItemA.identifier), "Delivery does not move the mark.")
    }

    ///
    /// A page can deliver and mark newer state while a buffered batch is still being converted. The buffered
    /// snapshot is checked against the reported state at the hand-over, so it does not overwrite the newer state.
    ///
    func testWorkingSetChangeDeliveryChecksTheReportedStateAtTheHandOver() async throws {
        let anchor = Enumerator.syncAnchor(at: Date().addingTimeInterval(-300), storeIdentity: Self.dbManager.storeIdentity)
        let anchorKey = try XCTUnwrap(String(data: anchor.rawValue, encoding: .utf8))
        Self.dbManager.addItemMetadata(rootItem.toItemMetadata(account: Self.account))
        Self.dbManager.addItemMetadata(remoteFolder.toItemMetadata(account: Self.account))

        var buffered = remoteItemA.toItemMetadata(account: Self.account)
        buffered.downloaded = true
        Self.dbManager.addItemMetadata(buffered)
        Self.dbManager.markReported([buffered])
        var newer = buffered
        newer.etag = "NEWER"

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let dbManager = Self.dbManager
        let pageDelivered = OSAllocatedUnfairLock(initialState: false)
        remoteInterface.capabilitiesHandler = { [newer] _, _ in
            pageDelivered.withLock { delivered in
                guard !delivered else { return }
                delivered = true
                dbManager.addItemMetadata(newer)
                dbManager.markReported([newer])
            }
        }

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        enumerator.changeBuffer.prime(key: anchorKey, finalAnchorRawValue: anchor.rawValue, updated: [buffered], deleted: [])

        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges(from: anchor)

        XCTAssertTrue(pageDelivered.withLock { $0 }, "The page must land while the batch is converted.")
        XCTAssertNil(observer.error)
        XCTAssertEqual(observer.changedItems.map(\.itemIdentifier.rawValue), [])
        XCTAssertTrue(Self.dbManager.isReportedForTesting(ocId: remoteItemA.identifier))
    }

    ///
    /// Items the system received through a folder page are not reported again as working-set changes; a
    /// remote change after the hand-over is.
    ///
    func testFolderEnumerationHandOverIsNotReportedAsWorkingSetChange() async throws {
        let anchor = Enumerator.syncAnchor(at: Date().addingTimeInterval(-300), storeIdentity: Self.dbManager.storeIdentity)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        Self.dbManager.addItemMetadata(rootItem.toItemMetadata(account: Self.account))
        Self.dbManager.addItemMetadata(remoteFolder.toItemMetadata(account: Self.account))

        let folderEnumerator = try Enumerator(
            enumeratedItemIdentifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let pageObserver = MockEnumerationObserver(enumerator: folderEnumerator)
        try await pageObserver.enumerateItems()
        XCTAssertEqual(Set(pageObserver.items.map(\.itemIdentifier.rawValue)), [remoteItemA.identifier, remoteItemB.identifier])
        for ocId in [remoteItemA.identifier, remoteItemB.identifier] {
            XCTAssertTrue(Self.dbManager.isReportedForTesting(ocId: ocId), "\(ocId) was handed over.")
        }
        XCTAssertFalse(Self.dbManager.isReportedForTesting(ocId: remoteFolder.identifier))

        let workingSet = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let quiet = MockChangeObserver(enumerator: workingSet)
        try await quiet.enumerateChanges(from: anchor)
        XCTAssertNil(quiet.error)
        XCTAssertEqual(quiet.changedItems.map(\.itemIdentifier.rawValue), [remoteFolder.identifier], "The system already has the folder's children.")
        XCTAssertEqual(quiet.deletedItemIdentifiers, [])

        remoteItemA.changeVersion(to: "CHANGED")
        let afterChange = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let changed = MockChangeObserver(enumerator: afterChange)
        try await changed.enumerateChanges(from: anchor)
        XCTAssertNil(changed.error)
        XCTAssertEqual(changed.changedItems.map(\.itemIdentifier.rawValue), [remoteFolder.identifier, remoteItemA.identifier], "The folder's etag changed with its child, parents first.")
    }

    ///
    /// On a paginated server the container row is rewritten on every listing without being handed over.
    /// Listing an unchanged folder twice must not report the folder as a working-set change.
    ///
    func testRelistingAnUnchangedPaginatedFolderReportsNoWorkingSetChange() async throws {
        let anchor = Enumerator.syncAnchor(at: Date().addingTimeInterval(-300), storeIdentity: Self.dbManager.storeIdentity)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, pagination: true)
        remoteInterface.capabilities = remoteInterface.capabilities.replacingOccurrences(of: ##""major": 28"##, with: ##""major": 31"##)
        Self.dbManager.addItemMetadata(rootItem.toItemMetadata(account: Self.account))
        Self.dbManager.addItemMetadata(remoteFolder.toItemMetadata(account: Self.account))

        // The system learns the folder itself from the root listing.
        let rootEnumerator = try Enumerator(
            enumeratedItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        try await MockEnumerationObserver(enumerator: rootEnumerator).enumerateItems()
        XCTAssertTrue(Self.dbManager.isReportedForTesting(ocId: remoteFolder.identifier))

        for _ in 0 ..< 2 {
            let folderEnumerator = try Enumerator(
                enumeratedItemIdentifier: .init(remoteFolder.identifier),
                account: Self.account,
                remoteInterface: remoteInterface,
                dbManager: Self.dbManager,
                log: FileProviderLogMock()
            )
            let observer = MockEnumerationObserver(enumerator: folderEnumerator)
            try await observer.enumerateItems()
            XCTAssertEqual(observer.items.count, 2, "The paginated listing hands over the children only.")
        }
        XCTAssertTrue(Self.dbManager.isReportedForTesting(ocId: remoteItemB.identifier))

        let workingSet = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: workingSet)
        try await observer.enumerateChanges(from: anchor)

        XCTAssertNil(observer.error)
        XCTAssertEqual(observer.changedItems.map(\.itemIdentifier.rawValue), [])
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

    func testTrashChangeEnumerationMatchesNumericTrashIdentifier() async throws {
        let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        rootTrashItem.children = [remoteTrashItemA]
        remoteTrashItemA.identifier = "42"
        let finderId = "00000042instance"
        var cached = remoteTrashItemA.toNKTrash().toItemMetadata(account: Self.account)
        cached.ocId = finderId
        Self.dbManager.addItemMetadata(cached)

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .trashContainer,
            account: Self.account,
            remoteInterface: remote,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges()
        XCTAssertTrue(observer.deletedItemIdentifiers.isEmpty)

        observer.reset()
        remoteTrashItemA.identifier = "43"
        try await observer.enumerateChanges()
        XCTAssertEqual(observer.deletedItemIdentifiers.map(\.rawValue), [finderId])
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
        XCTAssertEqual(observer.items.map(\.itemIdentifier.rawValue), [remoteFolder.identifier])
    }

    /// Tests situation where we are enumerating files and we can no longer find the parent item
    /// in the database. So we need to simulate a situation where this takes place.
    func testCorrectEnumerateFileWithMissingParentInDb() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        let folderPath = remoteFolder.remotePath
        remoteInterface.enumerateCallHandler = { path, depth, _, _, _, _, _, _ in
            if path == folderPath {
                XCTAssertEqual(depth, .target)
            }
        }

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

    func testFolderPaginatedEnumeration() async throws {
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

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, pagination: true)
        remoteInterface.capabilities = remoteInterface.capabilities.replacingOccurrences(of: ##""major": 28"##, with: ##""major": 33"##)
        remoteInterface.omitsTokenOnFollowUpPages = true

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
            pageSize: 5,
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)
        try await observer.enumerateItems()
        XCTAssertEqual(observer.items.count, 21)

        for item in observer.items {
            XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue))
        }
        XCTAssertEqual(
            observer.items.count(where: { ($0 as? Item)?.metadata.directory == true }),
            5
        )
        XCTAssertEqual((observer.items.last as? Item)?.metadata.directory, true)

        XCTAssertEqual(observer.observedPages.first, NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
        XCTAssertEqual(observer.observedPages.count, 5)
    }

    func testEmptyFolderPaginatedEnumeration() async throws {
        // 1. Setup: remoteFolder exists in the DB but has no children.
        // Ensure the folder itself is in the database, as the enumerator for a specific item
        // will try to fetch its metadata.
        remoteFolder.children = [] // Ensure it's empty for this test
        Self.dbManager.addItemMetadata(remoteFolder.toItemMetadata(account: Self.account))
        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: remoteFolder.identifier), "Folder metadata should be in DB for enumeration.")

        // Enable pagination in MockRemoteInterface to ensure the pagination path is taken
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, pagination: true)
        remoteInterface.capabilities = remoteInterface.capabilities.replacingOccurrences(of: ##""major": 28"##, with: ##""major": 33"##)
        remoteInterface.omitsTokenOnFollowUpPages = true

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
        XCTAssertTrue(observer.items.isEmpty)

        // The server lists the folder itself, so only one page is needed.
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

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, pagination: true)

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
        XCTAssertEqual(observer.items.count, 3, "Should enumerate the three children.")
        XCTAssertFalse(observer.items.contains { $0.itemIdentifier.rawValue == remoteFolder.identifier })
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

    // MARK: - Pagination Tests (Server Version Detection)

    /// Test that pagination is enabled when server is Nextcloud 31 or newer
    func testPaginationEnabledForNC31Plus() async throws {
        // Setup a folder with many children to trigger pagination
        remoteFolder.children = []
        for i in 0 ..< 25 {
            let childItem = MockRemoteItem(
                identifier: "paginatedChild\(i)",
                name: "file_\(i).pdf",
                remotePath: Self.account.davFilesUrl + "/folder/file_\(i).pdf",
                data: Data(repeating: UInt8(i % 256), count: 100),
                account: Self.account.ncKitAccount,
                username: Self.account.username,
                userId: Self.account.id,
                serverUrl: Self.account.serverUrl
            )
            childItem.parent = remoteFolder
            remoteFolder.children.append(childItem)
        }

        // Create remote interface with pagination enabled and NC31+ capabilities
        let remoteInterface = MockRemoteInterface(
            account: Self.account, rootItem: rootItem, pagination: true
        )
        // The first 31 release which serves cached pages with their folders intact, so follow-up pages carry the token.
        remoteInterface.capabilities = remoteInterface.capabilities.replacingOccurrences(of: ##""major": 28"##, with: ##""major": 31"##)
            .replacingOccurrences(of: ##""micro": 4"##, with: ##""micro": 11"##)
        // A server which lists the folder again for every page issues a new token with each.
        remoteInterface.omitsTokenOnFollowUpPages = false

        Self.dbManager.addItemMetadata(remoteFolder.toItemMetadata(account: Self.account))

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            pageSize: 5, // Small page size to force multiple pages
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)
        try await observer.enumerateItems()

        // With pagination enabled, all items should be enumerated
        XCTAssertEqual(
            observer.items.count,
            25,
            "Pagination should enumerate every child for NC31+"
        )
        // The folder heads the first page, so 26 entries at five per page are six pages.
        let pageCount = remoteInterface.paginatedReadTokens.count
        XCTAssertEqual(pageCount, 6)
        // The server lists from a fresh snapshot on each continuation, requiring an identity check.
        XCTAssertEqual(remoteInterface.readOperationCount, pageCount + (pageCount - 1))
        XCTAssertEqual(observer.observedPages.count, 6)

        // Verify all items are in database
        for i in 0 ..< 25 {
            XCTAssertNotNil(
                Self.dbManager.itemMetadata(ocId: "paginatedChild\(i)"),
                "Child item paginatedChild\(i) should be in DB with pagination enabled"
            )
        }
    }

    /// The server answers follow-up pages from its pagination cache with neither a token nor a total header.
    func testPaginationReachesTheEndWhenCachedPagesOmitTheToken() async throws {
        remoteFolder.children = (0 ..< 25).map { i in
            let child = MockRemoteItem(
                identifier: "cachedPageChild\(i)",
                name: "file_\(i).pdf",
                remotePath: Self.account.davFilesUrl + "/folder/file_\(i).pdf",
                account: Self.account.ncKitAccount,
                username: Self.account.username,
                userId: Self.account.id,
                serverUrl: Self.account.serverUrl
            )
            child.parent = remoteFolder
            return child
        }
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, pagination: true)
        // The first 31 release which serves cached pages with their folders intact, so follow-up pages carry the token.
        remoteInterface.capabilities = remoteInterface.capabilities.replacingOccurrences(of: ##""major": 28"##, with: ##""major": 31"##)
            .replacingOccurrences(of: ##""micro": 4"##, with: ##""micro": 11"##)
        remoteInterface.omitsTokenOnFollowUpPages = true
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

        XCTAssertEqual(observer.items.count, 25, "Every child is listed, not only those of the first two pages.")
        XCTAssertEqual(remoteInterface.readOperationCount, 6, "26 entries at five per page, and no request past the last page.")
    }

    /// Test that pagination is disabled when server is older than Nextcloud 31
    func testPaginationDisabledForOldServers() async throws {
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

        // Create remote interface with pagination NOT enabled (simulates old server)
        let remoteInterface = MockRemoteInterface(
            account: Self.account, rootItem: rootItem, pagination: false
        )
        // Override capabilities to simulate NC30
        remoteInterface.capabilities = ##"""
        {
          "ocs": {
            "data": {
              "version": {
                "major": 30,
                "minor": 0,
                "micro": 5,
                "string": "30.0.5"
              }
            }
          }
        }
        """##

        Self.dbManager.addItemMetadata(remoteFolder.toItemMetadata(account: Self.account))

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            pageSize: 5, // Page size doesn't matter when pagination is disabled
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)
        try await observer.enumerateItems()

        // With pagination disabled, all items should still be enumerated (in single request)
        XCTAssertEqual(
            observer.items.count,
            10,
            "Non-paginated enumeration should work for older servers"
        )

        // Verify all items are in database
        for i in 0 ..< 10 {
            XCTAssertNotNil(
                Self.dbManager.itemMetadata(ocId: "oldServerChild\(i)"),
                "Child item oldServerChild\(i) should be in DB even without pagination"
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
        var expectedOcIds = Set<String>()

        // The root listing of a working-set scan must find the root's children as stored, or it reports them.
        var rootMetadata = rootItem.toItemMetadata(account: Self.account)
        rootMetadata.syncTime = Date(timeIntervalSinceNow: -3600)
        Self.dbManager.addItemMetadata(rootMetadata)
        var folderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        folderMetadata.syncTime = Date(timeIntervalSinceNow: -3600)
        Self.dbManager.addItemMetadata(folderMetadata)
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

        // The destructive scan ran once: one server read per materialised item, not once per batch.
        XCTAssertLessThanOrEqual(
            remoteInterface.readOperationCount,
            itemCount + 2,
            "Continuation batches must drain the buffer, not re-run the server scan."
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
        XCTAssertLessThanOrEqual(
            remoteInterface.readOperationCount,
            itemCount + 2,
            "New enumerator instances must drain the persisted snapshot without re-reading the server."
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

    func testContainerChangesReportThePreviousNameOwnerBeforeTheRelocatedPendingEdit() async throws {
        try await assertContainerChangesReportNameOwnersBeforeRelocatingThePendingEdit(chainedMoves: false)
    }

    func testContainerChangesReportChainedNameOwnersBeforeTheRelocatedPendingEdit() async throws {
        try await assertContainerChangesReportNameOwnersBeforeRelocatingThePendingEdit(chainedMoves: true)
    }

    private func assertContainerChangesReportNameOwnersBeforeRelocatingThePendingEdit(chainedMoves: Bool) async throws {
        let pendingID = remoteItemA.identifier
        let previousOwnerID = remoteItemB.identifier
        let reusedName = remoteItemB.name
        let previousOwnerDestination = "renamed-to-a-much-longer-filename.txt"
        Self.dbManager.addItemMetadata(remoteFolder.toItemMetadata(account: Self.account))
        Self.dbManager.addItemMetadata(remoteItemB.toItemMetadata(account: Self.account))
        var pending = remoteItemA.toItemMetadata(account: Self.account)
        pending.status = Status.uploadAwaitingReconciliation.rawValue
        pending.uploaded = false
        Self.dbManager.addItemMetadata(pending)

        var expectedIDs = [previousOwnerID, pendingID]
        var expectedNames = [previousOwnerDestination, reusedName]
        if chainedMoves {
            let firstDestination = "renamed-to-an-even-longer-filename-than-the-next-file.txt"
            remoteItemC.move(to: remoteFolder, renamingTo: previousOwnerDestination)
            Self.dbManager.addItemMetadata(remoteItemC.toItemMetadata(account: Self.account))
            remoteItemC.move(to: remoteFolder, renamingTo: firstDestination)
            expectedIDs.insert(remoteItemC.identifier, at: 0)
            expectedNames.insert(firstDestination, at: 0)
        }
        remoteItemB.move(to: remoteFolder, renamingTo: previousOwnerDestination)
        remoteItemA.move(to: remoteFolder, renamingTo: reusedName)

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: MockRemoteInterface(account: Self.account, rootItem: rootItem),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        observer.suggestedBatchSize = 1
        try await observer.enumerateChanges()

        let updates = observer.changedItems.filter { item in
            expectedIDs.contains(item.itemIdentifier.rawValue)
        }
        XCTAssertEqual(updates.map(\.itemIdentifier.rawValue), expectedIDs)
        XCTAssertEqual(updates.map(\.filename), expectedNames)
        XCTAssertTrue(observer.deletedItemIdentifiers.isEmpty)
        XCTAssertEqual(observer.reportedCountsAtFinish, observer.changedItems.indices.map { $0 + 1 })
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: pendingID)?.status, Status.uploadError.rawValue)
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
