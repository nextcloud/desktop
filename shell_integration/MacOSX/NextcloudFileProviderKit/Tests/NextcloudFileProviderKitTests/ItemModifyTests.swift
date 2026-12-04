//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
@preconcurrency import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
@testable import NextcloudKit
import os
import TestInterface
import UniformTypeIdentifiers
import XCTest

private final class ExclusionMarkerRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var markerWasPresent = false

    func recordMarkerPresence(_ isPresent: Bool) {
        lock.lock()
        defer { lock.unlock() }
        markerWasPresent = isPresent
    }

    var wasPresent: Bool {
        lock.lock()
        defer { lock.unlock() }
        return markerWasPresent
    }
}

final class ItemModifyTests: NextcloudFileProviderKitTestCase {
    private func assertFailedContentModificationRemainsUnuploaded(
        errorCode: Int,
        chunkSize: Int?,
        cancelDuringChunkPreparation: Bool = false,
        cancelDuringUpload: Bool = false,
        keepDownloadedDuringChunkPreparation: Bool? = nil
    ) async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let expectCancellation = cancelDuringChunkPreparation || cancelDuringUpload
        let uploadError: NKError = if cancelDuringUpload, chunkSize == nil {
            NKError(error: URLError(.cancelled))
        } else if expectCancellation {
            .cancelled
        } else {
            NKError(errorCode: errorCode, errorDescription: "Upload did not complete")
        }
        let progress = Progress()
        let session = cancelDuringUpload && chunkSize == nil ? Session(startRequestsImmediately: false) : nil
        let request = session?.upload(Data(), to: "https://example.invalid/resource")
        let urlSession = cancelDuringUpload ? URLSession(configuration: .ephemeral) : nil
        defer { urlSession?.invalidateAndCancel() }
        let observedTask = try urlSession.map { session in
            try observedNetworkTask(in: session, url: XCTUnwrap(URL(string: "https://example.invalid/resource")))
        }
        let chunkDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: chunkDirectory) }
        if cancelDuringChunkPreparation {
            let itemIdentifier = remoteItem.identifier
            remoteInterface.chunkPreparationHandler = {
                if let keepDownloadedDuringChunkPreparation {
                    do {
                        let current = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: itemIdentifier))
                        XCTAssertEqual(current.status, Status.uploading.rawValue)
                        XCTAssertEqual(current.keepDownloaded, !keepDownloadedDuringChunkPreparation)
                        let updated = try XCTUnwrap(Self.dbManager.set(keepDownloaded: keepDownloadedDuringChunkPreparation, for: current))
                        XCTAssertEqual(updated.keepDownloaded, keepDownloadedDuringChunkPreparation)
                    } catch {
                        XCTFail("Could not update pin during chunk preparation: \(error)")
                    }
                }
                progress.cancel()
                let cancelled = await waitForCancellation()
                XCTAssertTrue(cancelled, "Chunk preparation must receive cancellation")
            }
        } else if cancelDuringUpload {
            remoteInterface.uploadRequest = request
            remoteInterface.uploadTask = observedTask?.task
            remoteInterface.chunkUploadDirectory = chunkDirectory
            remoteInterface.chunkUploadCompletedChunkCount = 1
            remoteInterface.uploadHandler = {
                progress.cancel()
                let cancelled = await waitForCancellation()
                XCTAssertTrue(cancelled, "Cancellation must reach the modify operation")
            }
        } else {
            remoteInterface.uploadError = uploadError
        }
        let originalRemoteData = remoteItem.data

        var itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        itemMetadata.uploaded = true
        itemMetadata.downloaded = true
        if let keepDownloadedDuringChunkPreparation {
            itemMetadata.keepDownloaded = !keepDownloadedDuringChunkPreparation
        }
        Self.dbManager.addItemMetadata(itemMetadata)

        let newContents = Data("Updated content".utf8)
        let newContentsUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try newContents.write(to: newContentsUrl)
        defer { try? FileManager.default.removeItem(at: newContentsUrl) }

        var targetMetadata = itemMetadata
        targetMetadata.size = Int64(newContents.count)
        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let targetItem = Item(
            metadata: targetMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.contents],
            contents: newContentsUrl,
            forcedChunkSize: chunkSize,
            progress: progress,
            dbManager: Self.dbManager
        )

        XCTAssertNil(modifiedItem)
        XCTAssertNotNil(error)
        if expectCancellation {
            XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
            XCTAssertTrue(progress.isCancelled)
            XCTAssertEqual(remoteInterface.uploadOperationCount, cancelDuringUpload ? 1 : 0)
        }
        if cancelDuringUpload {
            let completion = try XCTUnwrap(observedTask?.completion)
            let cancellationCode = try await nextTestValue(from: completion)
            XCTAssertEqual(cancellationCode, NSURLErrorCancelled)
            if chunkSize == nil {
                XCTAssertTrue(try XCTUnwrap(request).isCancelled)
            }
            let uploadIds = try XCTUnwrap(Self.dbManager.remoteChunkStoreFolderNames())
                .filter { $0.hasPrefix(chunkUploadIdentifierPrefix(forItemWithIdentifier: itemMetadata.ocId)) }
            let remainingChunks = try Set(uploadIds).flatMap { uploadId in
                try XCTUnwrap(Self.dbManager.remoteFileChunks(uploadId: uploadId))
            }
            let expectedRemainingCount = chunkSize.map { max(0, Int(ceil(Double(newContents.count) / Double($0))) - 1) } ?? 0
            XCTAssertEqual(remainingChunks.count, expectedRemainingCount)
            for chunk in remainingChunks {
                XCTAssertTrue(FileManager.default.fileExists(atPath: chunkDirectory.appendingPathComponent(chunk.fileName).path))
            }
        }
        let storedMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: itemMetadata.ocId))
        XCTAssertFalse(storedMetadata.uploaded)
        XCTAssertTrue(storedMetadata.downloaded)
        XCTAssertEqual(storedMetadata.status, Status.uploadError.rawValue)
        XCTAssertEqual(storedMetadata.sessionError, uploadError.errorDescription)
        XCTAssertEqual(storedMetadata.etag, itemMetadata.etag)
        if let keepDownloadedDuringChunkPreparation {
            XCTAssertEqual(storedMetadata.keepDownloaded, keepDownloadedDuringChunkPreparation)
        }
        XCTAssertEqual(remoteItem.data, originalRemoteData)
    }

    static let account = Account(
        user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd"
    )

    lazy var rootItem = MockRemoteItem.rootItem(account: Self.account)
    lazy var rootTrashItem = MockRemoteItem.rootTrashItem(account: Self.account)

    var remoteFolder: MockRemoteItem!
    var remoteItem: MockRemoteItem!
    var remoteTrashItem: MockRemoteItem!
    var remoteTrashFolder: MockRemoteItem!
    var remoteTrashFolderChildItem: MockRemoteItem!

    static let dbManager = try! FilesDatabaseManager(account: account, databaseDirectory: makeDatabaseDirectory(), fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"), log: FileProviderLogMock())

    override func setUp() {
        super.setUp()
        setUpDatabase(Self.dbManager)

        remoteItem = MockRemoteItem(
            identifier: "item",
            versionIdentifier: "0",
            name: "item.txt",
            remotePath: Self.account.davFilesUrl + "/item.txt",
            data: "Hello, World!".data(using: .utf8),
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        remoteFolder = MockRemoteItem(
            identifier: "folder",
            name: "folder",
            remotePath: Self.account.davFilesUrl + "/folder",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        remoteTrashItem = MockRemoteItem(
            identifier: "trashItem",
            versionIdentifier: "0",
            name: "trashItem.txt (trashed)",
            remotePath: Self.account.trashUrl + "/trashItem.txt (trashed)",
            data: "Hello, World!".data(using: .utf8),
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl,
            trashbinOriginalLocation: "folder/trashItem.txt"
        )
        remoteTrashFolder = MockRemoteItem(
            identifier: "trashedFolder",
            versionIdentifier: "0",
            name: "trashedFolder (trashed)",
            remotePath: Self.account.trashUrl + "/trashedFolder (trashed)",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl,
            trashbinOriginalLocation: "trashedFolder"
        )
        remoteTrashFolderChildItem = MockRemoteItem(
            identifier: "trashChildItem",
            versionIdentifier: "0",
            name: "trashChildItem.txt",
            remotePath: remoteTrashFolder.remotePath + "/trashChildItem.txt",
            data: "Hello world, I'm trash!".data(using: .utf8),
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl,
            trashbinOriginalLocation: "trashedFolder/trashChildItem.txt"
        )

        rootItem.children = [remoteItem, remoteFolder]
        rootTrashItem.children = [remoteTrashItem, remoteTrashFolder]
        remoteItem.parent = rootItem
        remoteFolder.parent = rootItem
        remoteTrashFolder.children = [remoteTrashFolderChildItem]
        remoteTrashFolderChildItem.parent = remoteTrashFolder
    }

    func testFailedContentModificationRemainsUnuploaded() async throws {
        try await assertFailedContentModificationRemainsUnuploaded(errorCode: 500, chunkSize: nil)
        try await assertFailedContentModificationRemainsUnuploaded(errorCode: 500, chunkSize: 2)
    }

    func testCancelledContentModificationRemainsUnuploaded() async throws {
        try await assertFailedContentModificationRemainsUnuploaded(errorCode: NSURLErrorCancelled, chunkSize: nil)
        try await assertFailedContentModificationRemainsUnuploaded(errorCode: NSURLErrorCancelled, chunkSize: 2)
    }

    func testCancellationDuringChunkPreparationRemainsUnuploaded() async throws {
        try await assertFailedContentModificationRemainsUnuploaded(errorCode: NSURLErrorCancelled, chunkSize: 2, cancelDuringChunkPreparation: true)
    }

    func testCancellationDuringChunkPreparationPreservesConcurrentPinChanges() async throws {
        for keepDownloaded in [true, false] {
            try await assertFailedContentModificationRemainsUnuploaded(
                errorCode: NSURLErrorCancelled,
                chunkSize: 2,
                cancelDuringChunkPreparation: true,
                keepDownloadedDuringChunkPreparation: keepDownloaded
            )
        }
    }

    func testCancelledUploadRemainsUnuploadedAfterPaginatedListing() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let listingInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, pagination: true)
        let progress = Progress()
        let log = FileProviderLogMock()
        let dbManager = Self.dbManager
        var metadata = remoteItem.toItemMetadata(account: Self.account)
        metadata.downloaded = true
        dbManager.addItemMetadata(metadata)
        let ocId = metadata.ocId
        let localETag = metadata.etag
        let localSize = metadata.size
        let remoteETag = "concurrent-server-version"
        let remoteContents = Data("Newer contents from another device".utf8)

        let contents = Data("Updated content".utf8)
        let contentsURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try contents.write(to: contentsURL)
        defer { try? FileManager.default.removeItem(at: contentsURL) }
        var targetMetadata = metadata
        targetMetadata.size = Int64(contents.count)
        let item = Item(metadata: metadata, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: dbManager)
        let target = Item(metadata: targetMetadata, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: dbManager)

        @Sendable func assertPageReportsPendingUpload() async {
            let page = await Enumerator.readServerUrl(
                Self.account.davFilesUrl,
                pageSettings: (nil, 0, 100),
                account: Self.account,
                remoteInterface: listingInterface,
                dbManager: dbManager,
                log: log
            )
            XCTAssertNil(page.error)
            let listed = page.metadatas?.first { $0.ocId == ocId }
            XCTAssertEqual(listed?.uploaded, false)
            XCTAssertEqual(listed?.etag, localETag)
            XCTAssertEqual(listed?.size, localSize)
        }

        remoteInterface.uploadHandler = {
            // Another device changes the server copy while the PUT is paused.
            let remoteCopy = listingInterface.rootItem?.children.first { $0.identifier == ocId }
            remoteCopy?.versionIdentifier = remoteETag
            remoteCopy?.data = remoteContents
            await assertPageReportsPendingUpload()
            progress.cancel()
            let cancelled = await waitForCancellation()
            XCTAssertTrue(cancelled, "Cancellation must reach the upload")
        }

        let (modifiedItem, error) = await item.modify(
            itemTarget: target,
            changedFields: [.contents],
            contents: contentsURL,
            forcedChunkSize: contents.count,
            progress: progress,
            dbManager: dbManager
        )

        XCTAssertNil(modifiedItem)
        XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
        await assertPageReportsPendingUpload()
        let stored = try XCTUnwrap(dbManager.itemMetadata(ocId: ocId))
        XCTAssertFalse(stored.uploaded)
        XCTAssertEqual(stored.status, Status.uploadError.rawValue)
        XCTAssertEqual(stored.etag, localETag)
        XCTAssertEqual(stored.size, localSize)
        XCTAssertEqual(remoteItem.data, remoteContents)
    }

    func testCancellationDuringUploadRemainsUnuploaded() async throws {
        try await assertFailedContentModificationRemainsUnuploaded(errorCode: NSURLErrorCancelled, chunkSize: nil, cancelDuringUpload: true)
        try await assertFailedContentModificationRemainsUnuploaded(errorCode: NSURLErrorCancelled, chunkSize: 2, cancelDuringUpload: true)
    }

    func testOlderUploadCannotCompleteNewerEdit() async throws {
        try await assertOlderUploadLeavesNewerEditPending(uploadError: nil)
    }

    func testOlderUploadFailureCannotResetNewerEdit() async throws {
        try await assertOlderUploadLeavesNewerEditPending(
            uploadError: NKError(statusCode: 500, fallbackDescription: "Upload failed")
        )
    }

    private func assertOlderUploadLeavesNewerEditPending(uploadError: NKError?) async throws {
        let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remote.uploadError = uploadError
        let cached = remoteItem.toItemMetadata(account: Self.account)
        let dbManager = Self.dbManager
        dbManager.addItemMetadata(cached)
        let item = Item(
            metadata: cached,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remote,
            dbManager: dbManager
        )
        let editedContents = Data("First edit".utf8)
        let contentsURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: contentsURL) }
        try editedContents.write(to: contentsURL)

        remote.uploadHandler = {
            guard let firstAttempt = dbManager.itemMetadata(ocId: cached.ocId),
                  let newerAttempt = dbManager.setStatusForItemMetadata(firstAttempt, status: .uploading)
            else {
                XCTFail("Could not start the newer edit")
                return
            }
            XCTAssertEqual(firstAttempt.session?.isEmpty, false)
            XCTAssertNotEqual(newerAttempt.session, firstAttempt.session)
        }

        let (modified, error) = await item.modify(
            itemTarget: item,
            baseVersion: item.itemVersion,
            changedFields: [.contents],
            contents: contentsURL,
            dbManager: dbManager
        )

        XCTAssertNil(modified)
        if uploadError == nil {
            XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
            XCTAssertEqual(remoteItem.data, editedContents)
        } else {
            XCTAssertNotNil(error)
        }
        XCTAssertEqual(remote.uploadOperationCount, 1)
        let stored = try XCTUnwrap(dbManager.itemMetadata(ocId: cached.ocId))
        XCTAssertEqual(stored.etag, cached.etag)
        XCTAssertEqual(stored.status, Status.uploading.rawValue)
        XCTAssertFalse(stored.uploaded)
        XCTAssertEqual(stored.session?.isEmpty, false)
    }

    func testConcurrentEditCannotMoveOrUploadWhileAnotherEditIsWriting() async throws {
        let account = Self.account
        let dbManager = Self.dbManager
        let activeRemote = MockRemoteInterface(account: account, rootItem: rootItem)
        let retryRemote = MockRemoteInterface(account: account, rootItem: rootItem)
        let original = remoteItem.toItemMetadata(account: account)
        dbManager.addItemMetadata(original)

        let item = Item(
            metadata: original,
            parentItemIdentifier: .rootContainer,
            account: account,
            remoteInterface: activeRemote,
            dbManager: dbManager
        )
        let retryItem = Item(
            metadata: original,
            parentItemIdentifier: .rootContainer,
            account: account,
            remoteInterface: retryRemote,
            dbManager: dbManager
        )
        var renamed = original
        renamed.apply(fileName: "retry.txt")
        let retryTarget = Item(
            metadata: renamed,
            parentItemIdentifier: .rootContainer,
            account: account,
            remoteInterface: retryRemote,
            dbManager: dbManager
        )
        let contents = Data("Active edit".utf8)
        let contentsURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try contents.write(to: contentsURL)
        defer { try? FileManager.default.removeItem(at: contentsURL) }

        activeRemote.uploadHandler = {
            let (reported, error) = await retryItem.modify(
                itemTarget: retryTarget,
                changedFields: [.filename, .contents],
                contents: contentsURL,
                dbManager: dbManager
            )
            XCTAssertNil(reported)
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteUnknown)
            XCTAssertNil(retryRemote.lastMoveRemotePathSource)
            XCTAssertEqual(retryRemote.uploadOperationCount, 0)
        }

        let (reported, error) = await item.modify(
            itemTarget: item,
            changedFields: [.contents],
            contents: contentsURL,
            dbManager: dbManager
        )

        XCTAssertNil(error)
        XCTAssertEqual(reported?.filename, original.fileName)
        XCTAssertEqual(remoteItem.data, contents)
        XCTAssertEqual(activeRemote.uploadOperationCount, 1)
        XCTAssertFalse(dbManager.hasActiveItemModification(ocId: original.ocId))
    }

    func testCancellationDuringSuccessfulChunkAssemblyPersistsModifiedItem() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let progress = Progress()
        let chunksDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        remoteInterface.chunkUploadDirectory = chunksDirectory
        defer { try? FileManager.default.removeItem(at: chunksDirectory) }
        remoteInterface.chunkAssemblyHandler = {
            progress.cancel()
            let cancelled = await waitForCancellation()
            XCTAssertTrue(cancelled, "Assembly must receive cancellation")
        }
        var metadata = remoteItem.toItemMetadata(account: Self.account)
        metadata.uploaded = true
        metadata.downloaded = true
        Self.dbManager.addItemMetadata(metadata)
        let originalETag = metadata.etag
        let uploadedItemIdentifier = metadata.ocId
        remoteInterface.uploadHandler = {
            remoteInterface.rootItem?.children.first { $0.identifier == uploadedItemIdentifier }?.versionIdentifier = "assembled-etag"
        }
        let contents = Data("Updated content".utf8)
        let contentsURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try contents.write(to: contentsURL)
        defer { try? FileManager.default.removeItem(at: contentsURL) }
        var targetMetadata = metadata
        targetMetadata.size = Int64(contents.count)
        let item = Item(metadata: metadata, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager)
        let target = Item(metadata: targetMetadata, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager)

        let (modifiedItem, error) = await item.modify(
            itemTarget: target,
            changedFields: [.contents],
            contents: contentsURL,
            forcedChunkSize: 3,
            progress: progress,
            dbManager: Self.dbManager
        )

        XCTAssertTrue(progress.isCancelled)
        XCTAssertNil(error)
        let modified = try XCTUnwrap(modifiedItem)
        let stored = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: metadata.ocId))
        XCTAssertEqual(modified.itemIdentifier.rawValue, metadata.ocId)
        XCTAssertEqual(stored.etag, remoteItem.versionIdentifier)
        XCTAssertNotEqual(stored.etag, originalETag)
        XCTAssertEqual(stored.size, Int64(contents.count))
        XCTAssertTrue(stored.uploaded)
        XCTAssertTrue(stored.downloaded)
        XCTAssertEqual(stored.status, Status.normal.rawValue)
        XCTAssertEqual(stored.sessionError, "")
        XCTAssertEqual(remoteItem.data, contents)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: chunksDirectory.path))
        XCTAssertTrue(try XCTUnwrap(Self.dbManager.remoteChunkStoreFolderNames()).isEmpty)
    }

    func testModifyFile() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        let folderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(folderMetadata)

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        let newContents = "Hello, New World!".data(using: .utf8)
        let newContentsUrl = FileManager.default.temporaryDirectory.appendingPathComponent("test")
        try newContents?.write(to: newContentsUrl)

        var targetItemMetadata = SendableItemMetadata(value: itemMetadata)
        targetItemMetadata.name = "item-renamed.txt" // Renamed
        targetItemMetadata.fileName = "item-renamed.txt" // Renamed
        targetItemMetadata.fileNameView = "item-renamed.txt" // Renamed
        targetItemMetadata.serverUrl = Self.account.davFilesUrl + "/folder" // Move
        targetItemMetadata.date = .init()
        targetItemMetadata.size = try Int64(XCTUnwrap(newContents?.count))

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let targetItem = Item(
            metadata: targetItemMetadata,
            parentItemIdentifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItemMaybe, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.filename, .contents, .parentItemIdentifier, .contentModificationDate],
            contents: newContentsUrl,
            dbManager: Self.dbManager
        )
        XCTAssertNil(error)
        let modifiedItem = try XCTUnwrap(modifiedItemMaybe)

        XCTAssertEqual(modifiedItem.itemIdentifier, targetItem.itemIdentifier)
        XCTAssertEqual(modifiedItem.filename, targetItem.filename)
        XCTAssertEqual(modifiedItem.parentItemIdentifier, targetItem.parentItemIdentifier)
        XCTAssertEqual(modifiedItem.contentModificationDate, targetItem.contentModificationDate)
        XCTAssertEqual(modifiedItem.documentSize?.intValue, newContents?.count)

        XCTAssertFalse(remoteFolder.children.isEmpty)
        XCTAssertEqual(remoteItem.data, newContents)
        XCTAssertEqual(remoteItem.name, targetItemMetadata.fileName)
        XCTAssertEqual(
            remoteItem.remotePath, targetItemMetadata.serverUrl + "/" + targetItemMetadata.fileName
        )
    }

    func testRetryMoveAndEditUsesRediscoveredFilename() async throws {
        let account = Self.account
        let dbManager = Self.dbManager
        let remoteInterface = MockRemoteInterface(account: account, rootItem: rootItem)
        dbManager.addItemMetadata(remoteFolder.toItemMetadata(account: account))

        let original = remoteItem.toItemMetadata(account: account)
        dbManager.addItemMetadata(original)
        let pending = try XCTUnwrap(dbManager.setStatusForItemMetadata(original, status: .uploading))
        dbManager.recordUploadFailure(
            pending,
            errorDescription: "Not Found",
            staleLockToken: nil,
            serverVersionConflict: false
        )
        let targetBeforeRename = Item(
            metadata: original,
            parentItemIdentifier: .init(remoteFolder.identifier),
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager
        )

        let rediscoveredFilename = "server-renamed.txt"
        remoteItem.name = rediscoveredFilename
        remoteItem.remotePath = account.davFilesUrl + "/" + rediscoveredFilename
        let read = await Enumerator.readServerUrl(
            remoteItem.remotePath,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            depth: .target,
            log: FileProviderLogMock()
        )
        XCTAssertNil(read.error)
        let rediscovered = try XCTUnwrap(dbManager.itemMetadata(ocId: original.ocId))
        XCTAssertEqual(rediscovered.fileName, rediscoveredFilename)
        XCTAssertEqual(rediscovered.status, Status.uploadError.rawValue)
        let currentItem = Item(
            metadata: rediscovered,
            parentItemIdentifier: .rootContainer,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager
        )

        let contents = Data("Pending edit".utf8)
        let contentsURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try contents.write(to: contentsURL)
        defer { try? FileManager.default.removeItem(at: contentsURL) }
        let (modified, error) = await currentItem.modify(
            itemTarget: targetBeforeRename,
            changedFields: [.parentItemIdentifier, .contents],
            contents: contentsURL,
            dbManager: dbManager
        )

        XCTAssertNil(error)
        let expectedPath = remoteFolder.remotePath + "/" + rediscoveredFilename
        XCTAssertEqual(modified?.metadata.remotePath(), expectedPath)
        XCTAssertEqual(dbManager.itemMetadata(ocId: original.ocId)?.remotePath(), expectedPath)
        XCTAssertEqual(remoteItem.remotePath, expectedPath)
        XCTAssertEqual(remoteItem.data, contents)
        XCTAssertEqual(remoteFolder.children.map(\.identifier), [original.ocId])
    }

    func testAcceptedUploadRetryDoesNotReplayMoveAfterServerRelocation() async throws {
        try await assertAcceptedUploadMoveRetry(.replay)
    }

    func testAcceptedUploadRetryUsesListedSHA256WithoutDownloading() async throws {
        try await assertAcceptedUploadMoveRetry(.replay, listedChecksum: .matching)
    }

    func testAcceptedUploadRetryDownloadsWhenListedSHA256IsMalformed() async throws {
        try await assertAcceptedUploadMoveRetry(.replay, listedChecksum: .malformed)
    }

    func testAcceptedUploadRetryWithNewerContentsKeepsRelocatedPath() async throws {
        try await assertAcceptedUploadMoveRetry(.replayWithNewerContents)
    }

    func testAcceptedUploadRetryKeepsServerMoveBackToOriginalSource() async throws {
        try await assertAcceptedUploadMoveRetry(.replayAtOriginalSource)
    }

    func testAcceptedUploadRetryKeepsLocalMoveBackToOriginalSource() async throws {
        try await assertAcceptedUploadMoveRetry(.replayAfterLocalMoveBack)
    }

    func testAcceptedUploadRetryKeepsLocalMoveAfterInterruptedUpload() async throws {
        try await assertAcceptedUploadMoveRetry(.replayAfterInterruptedUploadLocalMove)
    }

    func testAcceptedUploadRetryKeepsReconciledMoveAfterInterruptedUpload() async throws {
        try await assertAcceptedUploadMoveRetry(.replayAfterInterruptedUploadReconciledMove)
    }

    func testNewMoveCanReturnToAcceptedDestinationWithIdenticalContents() async throws {
        try await assertAcceptedUploadMoveRetry(.moveBackWithAcceptedContents)
    }

    func testNewMoveCanReturnToAcceptedDestinationWithNewerContents() async throws {
        try await assertAcceptedUploadMoveRetry(.moveBackWithNewerContents)
    }

    func testNewMoveCanReturnToAcceptedDestinationAfterUnpaginatedListing() async throws {
        try await assertAcceptedUploadMoveRetry(.moveBackWithNewerContents, baseVersionFromFolderListing: true)
    }

    func testRenameOnlyRequestStillMovesPendingUploadAfterServerRelocation() async throws {
        try await assertAcceptedUploadMoveRetry(.renameOnly)
    }

    func testNewRenameWithAcceptedContentsStillAppliesTheNewDestination() async throws {
        try await assertAcceptedUploadMoveRetry(.renameWithContents)
    }

    func testRenameWithAcceptedFilenameStillAppliesInTheNewParent() async throws {
        try await assertAcceptedUploadMoveRetry(.renameInNewParent)
    }

    func testNewRenameAndEditDoesNotMoveAReplacementAtTheSourcePath() async throws {
        try await assertAcceptedUploadMoveRetry(.replacementAtSource)
    }

    func testNewRenameAndEditRetriesWhenSourceMovesAfterVerification() async throws {
        try await assertAcceptedUploadMoveRetry(.sourceMovedDuringReadback)
    }

    func testNewRenameAndEditLeavesDivergentServerVersionAtItsPath() async throws {
        try await assertAcceptedUploadMoveRetry(.divergentContents)
    }

    func testRenameAndEditKeepsExplicitDestinationWithAnOlderVerificationRecord() async throws {
        try await assertAcceptedUploadMoveRetry(.legacyVerification)
    }

    func testOlderVerificationRecordRemembersItsDestinationWhenTheItemIsRediscovered() async throws {
        try await assertAcceptedUploadMoveRetry(.legacyReplay)
    }

    func testRenameAndEditDoesNotMoveASecondDivergentServerVersion() async throws {
        try await assertAcceptedUploadMoveRetry(.guardedServerEdit)
    }

    private enum PendingUploadMoveRequest {
        case replay
        case replayWithNewerContents
        case replayAtOriginalSource
        case replayAfterLocalMoveBack
        case replayAfterInterruptedUploadLocalMove
        case replayAfterInterruptedUploadReconciledMove
        case moveBackWithAcceptedContents
        case moveBackWithNewerContents
        case renameOnly
        case renameWithContents
        case renameInNewParent
        case replacementAtSource
        case sourceMovedDuringReadback
        case divergentContents
        case legacyVerification
        case legacyReplay
        case guardedServerEdit
    }

    private enum ListedUploadChecksum {
        case matching
        case malformed
    }

    private func assertAcceptedUploadMoveRetry(
        _ moveRequest: PendingUploadMoveRequest,
        baseVersionFromFolderListing: Bool = false,
        listedChecksum: ListedUploadChecksum? = nil
    ) async throws {
        let account = Self.account
        let dbManager = Self.dbManager
        let remoteInterface = MockRemoteInterface(account: account, rootItem: rootItem)
        let original = remoteItem.toItemMetadata(account: account)
        dbManager.addItemMetadata(original)
        dbManager.addItemMetadata(remoteFolder.toItemMetadata(account: account))
        var target = original
        target.apply(fileName: "first-target.txt")
        target.serverUrl = remoteFolder.remotePath
        let originalItem = Item(
            metadata: original,
            parentItemIdentifier: .rootContainer,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager
        )
        let originalTarget = Item(
            metadata: target,
            parentItemIdentifier: .init(remoteFolder.identifier),
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager
        )
        let originalFields: NSFileProviderItemFields = [.filename, .parentItemIdentifier, .contents]
        let contents = Data("Accepted edit".utf8)
        let contentsURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try contents.write(to: contentsURL)
        defer { try? FileManager.default.removeItem(at: contentsURL) }
        remoteInterface.omitUploadETag = true
        remoteInterface.downloadError = NKError(statusCode: 503, fallbackDescription: "Unavailable")
        let (_, firstError) = await originalItem.modify(
            itemTarget: originalTarget,
            baseVersion: originalItem.itemVersion,
            changedFields: originalFields,
            contents: contentsURL,
            dbManager: dbManager
        )

        XCTAssertEqual((firstError as? CocoaError)?.code, .fileWriteUnknown)
        XCTAssertEqual(remoteInterface.lastMoveRemotePathSource, original.remotePath())
        XCTAssertEqual(remoteItem.remotePath, target.remotePath())
        XCTAssertEqual(remoteItem.data, contents)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 1)
        var accepted = try XCTUnwrap(dbManager.itemMetadata(ocId: original.ocId))
        XCTAssertTrue(accepted.awaitsUploadVerification)
        if moveRequest == .legacyVerification || moveRequest == .legacyReplay {
            let digest = try XCTUnwrap(accepted.acceptedUploadDigest)
            accepted.session = "verify-upload:\(digest):\(UUID().uuidString)"
            dbManager.addItemMetadata(accepted)
        } else if moveRequest == .guardedServerEdit {
            XCTAssertNotNil(dbManager.recordUploadFailure(
                accepted,
                errorDescription: "Conflict",
                staleLockToken: nil,
                serverVersionConflict: true,
                recovery: .conflict(needsRefresh: true)
            ))
        }

        let resumesInterruptedUpload = moveRequest == .replayAfterInterruptedUploadLocalMove
            || moveRequest == .replayAfterInterruptedUploadReconciledMove
        if resumesInterruptedUpload {
            // Persist an attempt whose process stopped before sending its replacement PUT.
            accepted = try XCTUnwrap(dbManager.setStatusForItemMetadata(
                accepted,
                status: .uploading,
                replacingVerifiedUpload: true
            ))
            XCTAssertEqual(accepted.status, Status.uploading.rawValue)
            XCTAssertTrue(accepted.awaitsUploadVerification)
        }

        let databaseURL = try XCTUnwrap(dbManager.databaseURL)
        let reopened = try FilesDatabaseManager(
            account: account,
            databaseDirectory: databaseURL.deletingLastPathComponent(),
            fileProviderDomainIdentifier: .init(databaseURL.deletingPathExtension().lastPathComponent),
            log: FileProviderLogMock()
        )
        let acceptedETag = "accepted-etag"
        remoteItem.versionIdentifier = acceptedETag
        let otherClient = MockRemoteInterface(account: account, rootItem: rootItem)
        let movesBackLocally = moveRequest == .replayAfterLocalMoveBack || moveRequest == .replayAfterInterruptedUploadLocalMove
        let returnsToOriginalSource = moveRequest == .replayAtOriginalSource || movesBackLocally || resumesInterruptedUpload
        let relocatedPath = returnsToOriginalSource ? original.remotePath() : account.davFilesUrl + "/server-relocated.txt"
        if movesBackLocally {
            let itemAtTarget = Item(
                metadata: accepted,
                parentItemIdentifier: originalTarget.parentItemIdentifier,
                account: account,
                remoteInterface: otherClient,
                dbManager: reopened
            )
            let (moved, moveError) = await itemAtTarget.modify(
                itemTarget: originalItem,
                baseVersion: itemAtTarget.itemVersion,
                changedFields: [.filename, .parentItemIdentifier],
                contents: nil,
                dbManager: reopened
            )
            XCTAssertNil(moveError)
            let movedMetadata = try XCTUnwrap(moved?.metadata)
            XCTAssertEqual(movedMetadata.remotePath(), relocatedPath)
            XCTAssertEqual(movedMetadata.status, Status.uploadError.rawValue)
            XCTAssertEqual(otherClient.lastMoveIfMatchHeader, "\"\(acceptedETag)\"")
            reopened.renameItemMetadata(ocId: original.ocId, newServerUrl: original.serverUrl, newFileName: original.fileName)
            XCTAssertEqual(reopened.itemMetadata(ocId: original.ocId)?.session, movedMetadata.session)
        } else {
            let (_, _, moveError) = await otherClient.move(
                remotePathSource: target.remotePath(),
                remotePathDestination: relocatedPath,
                account: account
            )
            XCTAssertEqual(moveError, .success)
            if moveRequest == .replayAfterInterruptedUploadReconciledMove {
                let moved = try await reopened.reconcileCompletedMove(
                    ocId: original.ocId,
                    sourcePath: target.remotePath(),
                    newServerUrl: original.serverUrl,
                    newFileName: original.fileName,
                    isCancelled: { false }
                )
                XCTAssertEqual(moved.remotePath(), relocatedPath)
                XCTAssertEqual(moved.status, Status.uploadError.rawValue)
            }
        }
        remoteInterface.downloadError = nil
        if let listedChecksum {
            let checksum = try CreateUploadChecksum.header(
                forFileAt: contentsURL.path,
                cancellation: NetworkOperationCancellation(log: FileProviderLogMock())
            )
            XCTAssertEqual(remoteInterface.lastUploadChecksumHeader, checksum)
            remoteInterface.targetChecksumsByPath[relocatedPath] = listedChecksum == .matching ? checksum : "SHA256:invalid"
        }
        var listedVersions = [NSFileProviderItemVersion]()
        let readCount = baseVersionFromFolderListing ? 2 : 1
        for _ in 0 ..< readCount {
            let read = await Enumerator.readServerUrl(
                baseVersionFromFolderListing ? account.davFilesUrl : relocatedPath,
                account: account,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                depth: baseVersionFromFolderListing ? .targetAndDirectChildren : .target,
                log: FileProviderLogMock()
            )
            XCTAssertNil(read.error)
            if baseVersionFromFolderListing {
                let listedMetadata = try XCTUnwrap(read.metadatas?.first { $0.ocId == original.ocId })
                let listedItems = try await [listedMetadata].toFileProviderItems(
                    account: account,
                    remoteInterface: remoteInterface,
                    dbManager: reopened,
                    log: FileProviderLogMock()
                )
                let listedItem = try XCTUnwrap(listedItems.first)
                XCTAssertEqual(listedItem.metadata.remotePath(), relocatedPath)
                listedVersions.append(listedItem.itemVersion)
            }
        }
        if baseVersionFromFolderListing {
            let downloadRead = await Enumerator.readServerUrl(
                account.davFilesUrl,
                account: account,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                expectedDirectoryOcId: rootItem.identifier,
                depth: .targetAndDirectChildren,
                log: FileProviderLogMock()
            )
            XCTAssertNil(downloadRead.error)
            let listedDownload = try XCTUnwrap(downloadRead.metadatas?.first { $0.ocId == original.ocId })
            XCTAssertEqual(listedDownload.etag, acceptedETag)
        }

        let currentItem = await Item.storedItem(
            identifier: originalItem.itemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: reopened,
            log: FileProviderLogMock()
        )
        let current = try XCTUnwrap(currentItem)
        XCTAssertEqual(current.metadata.remotePath(), relocatedPath)
        XCTAssertEqual(current.parentItemIdentifier, .rootContainer)
        for version in listedVersions {
            XCTAssertEqual(version.metadataVersion, current.itemVersion.metadataVersion)
            XCTAssertEqual(version.contentVersion, current.itemVersion.contentVersion)
        }
        if moveRequest == .guardedServerEdit {
            XCTAssertEqual(current.metadata.etag, acceptedETag)
            XCTAssertEqual(current.metadata.uploadRecovery?.conflictNeedsRefresh, false)
        } else {
            XCTAssertTrue(current.metadata.awaitsUploadVerification)
            XCTAssertEqual(current.itemVersion.contentVersion, originalItem.itemVersion.contentVersion)
            XCTAssertNotEqual(current.itemVersion.metadataVersion, originalItem.itemVersion.metadataVersion)
        }

        let replacement: MockRemoteItem?
        if moveRequest == .replacementAtSource {
            let (_, _, remoteRenameError) = await otherClient.move(
                remotePathSource: relocatedPath,
                remotePathDestination: account.davFilesUrl + "/remote-original.txt",
                account: account
            )
            XCTAssertEqual(remoteRenameError, .success)
            let item = MockRemoteItem(
                identifier: "replacement",
                name: current.filename,
                remotePath: relocatedPath,
                account: account.ncKitAccount,
                username: account.username,
                userId: account.id,
                serverUrl: account.serverUrl
            )
            item.parent = rootItem
            rootItem.children.append(item)
            replacement = item
        } else {
            replacement = nil
        }
        let externalContents = Data("External edit".utf8)
        if moveRequest == .divergentContents || moveRequest == .guardedServerEdit {
            remoteItem.versionIdentifier = "external-etag"
            remoteItem.data = externalContents
        }

        let requested: Item
        let requestedFields: NSFileProviderItemFields
        let expectedPath: String
        let replaysAcceptedMove = moveRequest == .replay
            || moveRequest == .legacyReplay
            || moveRequest == .replayWithNewerContents
            || returnsToOriginalSource
        let movesBack = moveRequest == .moveBackWithAcceptedContents || moveRequest == .moveBackWithNewerContents
        if replaysAcceptedMove || movesBack {
            requested = originalTarget
            requestedFields = originalFields
            expectedPath = movesBack ? target.remotePath() : relocatedPath
        } else {
            var rename = current.metadata
            rename.apply(fileName: moveRequest == .renameInNewParent ? target.fileName : "user-rename.txt")
            let parentIdentifier: NSFileProviderItemIdentifier
            if moveRequest == .renameWithContents {
                rename.serverUrl = remoteFolder.remotePath
                parentIdentifier = .init(remoteFolder.identifier)
            } else {
                parentIdentifier = current.parentItemIdentifier
            }
            requested = Item(
                metadata: rename,
                parentItemIdentifier: parentIdentifier,
                account: account,
                remoteInterface: remoteInterface,
                dbManager: reopened
            )
            requestedFields = switch moveRequest {
                case .renameOnly: [.filename]
                case .renameInNewParent: [.filename, .contents]
                default: originalFields
            }
            expectedPath = rename.remotePath()
        }

        let sendsNewerContents = moveRequest == .replayWithNewerContents || moveRequest == .moveBackWithNewerContents
        let expectedContents = sendsNewerContents ? Data("Newer edit".utf8) : contents
        if sendsNewerContents {
            try expectedContents.write(to: contentsURL)
            remoteInterface.omitUploadETag = false
        }
        let newSourcePath = account.davFilesUrl + "/remote-new-source.txt"
        if moveRequest == .sourceMovedDuringReadback {
            remoteInterface.downloadCompletionHandler = {
                let (_, _, moveError) = await otherClient.move(
                    remotePathSource: relocatedPath,
                    remotePathDestination: newSourcePath,
                    account: account
                )
                XCTAssertEqual(moveError, .success)
            }
        }

        let baseVersion: NSFileProviderItemVersion
        if let latestListedVersion = listedVersions.last {
            baseVersion = latestListedVersion
        } else if moveRequest == .legacyReplay {
            let extensionVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
            baseVersion = NSFileProviderItemVersion(
                contentVersion: originalItem.itemVersion.contentVersion,
                metadataVersion: Data("\(original.etag)|\(extensionVersion)".utf8)
            )
        } else {
            baseVersion = moveRequest == .guardedServerEdit || movesBack ? current.itemVersion : originalItem.itemVersion
        }

        let (reported, error) = await current.modify(
            itemTarget: requested,
            baseVersion: baseVersion,
            changedFields: requestedFields,
            contents: moveRequest == .renameOnly ? nil : contentsURL,
            dbManager: reopened
        )

        if let replacement {
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteUnknown)
            XCTAssertEqual(replacement.remotePath, relocatedPath)
            XCTAssertEqual(remoteInterface.lastMoveRemotePathSource, original.remotePath())
            XCTAssertEqual(remoteInterface.uploadOperationCount, 1)
            XCTAssertEqual(reopened.itemMetadata(ocId: original.ocId)?.awaitsUploadVerification, true)
            return
        }
        if moveRequest == .sourceMovedDuringReadback {
            XCTAssertNil(reported)
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteUnknown)
            XCTAssertEqual(remoteItem.remotePath, newSourcePath)
            XCTAssertEqual(remoteInterface.uploadOperationCount, 1)
            XCTAssertEqual(reopened.itemMetadata(ocId: original.ocId)?.awaitsUploadVerification, true)
            return
        }
        if moveRequest == .divergentContents || moveRequest == .guardedServerEdit {
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteUnknown)
            XCTAssertEqual(remoteItem.remotePath, relocatedPath)
            XCTAssertEqual(remoteItem.data, externalContents)
            XCTAssertEqual(remoteInterface.lastMoveRemotePathSource, original.remotePath())
            XCTAssertEqual(remoteInterface.uploadOperationCount, 1)
            return
        }
        XCTAssertNil(error)
        XCTAssertEqual(reported?.metadata.remotePath(), expectedPath)
        let stored = try XCTUnwrap(reopened.itemMetadata(ocId: original.ocId))
        XCTAssertEqual(stored.remotePath(), expectedPath)
        XCTAssertEqual(stored.awaitsUploadVerification, moveRequest == .renameOnly)
        XCTAssertEqual(stored.etag, moveRequest == .renameOnly ? original.etag : acceptedETag)
        XCTAssertEqual(remoteInterface.lastMoveRemotePathSource, replaysAcceptedMove ? original.remotePath() : relocatedPath)
        XCTAssertEqual(remoteInterface.lastMoveIfMatchHeader, replaysAcceptedMove ? nil : "\"\(acceptedETag)\"")
        let expectedDownloads = moveRequest == .renameOnly ? 1 : (replaysAcceptedMove ? 2 : 3)
        XCTAssertEqual(remoteInterface.downloadOperationCount, listedChecksum == .matching ? 1 : expectedDownloads)
        if listedChecksum == .malformed {
            XCTAssertEqual(remoteInterface.lastDownloadIfMatchHeader, "\"\(acceptedETag)\"")
        }
        XCTAssertEqual(remoteInterface.uploadOperationCount, sendsNewerContents ? 2 : 1)
        if sendsNewerContents {
            XCTAssertEqual(remoteInterface.lastUploadIfMatchHeader, "\"\(acceptedETag)\"")
        }
        XCTAssertEqual(remoteItem.remotePath, expectedPath)
        XCTAssertEqual(remoteItem.data, expectedContents)
    }

    /// Real Nextcloud servers echo the upload's `X-OC-Mtime` back via a
    /// `Last-Modified` IMF-fixdate, which collapses to 1 s precision. APFS stores
    /// sub-second mtimes, so if the file provider trusted the server's response
    /// the returned `Item.contentModificationDate` would drift down by hundreds
    /// of milliseconds — and AppKit/NSDocument-based editors (Xcode, TextEdit)
    /// would interpret that drift as "the item has been changed on disk by
    /// another application" right after their own save.
    /// Regression test for that scenario: configure the mock to truncate the
    /// upload response date to 1 s precision, save a sub-second mtime, and
    /// verify the resulting `Item` and the persisted metadata both preserve the
    /// exact local value rather than the truncated one.
    func testModifyFilePreservesLocalContentModificationDateWhenServerTruncates() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.uploadResponseMtimeTruncation = 1.0

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        let newContents = "Hello, New World!".data(using: .utf8)
        let newContentsUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent("modify-precise-mtime")
        try newContents?.write(to: newContentsUrl)

        // Pick a sub-second value the mock will truncate down to `…17.000`.
        let preciseLocalMtime = Date(timeIntervalSince1970: 1_747_564_337.456789)
        var targetItemMetadata = SendableItemMetadata(value: itemMetadata)
        targetItemMetadata.date = preciseLocalMtime
        targetItemMetadata.size = try Int64(XCTUnwrap(newContents?.count))

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let targetItem = Item(
            metadata: targetItemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItemMaybe, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.contents, .contentModificationDate],
            contents: newContentsUrl,
            dbManager: Self.dbManager
        )
        XCTAssertNil(error)
        let modifiedItem = try XCTUnwrap(modifiedItemMaybe)

        XCTAssertEqual(modifiedItem.contentModificationDate, preciseLocalMtime)

        // Belt-and-braces: also confirm we did *not* take the mock server's
        // truncated value. If this is ever equal to the precise value the test
        // is moot, so guard against that too.
        let truncatedResponse = Date(
            timeIntervalSince1970: preciseLocalMtime.timeIntervalSince1970.rounded(.down)
        )
        XCTAssertNotEqual(truncatedResponse, preciseLocalMtime)
        XCTAssertNotEqual(modifiedItem.contentModificationDate, truncatedResponse)

        let persisted = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: itemMetadata.ocId))
        XCTAssertEqual(persisted.date, preciseLocalMtime)
    }

    /// Modify-path counterpart of `testCreateFileRefusedByQuotaReportsToMainApp`: the extension
    /// must surface a per-item + per-folder summary report to the main app over XPC when an
    /// already-uploaded file is rewritten with content the server can no longer accept.
    func testModifyFileRefusedByQuotaReportsToMainApp() async throws {
        rootItem.quotaAvailableBytes = 4
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        let newContents = try XCTUnwrap("Hello, much bigger New World!".data(using: .utf8))
        let newContentsUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent("quota-report-modify")
        try newContents.write(to: newContentsUrl)

        var targetItemMetadata = SendableItemMetadata(value: itemMetadata)
        targetItemMetadata.size = Int64(newContents.count)

        let domainIdentifier = NSFileProviderDomainIdentifier(UUID().uuidString)
        let domain = NSFileProviderDomain(
            identifier: domainIdentifier,
            displayName: "test"
        )
        let proxy = QuotaCapturingAppProxy()

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let targetItem = Item(
            metadata: targetItemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.contents, .contentModificationDate],
            contents: newContentsUrl,
            domain: domain,
            dbManager: Self.dbManager,
            appProxy: proxy
        )

        XCTAssertNil(modifiedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .insufficientQuota)
        XCTAssertEqual(proxy.capturedItems.count, 1)
        XCTAssertEqual(proxy.capturedItems.first?.fileName, "item.txt")
        XCTAssertEqual(proxy.capturedItems.first?.fileBytes, Int64(newContents.count))
        XCTAssertEqual(proxy.capturedSummaryDomains, [domainIdentifier.rawValue])
    }

    /// Pre-flight quota gate on the modify path: when the parent's `quotaAvailableBytes`
    /// is below the new local content size, refuse the upload up-front with
    /// `.insufficientQuota` and leave the remote item untouched.
    /// See nextcloud/desktop#9598.
    func testModifyFileBlockedByInsufficientQuota() async throws {
        rootItem.quotaAvailableBytes = 4 // less than the new content we're about to push
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        let originalRemoteData = remoteItem.data
        let newContents = try XCTUnwrap("Hello, much bigger New World!".data(using: .utf8))
        let newContentsUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent("quota-blocked-modify")
        try newContents.write(to: newContentsUrl)

        var targetItemMetadata = SendableItemMetadata(value: itemMetadata)
        targetItemMetadata.size = Int64(newContents.count)

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let targetItem = Item(
            metadata: targetItemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.contents, .contentModificationDate],
            contents: newContentsUrl,
            dbManager: Self.dbManager
        )

        XCTAssertNil(modifiedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .insufficientQuota)
        // The remote bytes must not have been touched by the refused upload.
        XCTAssertEqual(remoteItem.data, originalRemoteData)
    }

    /// When the server returns 404 during an upload (the parent folder was renamed
    /// on another client while the file was open), the extension must:
    ///   - clear the stale lock token so the next attempt goes without an If: header
    ///   - return cannotSynchronize, not noSuchItem — the file still exists at a new path
    ///
    /// Regression test for the race condition described in nextcloud/desktop#9987.
    func testModifyWith404ClearsLockTokenAndReturnsCannotSynchronize() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.uploadError = NKError(statusCode: 404, fallbackDescription: "Not Found")

        var itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        itemMetadata.lockToken = "opaquelocktoken:stale-token-from-old-path"
        itemMetadata.uploaded = true
        itemMetadata.downloaded = true
        Self.dbManager.addItemMetadata(itemMetadata)

        let newContentsUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent("modify-404-test")
        try "Updated content".write(to: newContentsUrl, atomically: true, encoding: .utf8)

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let targetItem = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.contents, .contentModificationDate],
            contents: newContentsUrl,
            dbManager: Self.dbManager
        )

        XCTAssertNil(modifiedItem)
        XCTAssertEqual(
            (error as? NSFileProviderError)?.code, .cannotSynchronize,
            "404 during modify must surface as cannotSynchronize, not noSuchItem"
        )
        let updatedMetadata = Self.dbManager.itemMetadata(ocId: itemMetadata.ocId)
        XCTAssertNil(
            updatedMetadata?.lockToken,
            "Lock token must be cleared when the upload path is gone"
        )
    }

    func testModifyWith412ClearsLockToken() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.uploadError = NKError(statusCode: 412, fallbackDescription: "Precondition Failed")

        var itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        itemMetadata.lockToken = "opaquelocktoken:stale-token"
        itemMetadata.uploaded = true
        itemMetadata.downloaded = true
        Self.dbManager.addItemMetadata(itemMetadata)

        let newContentsUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent("modify-412-test")
        try "Updated content".write(to: newContentsUrl, atomically: true, encoding: .utf8)

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let targetItem = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.contents, .contentModificationDate],
            contents: newContentsUrl,
            dbManager: Self.dbManager
        )

        XCTAssertNil(modifiedItem)
        // The lock token is the upload precondition, so the pre-lock base etag is not
        // also sent as If-Match. A 412 therefore keeps its stale-lock meaning.
        XCTAssertNil(remoteInterface.lastUploadIfMatchHeader)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
        let updatedMetadata = Self.dbManager.itemMetadata(ocId: itemMetadata.ocId)
        XCTAssertNil(updatedMetadata?.lockToken, "Stale lock token must be cleared on 412.")
    }

    /// With conflict detection active, the content upload must carry an
    /// `If-Match` precondition set to the (quoted) base etag so the server can
    /// reject a write that would clobber a newer version. On macOS 26+ this is
    /// requested by the system via `.failOnConflict`; on older systems the
    /// heuristic sends it unconditionally.
    func testModifyPassesIfMatchWhenConflictDetectionActive() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        let newContentsUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent("modify-ifmatch-sent")
        try "Updated content".write(to: newContentsUrl, atomically: true, encoding: .utf8)

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let targetItem = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let options: NSFileProviderModifyItemOptions = if #available(macOS 26.0, *) {
            .failOnConflict
        } else {
            []
        }

        let (modifiedItem, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.contents, .contentModificationDate],
            contents: newContentsUrl,
            options: options,
            dbManager: Self.dbManager
        )

        XCTAssertNil(error)
        XCTAssertNotNil(modifiedItem)
        XCTAssertEqual(
            remoteInterface.lastUploadIfMatchHeader, "\"0\"",
            "Content upload must carry If-Match set to the quoted base etag."
        )
    }

    /// The server changes the etag while acquiring an exclusive token lock, but
    /// File Provider correctly supplies the version from which the document was
    /// opened. The token must be the only write precondition for that owner upload;
    /// combining it with the pre-lock etag would reject the first save.
    func testModifyWithLockTokenDoesNotPassPreLockIfMatch() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        var itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        itemMetadata.etag = "etag-after-lock"
        itemMetadata.fileProviderContentVersion = "etag-before-lock"
        itemMetadata.lockToken = "files_lock/test-token"
        Self.dbManager.addItemMetadata(itemMetadata)

        let newContentsUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent("modify-locked-with-pre-lock-version")
        try "Updated content".write(to: newContentsUrl, atomically: true, encoding: .utf8)

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let targetItem = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let baseVersion = NSFileProviderItemVersion(
            contentVersion: Data("etag-before-lock".utf8),
            metadataVersion: Data("etag-before-lock".utf8)
        )
        let options: NSFileProviderModifyItemOptions = if #available(macOS 26.0, *) {
            .failOnConflict
        } else {
            []
        }

        let (modifiedItem, error) = await item.modify(
            itemTarget: targetItem,
            baseVersion: baseVersion,
            changedFields: [.contents, .contentModificationDate],
            contents: newContentsUrl,
            options: options,
            dbManager: Self.dbManager
        )

        XCTAssertNil(error)
        XCTAssertNotNil(modifiedItem)
        XCTAssertNil(remoteInterface.lastUploadIfMatchHeader)
        XCTAssertEqual(
            remoteInterface.lastUploadIfHeader,
            "<\(remoteItem.remotePath)> (<opaquelocktoken:files_lock/test-token>)"
        )
        XCTAssertEqual(modifiedItem?.metadata.fileProviderContentVersion, modifiedItem?.metadata.etag)
        XCTAssertNotEqual(modifiedItem?.itemVersion.contentVersion, Data("etag-before-lock".utf8))
    }

    /// macOS 26+: a 412 from the server while `If-Match` was sent means the
    /// server copy changed under us. With `.failOnConflict` the extension must
    /// return `.localVersionConflictingWithServer` so the system creates a conflict
    /// copy — and must not commit the rejected upload.
    func testModifyNativeConflictReturnsLocalVersionConflict() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("Native fail-on-conflict requires macOS 26+")
        }

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.uploadError = NKError(statusCode: 412, fallbackDescription: "Precondition Failed")

        var itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        itemMetadata.uploaded = true
        itemMetadata.downloaded = true
        Self.dbManager.addItemMetadata(itemMetadata)

        let newContentsUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent("modify-native-conflict")
        try "Updated content".write(to: newContentsUrl, atomically: true, encoding: .utf8)

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let targetItem = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.contents, .contentModificationDate],
            contents: newContentsUrl,
            options: .failOnConflict,
            dbManager: Self.dbManager
        )

        XCTAssertNil(modifiedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .localVersionConflictingWithServer)
        XCTAssertEqual(remoteInterface.lastUploadIfMatchHeader, "\"0\"")

        let updated = Self.dbManager.itemMetadata(ocId: itemMetadata.ocId)
        XCTAssertNotEqual(
            updated?.status, Status.normal.rawValue,
            "A rejected upload must not be committed as a normal, synced item."
        )

        remoteItem.versionIdentifier = "server-after-conflict"
        let read = await Enumerator.readServerUrl(
            remoteItem.remotePath,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            depth: .target,
            log: FileProviderLogMock()
        )

        XCTAssertNil(read.error)
        XCTAssertEqual(read.changes?.updated.first?.etag, remoteItem.versionIdentifier)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: itemMetadata.ocId)?.etag, remoteItem.versionIdentifier)
    }

    /// macOS < 26: no conflict-copy contract exists, so a detected conflict
    /// (412 while `If-Match` was sent) must fail transiently — an NSCocoaError
    /// outside the resolvable NSFileProviderError set — so the system re-drives the
    /// edit after re-enumeration instead of silently overwriting the server copy.
    func testModifyHeuristicConflictReturnsTransientError() async throws {
        guard #unavailable(macOS 26.0) else {
            throw XCTSkip("Below-26 heuristic path; macOS 26+ uses the native mechanism.")
        }

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.uploadError = NKError(statusCode: 412, fallbackDescription: "Precondition Failed")

        var itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        itemMetadata.uploaded = true
        itemMetadata.downloaded = true
        Self.dbManager.addItemMetadata(itemMetadata)

        let newContentsUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent("modify-heuristic-conflict")
        try "Updated content".write(to: newContentsUrl, atomically: true, encoding: .utf8)

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let targetItem = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.contents, .contentModificationDate],
            contents: newContentsUrl,
            dbManager: Self.dbManager
        )

        XCTAssertNil(modifiedItem)
        let nsError = error as NSError?
        XCTAssertEqual(nsError?.domain, NSCocoaErrorDomain)
        XCTAssertEqual(nsError?.code, NSFileWriteUnknownError)
        XCTAssertEqual(remoteInterface.lastUploadIfMatchHeader, "\"0\"")
    }

    func testModifyWith423ClearsLockToken() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.uploadError = NKError(statusCode: 423, fallbackDescription: "Locked")

        var itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        itemMetadata.lockToken = "opaquelocktoken:stale-token"
        itemMetadata.uploaded = true
        itemMetadata.downloaded = true
        Self.dbManager.addItemMetadata(itemMetadata)

        let newContentsUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent("modify-423-test")
        try "Updated content".write(to: newContentsUrl, atomically: true, encoding: .utf8)

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let targetItem = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.contents, .contentModificationDate],
            contents: newContentsUrl,
            dbManager: Self.dbManager
        )

        XCTAssertNil(modifiedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
        let updatedMetadata = Self.dbManager.itemMetadata(ocId: itemMetadata.ocId)
        XCTAssertNil(updatedMetadata?.lockToken, "Stale lock token must be cleared on 423.")
    }

    func testModifyFolder() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        let remoteFolderB = MockRemoteItem(
            identifier: "folder-b",
            name: "folder-b",
            remotePath: Self.account.davFilesUrl + "/folder-b",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )

        rootItem.children = [remoteFolder, remoteFolderB]
        remoteFolder.parent = rootItem
        remoteFolderB.parent = rootItem

        remoteFolder.children = [remoteItem]
        remoteItem.parent = remoteFolder

        let folderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(folderMetadata)

        let folderBMetadata = remoteFolderB.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(folderBMetadata)

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        let testingUrl = FileManager.default.temporaryDirectory.appendingPathComponent("nctest-dir")
        do {
            try FileManager.default.createDirectory(
                atPath: testingUrl.path, withIntermediateDirectories: true, attributes: nil
            )
        } catch {
            print(error.localizedDescription)
        }

        var modifiedFolderMetadata = SendableItemMetadata(value: folderMetadata)
        modifiedFolderMetadata.apply(fileName: "folder-renamed")
        modifiedFolderMetadata.serverUrl = remoteFolderB.remotePath

        let folderItem = Item(
            metadata: folderMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let targetFolderItem = Item(
            metadata: modifiedFolderMetadata,
            parentItemIdentifier: .init(remoteFolderB.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedFolderMaybe, error) = await folderItem.modify(
            itemTarget: targetFolderItem,
            changedFields: [.filename, .contents, .parentItemIdentifier, .contentModificationDate],
            contents: nil,
            dbManager: Self.dbManager
        )
        XCTAssertNil(error)
        let modifiedFolder = try XCTUnwrap(modifiedFolderMaybe)

        XCTAssertEqual(modifiedFolder.itemIdentifier, targetFolderItem.itemIdentifier)
        XCTAssertEqual(modifiedFolder.filename, targetFolderItem.filename)
        XCTAssertEqual(modifiedFolder.parentItemIdentifier, targetFolderItem.parentItemIdentifier)
        XCTAssertEqual(modifiedFolder.contentModificationDate, targetFolderItem.contentModificationDate)

        XCTAssertEqual(rootItem.children.count, 1)
        XCTAssertEqual(remoteFolder.children.count, 1)
        XCTAssertEqual(remoteFolderB.children.count, 1)
        XCTAssertEqual(remoteFolder.name, targetFolderItem.filename)
        XCTAssertEqual(
            remoteFolder.remotePath, modifiedFolderMetadata.serverUrl + "/" + modifiedFolderMetadata.fileName
        )
        // We do not yet support modification of folder contents
    }

    func testMoveCollisionOmitsCachedLiveDestinationItem() async throws {
        try await assertMove(
            sourceIsDirectory: true,
            hasCachedDestination: true,
            destinationLookup: .listing("other-id"),
            sourceLookup: .listing("source-id"),
            expected: .failure(.filenameCollision)
        )
    }

    func testMoveReconcilesFolderAlreadyAtDestination() async throws {
        try await assertMove(
            sourceIsDirectory: true,
            hasCachedDestination: true,
            destinationLookup: .listing("source-id"),
            sourceLookup: .status(404),
            expected: .success
        )
    }

    func testMoveReconcilesFileWhenSourceWasReplaced() async throws {
        try await assertMove(
            destinationLookup: .listing("source-id"),
            sourceLookup: .listing("replacement-id"),
            expected: .success
        )
    }

    func testMovePreservesNewerCachedPathDuringRecovery() async throws {
        try await assertMove(
            destinationLookup: .listing("source-id"),
            sourceLookup: .status(404),
            cachedSourceNameDuringLookup: "newer.txt",
            expected: .failure(.cannotSynchronize)
        )
    }

    func testMoveReturnsAlreadyReconciledMetadataDuringRecovery() async throws {
        try await assertMove(
            destinationLookup: .listing("source-id"),
            sourceLookup: .status(404),
            cachedSourceNameDuringLookup: "renamed.txt",
            expected: .success
        )
    }

    func testMovePreservesStateWhenBothPathsHaveTheSameIdentifier() async throws {
        try await assertMove(
            sourceIsDirectory: true,
            hasCachedDestination: true,
            destinationLookup: .listing("source-id"),
            sourceLookup: .listing("source-id"),
            expected: .failure(.cannotSynchronize)
        )
    }

    func testMovePreservesStateWhenSourceDisappearsAndDestinationHasAnotherItem() async throws {
        try await assertMove(
            destinationLookup: .listing("other-id"),
            sourceLookup: .status(404),
            expected: .failure(.cannotSynchronize)
        )
    }

    func testMovePreservesStateWhenSourceLookupFails() async throws {
        try await assertMove(
            destinationLookup: .listing("source-id"),
            sourceLookup: .status(403),
            expected: .failure(.cannotSynchronize)
        )
    }

    func testMoveStopsWithoutWritingWhenLookupIsCancelled() async throws {
        try await assertMove(
            destinationLookup: .listing("source-id"),
            sourceLookup: .cancelled,
            expected: .cancelled
        )
    }

    func testMoveStopsWithoutWritingWhenProgressIsCancelled() async throws {
        try await assertMove(
            destinationLookup: .listing("source-id"),
            sourceLookup: .status(404),
            cancelProgressDuringSourceLookup: true,
            expected: .cancelled
        )
    }

    func testMoveReportsServerUnreachableWhenDestinationLookupIsUnavailable() async throws {
        try await assertMove(destinationLookup: .status(503), expected: .failure(.serverUnreachable))
    }

    func testMoveReportsNotAuthenticatedWhenSourceLookupRequiresLogin() async throws {
        try await assertMove(
            destinationLookup: .listing("source-id"),
            sourceLookup: .status(401),
            expected: .failure(.notAuthenticated)
        )
    }

    func testMoveDoesNotTreatUnsupportedLookupAsCollision() async throws {
        try await assertMove(destinationLookup: .status(405), expected: .failure(.cannotSynchronize))
    }

    func testMovePreservesStateWhenDestinationLookupFails() async throws {
        try await assertMove(destinationLookup: .status(404), expected: .failure(.cannotSynchronize))
    }

    func testMovePreservesStateWhenDestinationIdentityIsUnusable() async throws {
        for response in [
            MoveLookupResponse.listing(""),
            .listing("source-id", pathSuffixes: ["-other"]),
            .listing("source-id", pathSuffixes: ["", "-other"])
        ] {
            try await assertMove(destinationLookup: response, expected: .failure(.cannotSynchronize))
        }
    }

    func testMoveReportsCannotSynchronizeWhenLocked() async throws {
        try await assertMove(statusCode: 423, expected: .failure(.cannotSynchronize))
    }

    private enum ExpectedMoveOutcome: Equatable {
        case success
        case failure(NSFileProviderError.Code)
        case cancelled
    }

    private enum MoveLookupResponse: Sendable {
        case listing(String, pathSuffixes: [String] = [""])
        case status(Int)
        case cancelled

        func respond(to http: MockHTTPURLProtocol, isDirectory: Bool) {
            switch self {
                case let .status(code):
                    http.respond(status: code)
                case .cancelled:
                    http.client?.urlProtocol(http, didFailWithError: URLError(.cancelled))
                case let .listing(ocId, pathSuffixes):
                    guard let path = http.request.url?.path else {
                        http.respond(status: 400)
                        return
                    }

                    let collection = isDirectory ? "<d:collection/>" : ""
                    let items = pathSuffixes.map { suffix in
                        """
                        <d:response><d:href>\(path)\(suffix)</d:href><d:propstat>
                          <d:prop><oc:id>\(ocId)</oc:id><d:resourcetype>\(collection)</d:resourcetype></d:prop>
                          <d:status>HTTP/1.1 200 OK</d:status>
                        </d:propstat></d:response>
                        """
                    }.joined()
                    let listing = """
                    <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">\(items)</d:multistatus>
                    """
                    http.respond(status: 207, headers: ["Content-Type": "application/xml"], body: Data(listing.utf8))
            }
        }
    }

    private func assertMove(
        statusCode: Int = 412,
        sourceIsDirectory: Bool = false,
        hasCachedDestination: Bool = false,
        destinationLookup: MoveLookupResponse? = nil,
        sourceLookup: MoveLookupResponse? = nil,
        cachedSourceNameDuringLookup: String? = nil,
        cancelProgressDuringSourceLookup: Bool = false,
        expected: ExpectedMoveOutcome
    ) async throws {
        let host = UUID().uuidString.lowercased() + ".example.invalid"
        let account = Account(
            user: "login",
            id: "user-id",
            serverUrl: "https://" + host,
            password: "test"
        )
        let manager = DatabaseTestSuites.makeManager(account: account)
        let sourceName = sourceIsDirectory ? "source" : "source.txt"
        let destinationName = sourceIsDirectory ? "renamed" : "renamed.txt"
        var sourceMetadata = DatabaseTestSuites.makeFile(ocId: "source-id", fileName: sourceName, account: account)
        sourceMetadata.directory = sourceIsDirectory
        sourceMetadata.keepDownloaded = true
        sourceMetadata.lockToken = "stale-lock-token"
        manager.addItemMetadata(sourceMetadata)
        let concurrentMetadata = cachedSourceNameDuringLookup.map { fileName in
            var metadata = sourceMetadata
            metadata.fileName = fileName
            metadata.fileNameView = fileName
            metadata.lockToken = "newer-lock-token"
            return metadata
        }

        let sourcePath = sourceMetadata.remotePath()
        let sourceURL = try XCTUnwrap(URL(string: sourcePath))
        let destinationPath = account.davFilesUrl + "/" + destinationName
        let destinationURL = try XCTUnwrap(URL(string: destinationPath))
        let capabilitiesURL = try XCTUnwrap(URL(string: account.serverUrl + "/ocs/v1.php/cloud/capabilities"))
        let capabilities = Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100,"message":"OK"},"data":{"version":{"string":"32.0.5","minor":0,"micro":5,"major":32},"capabilities":{}}}}"#.utf8)
        let sourceChildId = "source-child"
        let cachedDestinationId = "cached-destination-id"
        let cachedDestinationChildId = "cached-destination-child"
        if sourceIsDirectory {
            manager.addItemMetadata(DatabaseTestSuites.makeFile(
                ocId: sourceChildId,
                fileName: "child.txt",
                serverUrl: sourcePath,
                account: account
            ))
        }
        if hasCachedDestination {
            var cachedMetadata = DatabaseTestSuites.makeFile(
                ocId: cachedDestinationId,
                fileName: destinationName,
                account: account
            )
            cachedMetadata.directory = sourceIsDirectory
            manager.addItemMetadata(cachedMetadata)

            let storedDestination = try XCTUnwrap(
                manager.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: destinationPath)
            )
            XCTAssertEqual(storedDestination.ocId, cachedMetadata.ocId)

            if sourceIsDirectory {
                manager.addItemMetadata(DatabaseTestSuites.makeFile(
                    ocId: cachedDestinationChildId,
                    fileName: "child.txt",
                    serverUrl: destinationPath,
                    account: account
                ))
            }
        }

        let progress = Progress()
        let requests = OSAllocatedUnfairLock(initialState: [URLRequest]())
        MockHTTPURLProtocol.setHandlers(
            forHost: host,
            start: { http in
                if http.request.httpMethod == "GET", http.request.url == capabilitiesURL {
                    http.respond(status: 200, headers: ["Content-Type": "application/json"], body: capabilities)
                    return
                }

                requests.withLock { $0.append(http.request) }
                switch http.request.httpMethod {
                    case "MOVE":
                        http.respond(status: statusCode)
                    case "PROPFIND":
                        if http.request.url == destinationURL, let destinationLookup {
                            destinationLookup.respond(to: http, isDirectory: sourceIsDirectory)
                        } else if http.request.url == sourceURL, let sourceLookup {
                            if let concurrentMetadata {
                                manager.addItemMetadata(concurrentMetadata)
                            }
                            if cancelProgressDuringSourceLookup {
                                progress.cancel()
                            }
                            sourceLookup.respond(to: http, isDirectory: sourceIsDirectory)
                        } else {
                            http.respond(status: 405)
                        }
                    default:
                        http.respond(status: 405)
                }
            },
            stop: { _ in }
        )
        defer { MockHTTPURLProtocol.removeHandlers(forHost: host) }

        let remote = NextcloudKit()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockHTTPURLProtocol.self]
        let session = NKSession(
            nkCommonInstance: remote.nkCommonInstance,
            urlBase: account.serverUrl,
            user: account.username,
            userId: account.id,
            password: account.password,
            account: account.ncKitAccount,
            userAgent: "FileProvider-test",
            groupIdentifier: "",
            httpMaximumConnectionsPerHost: 1,
            httpMaximumConnectionsPerHostInDownload: 1,
            httpMaximumConnectionsPerHostInUpload: 1,
            sessionDataOverride: Alamofire.Session(configuration: configuration)
        )
        remote.nkCommonInstance.nksessions = SynchronizedNKSessionArray([session])
        let item = Item(
            metadata: sourceMetadata,
            parentItemIdentifier: .rootContainer,
            account: account,
            remoteInterface: remote,
            dbManager: manager
        )

        let (moved, error) = await item.move(
            newFileName: destinationName,
            newParentItemIdentifier: .rootContainer,
            newParentItemRemotePath: account.davFilesUrl,
            progress: progress,
            dbManager: manager
        )

        let sentRequests = requests.withLock { $0 }
        let lookedUpURLs = [destinationLookup == nil ? nil : destinationURL, sourceLookup == nil ? nil : sourceURL]
            .compactMap(\.self)
        let moveRequest = try XCTUnwrap(sentRequests.first)
        XCTAssertEqual(moveRequest.httpMethod, "MOVE")
        XCTAssertEqual(moveRequest.url, sourceURL)
        XCTAssertEqual(moveRequest.value(forHTTPHeaderField: "Destination"), destinationPath)
        XCTAssertEqual(moveRequest.value(forHTTPHeaderField: "Overwrite"), "F")
        XCTAssertNil(moveRequest.value(forHTTPHeaderField: "If-Match"))
        let lookupRequests = sentRequests.dropFirst()
        XCTAssertEqual(lookupRequests.map(\.url), lookedUpURLs)
        for request in lookupRequests {
            XCTAssertEqual(request.httpMethod, "PROPFIND")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Depth"), "0")
        }

        let movedSuccessfully = expected == .success
        let latestSourcePath = concurrentMetadata?.remotePath() ?? sourcePath
        let expectedPath = movedSuccessfully ? destinationPath : latestSourcePath
        let storedSource = try XCTUnwrap(manager.itemMetadata(ocId: sourceMetadata.ocId))
        let expectedLockToken = concurrentMetadata?.lockToken ?? (movedSuccessfully ? nil : sourceMetadata.lockToken)
        XCTAssertEqual(storedSource.remotePath(), expectedPath)
        XCTAssertEqual(storedSource.lockToken, expectedLockToken)
        XCTAssertTrue(storedSource.keepDownloaded)
        if sourceIsDirectory {
            XCTAssertEqual(manager.itemMetadata(ocId: sourceChildId)?.serverUrl, expectedPath)
        }
        if hasCachedDestination {
            let cachedDestination = try XCTUnwrap(manager.itemMetadata(ocId: cachedDestinationId))
            XCTAssertEqual(cachedDestination.deleted, movedSuccessfully)
            let cachedDestinationPath = cachedDestination.remotePath()
            if movedSuccessfully {
                XCTAssertNotEqual(cachedDestinationPath, destinationPath)
            } else {
                XCTAssertEqual(cachedDestinationPath, destinationPath)
            }
            if sourceIsDirectory {
                XCTAssertEqual(manager.itemMetadata(ocId: cachedDestinationChildId)?.serverUrl, cachedDestinationPath)
            }
        }

        switch expected {
            case .success:
                XCTAssertNil(error)
                let moved = try XCTUnwrap(moved)
                XCTAssertEqual(moved.itemIdentifier, item.itemIdentifier)
                XCTAssertEqual(moved.filename, destinationName)
            case let .failure(code):
                XCTAssertNil(moved)
                XCTAssertEqual((error as? NSFileProviderError)?.code, code)
                if code == .filenameCollision {
                    let collision = try XCTUnwrap(error as NSError?)
                    XCTAssertFalse(collision.userInfo.values.contains { $0 is any NSFileProviderItem })
                }
            case .cancelled:
                XCTAssertNil(moved)
                XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
        }
    }

    /// Verify the framework callback sequence caused by excluding a remotely synced bundle.
    func testModifyRemoteBundleExclusionDoesNotDeleteRemoteBundle() async throws {
        let bundleFilename = "test.key"
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let remoteBundle = MockRemoteItem(
            identifier: "test-bundle-id",
            name: bundleFilename,
            remotePath: Self.account.davFilesUrl + "/" + bundleFilename,
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        remoteBundle.parent = rootItem
        rootItem.children.append(remoteBundle)

        var bundleMetadata = remoteBundle.toItemMetadata(account: Self.account)
        bundleMetadata.contentType = UTType.bundle.identifier
        Self.dbManager.addItemMetadata(bundleMetadata)

        let bundleItem = Item(
            metadata: bundleMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await bundleItem.modify(
            itemTarget: bundleItem,
            changedFields: [.contents],
            contents: nil,
            dbManager: Self.dbManager
        )

        XCTAssertNotNil(modifiedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertTrue(Self.dbManager.isItemExcludedFromSync(ocId: bundleMetadata.ocId))

        // Returning `.excludedFromSync` makes macOS fetch the package, then call deleteItem.
        // Replacing the metadata here models writes made while that fetch/materialization runs.
        var materializedMetadata = remoteBundle.toItemMetadata(account: Self.account)
        materializedMetadata.contentType = UTType.bundle.identifier
        materializedMetadata.downloaded = true
        Self.dbManager.addItemMetadata(materializedMetadata)
        XCTAssertTrue(Self.dbManager.isItemExcludedFromSync(ocId: bundleMetadata.ocId))

        let storedMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: bundleMetadata.ocId))
        let storedBundle = Item(
            metadata: storedMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let deleteError = await storedBundle.delete(dbManager: Self.dbManager)

        XCTAssertNil(deleteError)
        XCTAssertTrue(rootItem.children.contains { $0.identifier == remoteBundle.identifier })
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: bundleMetadata.ocId)?.deleted, true)
        XCTAssertFalse(Self.dbManager.isItemExcludedFromSync(ocId: bundleMetadata.ocId))
    }

    /// A package on the ignore list is still excluded from sync on modification, but without the bundle warning in the activity view.
    func testModifyIgnoredBundleIsExcludedWithoutBundleReport() async {
        let proxy = ExclusionCapturingAppProxy()
        let (bundleMetadata, modifiedItem, error) = await modifyBundleWithIgnoreList(named: "Talk.key", appProxy: proxy)

        XCTAssertNotNil(modifiedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertTrue(Self.dbManager.isItemExcludedFromSync(ocId: bundleMetadata.ocId))
        XCTAssertTrue(proxy.captured.isEmpty)
    }

    /// A package that is not on the ignore list still produces the bundle warning on modification.
    func testModifyBundleNotOnIgnoreListReportsExclusion() async {
        let proxy = ExclusionCapturingAppProxy()
        let filename = "Presentation.pages"
        let (bundleMetadata, modifiedItem, error) = await modifyBundleWithIgnoreList(named: filename, appProxy: proxy)

        XCTAssertNotNil(modifiedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertTrue(Self.dbManager.isItemExcludedFromSync(ocId: bundleMetadata.ocId))
        XCTAssertEqual(proxy.captured.map(\.fileName), [filename])
        XCTAssertEqual(proxy.captured.first?.reason, ItemExclusionReporter.reasonText(for: .bundle))
    }

    /// A package renamed off the ignore list still produces the bundle warning, because it is refused without being on the list.
    func testModifyRenamedIgnoredBundleReportsExclusion() async {
        let proxy = ExclusionCapturingAppProxy()
        let (bundleMetadata, modifiedItem, error) = await modifyBundleWithIgnoreList(named: "Talk.key", renamingTo: "Talk.pages", appProxy: proxy)

        XCTAssertEqual(modifiedItem?.filename, "Talk.pages")
        XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertTrue(Self.dbManager.isItemExcludedFromSync(ocId: bundleMetadata.ocId))
        XCTAssertEqual(proxy.captured.count, 1)
        XCTAssertEqual(proxy.captured.first?.reason, ItemExclusionReporter.reasonText(for: .bundle))
    }

    /// A package moved out of an ignored folder still produces the bundle warning, because it is refused without being on the list.
    func testModifyMovedIgnoredBundleReportsExclusion() async {
        let proxy = ExclusionCapturingAppProxy()
        let (bundleMetadata, modifiedItem, error) = await modifyBundleWithIgnoreList(
            named: "Talk.key",
            ignoreList: ["Downloads/*"],
            in: "Downloads",
            movingTo: "Documents",
            appProxy: proxy
        )

        XCTAssertEqual(modifiedItem?.parentItemIdentifier, NSFileProviderItemIdentifier("Documents-id"))
        XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertTrue(Self.dbManager.isItemExcludedFromSync(ocId: bundleMetadata.ocId))
        XCTAssertEqual(proxy.captured.count, 1)
        XCTAssertEqual(proxy.captured.first?.reason, ItemExclusionReporter.reasonText(for: .bundle))
    }

    /// Modifies a bundle folder that is on the server and in the database, optionally renaming it or moving it into another folder below the root.
    private func modifyBundleWithIgnoreList(
        named filename: String,
        ignoreList: [String] = ["*.key"],
        in folderName: String? = nil,
        renamingTo newFilename: String? = nil,
        movingTo newFolderName: String? = nil,
        appProxy: ExclusionCapturingAppProxy
    ) async -> (SendableItemMetadata, Item?, Error?) {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)

        let addRemoteDirectory = { (name: String, parent: MockRemoteItem) -> MockRemoteItem in
            let directory = MockRemoteItem(
                identifier: "\(name)-id",
                name: name,
                remotePath: parent.remotePath + "/" + name,
                directory: true,
                account: Self.account.ncKitAccount,
                username: Self.account.username,
                userId: Self.account.id,
                serverUrl: Self.account.serverUrl
            )
            directory.parent = parent
            parent.children.append(directory)
            return directory
        }

        let parentIdentifier = { (folder: MockRemoteItem?) -> NSFileProviderItemIdentifier in
            folder.map { NSFileProviderItemIdentifier($0.identifier) } ?? .rootContainer
        }

        let folder = folderName.map { addRemoteDirectory($0, self.rootItem) }
        let newFolder = newFolderName.map { addRemoteDirectory($0, self.rootItem) }

        for directory in [folder, newFolder].compactMap(\.self) {
            Self.dbManager.addItemMetadata(directory.toItemMetadata(account: Self.account))
        }

        let remoteBundle = addRemoteDirectory(filename, folder ?? rootItem)
        var bundleMetadata = remoteBundle.toItemMetadata(account: Self.account)
        bundleMetadata.contentType = UTType.bundle.identifier
        Self.dbManager.addItemMetadata(bundleMetadata)

        let bundleItem = Item(
            metadata: bundleMetadata,
            parentItemIdentifier: parentIdentifier(folder),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        var changedFields: NSFileProviderItemFields = []
        var targetMetadata = bundleMetadata

        if let newFilename {
            changedFields.insert(.filename)
            targetMetadata.fileName = newFilename
            targetMetadata.fileNameView = newFilename
        }

        if newFolder != nil {
            changedFields.insert(.parentItemIdentifier)
        }

        if changedFields.isEmpty {
            changedFields = [.contents]
        }

        let targetItem = Item(
            metadata: targetMetadata,
            parentItemIdentifier: parentIdentifier(newFolder ?? folder),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await bundleItem.modify(
            itemTarget: targetItem,
            changedFields: changedFields,
            contents: nil,
            ignoredFiles: IgnoredFilesMatcher(ignoreList: ignoreList, log: FileProviderLogMock()),
            domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("test-domain-package"), displayName: "test"),
            dbManager: Self.dbManager,
            appProxy: appProxy
        )

        return (bundleMetadata, modifiedItem, error)
    }

    func testModifyIntoIgnoredDestinationKeepsExclusionMarkerAfterRemoteDelete() async {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let ignoredMatcher = IgnoredFilesMatcher(ignoreList: ["*.blend1"], log: FileProviderLogMock())
        let markerRecorder = ExclusionMarkerRecorder()
        remoteInterface.deleteCallHandler = {
            markerRecorder.recordMarkerPresence(Self.dbManager.isItemExcludedFromSync(ocId: "item"))
        }

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        var targetMetadata = SendableItemMetadata(value: itemMetadata)
        targetMetadata.fileName = "item.blend1"
        targetMetadata.fileNameView = "item.blend1"

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let targetItem = Item(
            metadata: targetMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.filename],
            contents: nil,
            ignoredFiles: ignoredMatcher,
            dbManager: Self.dbManager
        )

        XCTAssertEqual(error as? NSFileProviderError, NSFileProviderError(.excludedFromSync))
        XCTAssertEqual(modifiedItem?.filename, "item.blend1")
        XCTAssertEqual(remoteInterface.lastDeleteRemotePath, itemMetadata.remotePath())
        XCTAssertTrue(markerRecorder.wasPresent)
        XCTAssertFalse(rootItem.children.contains { $0.identifier == remoteItem.identifier })
        XCTAssertTrue(Self.dbManager.isItemExcludedFromSync(ocId: itemMetadata.ocId))
    }

    func testModifyIntoIgnoredDestinationRemovesExclusionMarkerWhenRemoteDeleteFails() async {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        remoteInterface.deleteError = .urlError
        let ignoredMatcher = IgnoredFilesMatcher(ignoreList: ["*.blend1"], log: FileProviderLogMock())

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        var targetMetadata = SendableItemMetadata(value: itemMetadata)
        targetMetadata.fileName = "item.blend1"
        targetMetadata.fileNameView = "item.blend1"

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let targetItem = Item(
            metadata: targetMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.filename],
            contents: nil,
            ignoredFiles: ignoredMatcher,
            dbManager: Self.dbManager
        )

        XCTAssertNil(modifiedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .serverUnreachable)
        XCTAssertTrue(rootItem.children.contains { $0.identifier == remoteItem.identifier })
        XCTAssertFalse(Self.dbManager.isItemExcludedFromSync(ocId: itemMetadata.ocId))
    }

    func testModifyIntoIgnoredFolderDeletesRemoteFileAfterPersistingExclusionMarker() async {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let ignoredMatcher = IgnoredFilesMatcher(ignoreList: ["ignored-folder/*"], log: FileProviderLogMock())
        let domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier("test-domain-ignored-destination"),
            displayName: "test"
        )
        let proxy = ExclusionCapturingAppProxy()
        let ignoredFolder = MockRemoteItem(
            identifier: "ignored-folder",
            name: "ignored-folder",
            remotePath: Self.account.davFilesUrl + "/ignored-folder",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        rootItem.children = [remoteItem, ignoredFolder]
        remoteItem.parent = rootItem
        ignoredFolder.parent = rootItem

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        let ignoredFolderMetadata = ignoredFolder.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)
        Self.dbManager.addItemMetadata(ignoredFolderMetadata)

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let targetItem = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .init(ignoredFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.parentItemIdentifier],
            contents: nil,
            ignoredFiles: ignoredMatcher,
            domain: domain,
            dbManager: Self.dbManager,
            appProxy: proxy
        )

        XCTAssertEqual(error as? NSFileProviderError, NSFileProviderError(.excludedFromSync))
        XCTAssertEqual(modifiedItem?.parentItemIdentifier, .init(ignoredFolder.identifier))
        XCTAssertTrue(Self.dbManager.isItemExcludedFromSync(ocId: itemMetadata.ocId))
        XCTAssertFalse(rootItem.children.contains { $0.identifier == remoteItem.identifier })
        XCTAssertTrue(rootTrashItem.children.contains { $0.identifier == itemMetadata.ocId + trashedItemIdSuffix })
        XCTAssertEqual(proxy.captured.count, 1)
        XCTAssertEqual(proxy.captured.first?.relativePath, "ignored-folder/item.txt")
        XCTAssertEqual(proxy.captured.first?.fileName, "item.txt")
        XCTAssertEqual(proxy.captured.first?.domainIdentifier, domain.identifier.rawValue)
        XCTAssertEqual(proxy.captured.first?.reason, ItemExclusionReporter.reasonText(for: .excludedDestination))
    }

    func testModifyDirectoryIntoIgnoredFolderDeletesRemoteDirectoryAfterPersistingExclusionMarker() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let ignoredMatcher = IgnoredFilesMatcher(ignoreList: ["ignored-folder/*"], log: FileProviderLogMock())
        let ignoredFolder = MockRemoteItem(
            identifier: "ignored-folder",
            name: "ignored-folder",
            remotePath: Self.account.davFilesUrl + "/ignored-folder",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        rootItem.children = [remoteFolder, ignoredFolder]
        remoteFolder.parent = rootItem
        ignoredFolder.parent = rootItem
        remoteFolder.children = [remoteItem]
        remoteItem.parent = remoteFolder
        remoteItem.remotePath = remoteFolder.remotePath + "/" + remoteItem.name

        let folderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        let ignoredFolderMetadata = ignoredFolder.toItemMetadata(account: Self.account)
        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(folderMetadata)
        Self.dbManager.addItemMetadata(ignoredFolderMetadata)
        Self.dbManager.addItemMetadata(itemMetadata)

        let chunkUploadId = chunkUploadIdentifier(
            forItemWithIdentifier: itemMetadata.ocId,
            fileSize: 8,
            modificationDate: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let chunksDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("excluded-directory-chunks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: chunksDirectory, withIntermediateDirectories: true)
        try Data([1]).write(to: chunksDirectory.appendingPathComponent("2"))
        remoteInterface.chunkUploadDirectories[chunkUploadId] = chunksDirectory
        defer { try? FileManager.default.removeItem(at: chunksDirectory) }

        Self.dbManager.addRemoteFileChunks([
            RemoteFileChunk(
                fileName: "2",
                size: 3,
                remoteChunkStoreFolderName: chunkUploadId
            )
        ])

        var targetMetadata = SendableItemMetadata(value: folderMetadata)
        targetMetadata.apply(fileName: "renamed-folder")
        targetMetadata.serverUrl = ignoredFolder.remotePath

        let folderItem = Item(
            metadata: folderMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let targetItem = Item(
            metadata: targetMetadata,
            parentItemIdentifier: .init(ignoredFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await folderItem.modify(
            itemTarget: targetItem,
            changedFields: [.filename, .parentItemIdentifier],
            contents: nil,
            ignoredFiles: ignoredMatcher,
            dbManager: Self.dbManager
        )

        XCTAssertEqual(error as? NSFileProviderError, NSFileProviderError(.excludedFromSync))
        XCTAssertEqual(modifiedItem?.filename, targetMetadata.fileName)
        XCTAssertTrue(Self.dbManager.isItemExcludedFromSync(ocId: folderMetadata.ocId))
        XCTAssertFalse(rootItem.children.contains { $0.identifier == remoteFolder.identifier })
        XCTAssertTrue(rootTrashItem.children.contains { $0.identifier == folderMetadata.ocId + trashedItemIdSuffix })
        XCTAssertFalse(FileManager.default.fileExists(atPath: chunksDirectory.path))
        XCTAssertEqual(
            Self.dbManager.remoteFileChunks(uploadId: chunkUploadId)?.count,
            0
        )
    }

    func testModifyIntoIgnoredDestinationFailsWhenExclusionMarkerCannotBeWritten() async {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let ignoredMatcher = IgnoredFilesMatcher(ignoreList: ["*.blend1"], log: FileProviderLogMock())
        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        var targetMetadata = SendableItemMetadata(value: itemMetadata)
        targetMetadata.fileName = "item.blend1"
        targetMetadata.fileNameView = "item.blend1"

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let targetItem = Item(
            metadata: targetMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.filename],
            contents: nil,
            ignoredFiles: ignoredMatcher,
            dbManager: Self.dbManager,
            exclusionMarkerWriter: { _ in false }
        )

        XCTAssertNil(modifiedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
        XCTAssertNil(remoteInterface.lastDeleteRemotePath)
        XCTAssertFalse(Self.dbManager.isItemExcludedFromSync(ocId: itemMetadata.ocId))
        XCTAssertTrue(rootItem.children.contains { $0.identifier == remoteItem.identifier })
    }

    func testModifyUnuploadedItemIntoIgnoredFolderPersistsExclusionMarker() async {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let ignoredMatcher = IgnoredFilesMatcher(ignoreList: ["ignored-folder/*"], log: FileProviderLogMock())
        let ignoredFolder = MockRemoteItem(
            identifier: "ignored-folder",
            name: "ignored-folder",
            remotePath: Self.account.davFilesUrl + "/ignored-folder",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        rootItem.children.append(ignoredFolder)
        ignoredFolder.parent = rootItem

        var itemMetadata = SendableItemMetadata(
            ocId: "unuploaded-item",
            fileName: "item.txt",
            account: Self.account
        )
        itemMetadata.downloaded = true
        itemMetadata.uploaded = false
        itemMetadata.serverUrl = Self.account.davFilesUrl
        Self.dbManager.addItemMetadata(itemMetadata)
        Self.dbManager.addItemMetadata(ignoredFolder.toItemMetadata(account: Self.account))

        let targetMetadata = SendableItemMetadata(value: itemMetadata)

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let targetItem = Item(
            metadata: targetMetadata,
            parentItemIdentifier: .init(ignoredFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.parentItemIdentifier],
            contents: nil,
            ignoredFiles: ignoredMatcher,
            dbManager: Self.dbManager
        )

        XCTAssertEqual(error as? NSFileProviderError, NSFileProviderError(.excludedFromSync))
        XCTAssertEqual(modifiedItem?.parentItemIdentifier, .init(ignoredFolder.identifier))
        XCTAssertNil(remoteInterface.lastDeleteRemotePath)
        XCTAssertTrue(Self.dbManager.isItemExcludedFromSync(ocId: itemMetadata.ocId))
        XCTAssertFalse(rootItem.children.contains { $0.identifier == itemMetadata.ocId })
    }

    func testModifyTrashedItemIntoIgnoredDestinationPersistsExclusionMarker() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        remoteInterface.deleteError = .urlError
        let ignoredMatcher = IgnoredFilesMatcher(ignoreList: ["*.blend1"], log: FileProviderLogMock())

        let rootMetadata = rootItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(rootMetadata)

        let itemMetadata = remoteTrashItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        var targetMetadata = SendableItemMetadata(value: itemMetadata)
        targetMetadata.fileName = "trashItem.blend1"
        targetMetadata.fileNameView = "trashItem.blend1"
        targetMetadata.trashbinFileName = ""

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .trashContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let targetItem = Item(
            metadata: targetMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.filename, .parentItemIdentifier],
            contents: nil,
            ignoredFiles: ignoredMatcher,
            dbManager: Self.dbManager
        )

        XCTAssertEqual(error as? NSFileProviderError, NSFileProviderError(.excludedFromSync))
        XCTAssertEqual(modifiedItem?.filename, "trashItem.blend1")
        XCTAssertNil(remoteInterface.lastDeleteRemotePath)
        XCTAssertTrue(rootTrashItem.children.contains { $0.identifier == remoteTrashItem.identifier })
        XCTAssertTrue(Self.dbManager.isItemExcludedFromSync(ocId: itemMetadata.ocId))

        let storedMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: itemMetadata.ocId))
        let storedItem = Item(
            metadata: storedMetadata,
            parentItemIdentifier: .trashContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let deletionError = await storedItem.delete(dbManager: Self.dbManager)

        XCTAssertNil(deletionError)
        XCTAssertNil(remoteInterface.lastDeleteRemotePath)
        XCTAssertFalse(Self.dbManager.isItemExcludedFromSync(ocId: itemMetadata.ocId))
    }

    func testDestinationWithSimilarFilesRootPrefixIsNotExcluded() async {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let ignoredMatcher = IgnoredFilesMatcher(ignoreList: ["*.blend1"], log: FileProviderLogMock())

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        var similarFilesRootMetadata = remoteFolder.toItemMetadata(account: Self.account)
        similarFilesRootMetadata.ocId = "similar-files-root-parent"
        similarFilesRootMetadata.serverUrl = Self.account.davFilesUrl + "-backup"
        Self.dbManager.addItemMetadata(similarFilesRootMetadata)

        var targetMetadata = SendableItemMetadata(value: itemMetadata)
        targetMetadata.fileName = "item.blend1"
        targetMetadata.fileNameView = "item.blend1"

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let targetItem = Item(
            metadata: targetMetadata,
            parentItemIdentifier: .init(similarFilesRootMetadata.ocId),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.filename, .parentItemIdentifier],
            contents: nil,
            ignoredFiles: ignoredMatcher,
            dbManager: Self.dbManager
        )

        XCTAssertNotEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertNil(modifiedItem)
        XCTAssertNil(remoteInterface.lastDeleteRemotePath)
        XCTAssertFalse(Self.dbManager.isItemExcludedFromSync(ocId: itemMetadata.ocId))
    }

    func testMoveFileToTrash() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let trashItem = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .trashContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (trashedItemMaybe, error) = await item.modify(
            itemTarget: trashItem,
            changedFields: [.parentItemIdentifier],
            contents: nil,
            dbManager: Self.dbManager
        )
        XCTAssertNil(error)

        XCTAssertEqual(rootTrashItem.children.count, 3)
        let remoteTrashedItem =
            rootTrashItem.children.first(where: { $0.identifier == itemMetadata.ocId + trashedItemIdSuffix })
        XCTAssertNotNil(remoteTrashedItem)

        let trashedItem = try XCTUnwrap(trashedItemMaybe)
        XCTAssertEqual(
            trashedItem.itemIdentifier.rawValue + trashedItemIdSuffix, remoteTrashedItem?.identifier
        )
        // The mock remote interface renames items when trashing them, so, ensure this is synced
        XCTAssertEqual(trashedItem.metadata.fileName, remoteTrashedItem?.name)
        XCTAssertEqual(trashedItem.metadata.isTrashed, true)
        XCTAssertEqual(
            trashedItem.metadata.trashbinOriginalLocation,
            (itemMetadata.serverUrl + "/" + itemMetadata.fileName)
                .replacingOccurrences(of: Self.account.davFilesUrl + "/", with: "")
        )
        XCTAssertEqual(trashedItem.parentItemIdentifier, .trashContainer)
    }

    func testMoveFileIntoTrashDoesNotApplySyncExclusions() async {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let ignoredMatcher = IgnoredFilesMatcher(ignoreList: ["*.blend1"], log: FileProviderLogMock())

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        var targetMetadata = SendableItemMetadata(value: itemMetadata)
        targetMetadata.name = "item.blend1"
        targetMetadata.fileName = "item.blend1"
        targetMetadata.fileNameView = "item.blend1"

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let trashItem = Item(
            metadata: targetMetadata,
            parentItemIdentifier: .trashContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (trashedItem, error) = await item.modify(
            itemTarget: trashItem,
            changedFields: [.filename, .parentItemIdentifier],
            contents: nil,
            ignoredFiles: ignoredMatcher,
            dbManager: Self.dbManager
        )

        XCTAssertNil(error)
        XCTAssertEqual(trashedItem?.metadata.isTrashed, true)
        XCTAssertEqual(remoteInterface.lastDeleteRemotePath, targetMetadata.remotePath())
        XCTAssertFalse(Self.dbManager.isItemExcludedFromSync(ocId: itemMetadata.ocId))
    }

    func testRenameMoveFileToTrash() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let (_, _, initMoveError) = await remoteInterface.move(
            remotePathSource: remoteItem.remotePath,
            remotePathDestination: remoteFolder.remotePath + "/" + remoteItem.name,
            account: Self.account
        )
        XCTAssertEqual(initMoveError, .success)

        let folderMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(folderMetadata)

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        var renamedItemMetadata = SendableItemMetadata(value: itemMetadata)
        renamedItemMetadata.name = "renamed"
        renamedItemMetadata.fileName = "renamed"
        renamedItemMetadata.fileNameView = "renamed"

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let trashItem = Item(
            metadata: renamedItemMetadata,
            parentItemIdentifier: .trashContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (trashedItemMaybe, error) = await item.modify(
            itemTarget: trashItem,
            changedFields: [.parentItemIdentifier, .filename],
            contents: nil,
            dbManager: Self.dbManager
        )
        XCTAssertNil(error)

        XCTAssertEqual(rootTrashItem.children.count, 3)
        let remoteTrashedItem = rootTrashItem.children.first(
            where: { $0.identifier == itemMetadata.ocId + trashedItemIdSuffix }
        )
        XCTAssertNotNil(remoteTrashedItem)

        let trashedItem = try XCTUnwrap(trashedItemMaybe)
        XCTAssertEqual(
            trashedItem.itemIdentifier.rawValue + trashedItemIdSuffix, remoteTrashedItem?.identifier
        )
        XCTAssertTrue(remoteTrashedItem?.name.hasPrefix(renamedItemMetadata.fileName) ?? false)
        // The mock remote interface renames items when trashing them, so, ensure this is synced
        XCTAssertEqual(trashedItem.metadata.fileName, remoteTrashedItem?.name)
        XCTAssertEqual(trashedItem.metadata.isTrashed, true)
        XCTAssertEqual(
            trashedItem.metadata.trashbinOriginalLocation,
            (remoteFolder.remotePath + "/" + renamedItemMetadata.fileName)
                .replacingOccurrences(of: Self.account.davFilesUrl + "/", with: "")
        )
        XCTAssertEqual(trashedItem.parentItemIdentifier, .trashContainer)
    }

    func testMoveFolderToTrash() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let remoteFolder = MockRemoteItem(
            identifier: "folder",
            name: "folder",
            remotePath: Self.account.davFilesUrl + "/folder",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        let remoteItem = MockRemoteItem(
            identifier: "item",
            versionIdentifier: "0",
            name: "item.txt",
            remotePath: remoteFolder.remotePath + "/item.txt",
            data: "Hello, World!".data(using: .utf8),
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        rootItem.children = [remoteFolder]
        remoteFolder.parent = rootItem
        remoteFolder.children = [remoteItem]
        remoteItem.parent = remoteFolder

        let folderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(folderMetadata)

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        let folderItem = Item(
            metadata: folderMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let trashFolderItem = Item(
            metadata: folderMetadata,
            parentItemIdentifier: .trashContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (trashedFolderItemMaybe, error) = await folderItem.modify(
            itemTarget: trashFolderItem,
            changedFields: [.parentItemIdentifier],
            contents: nil,
            dbManager: Self.dbManager
        )
        XCTAssertNil(error)

        XCTAssertEqual(rootTrashItem.children.count, 3)
        let remoteTrashedFolderItem = rootTrashItem.children.first(
            where: { $0.identifier == folderMetadata.ocId + trashedItemIdSuffix }
        )
        XCTAssertNotNil(remoteTrashedFolderItem)

        let trashedFolderItem = try XCTUnwrap(trashedFolderItemMaybe)
        XCTAssertEqual(
            trashedFolderItem.itemIdentifier.rawValue + trashedItemIdSuffix,
            remoteTrashedFolderItem?.identifier
        )
        // The mock remote interface renames items when trashing them, so, ensure this is synced
        XCTAssertEqual(trashedFolderItem.metadata.fileName, remoteTrashedFolderItem?.name)
        XCTAssertEqual(trashedFolderItem.metadata.isTrashed, true)
        XCTAssertEqual(
            trashedFolderItem.metadata.trashbinOriginalLocation,
            (folderMetadata.serverUrl + "/" + folderMetadata.fileName)
                .replacingOccurrences(of: Self.account.davFilesUrl + "/", with: "")
        )
        XCTAssertEqual(trashedFolderItem.parentItemIdentifier, .trashContainer)

        let trashChildItemMetadata = Self.dbManager.itemMetadata(ocId: itemMetadata.ocId)
        XCTAssertNotNil(trashChildItemMetadata)
        XCTAssertEqual(trashChildItemMetadata?.isTrashed, true)
        XCTAssertEqual(
            trashChildItemMetadata?.serverUrl,
            trashedFolderItem.metadata.serverUrl + "/" + trashedFolderItem.metadata.fileName
        )
        XCTAssertEqual(trashChildItemMetadata?.trashbinFileName, itemMetadata.fileName)
        XCTAssertEqual(
            trashChildItemMetadata?.trashbinOriginalLocation,
            (itemMetadata.serverUrl + "/" + itemMetadata.fileName)
                .replacingOccurrences(of: Self.account.davFilesUrl + "/", with: "")
        )
    }

    func testMoveFolderToTrashWithRename() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let remoteFolder = MockRemoteItem(
            identifier: "folder",
            name: "folder",
            remotePath: Self.account.davFilesUrl + "/folder",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        let remoteItem = MockRemoteItem(
            identifier: "item",
            versionIdentifier: "0",
            name: "item.txt",
            remotePath: remoteFolder.remotePath + "/item.txt",
            data: "Hello, World!".data(using: .utf8),
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        rootItem.children = [remoteFolder]
        remoteFolder.parent = rootItem
        remoteFolder.children = [remoteItem]
        remoteItem.parent = remoteFolder

        let folderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(folderMetadata)

        var renamedFolderMetadata = SendableItemMetadata(value: folderMetadata)
        renamedFolderMetadata.fileName = "folder (renamed)"

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        let folderItem = Item(
            metadata: folderMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let trashFolderItem = Item(
            metadata: renamedFolderMetadata, // Test rename first and then trash
            parentItemIdentifier: .trashContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (trashedFolderItemMaybe, error) = await folderItem.modify(
            itemTarget: trashFolderItem,
            changedFields: [.parentItemIdentifier, .filename],
            contents: nil,
            dbManager: Self.dbManager
        )
        XCTAssertNil(error)

        XCTAssertEqual(rootTrashItem.children.count, 3)
        let remoteTrashedFolderItem = rootTrashItem.children.first(
            where: { $0.identifier == folderMetadata.ocId + trashedItemIdSuffix }
        )
        XCTAssertNotNil(remoteTrashedFolderItem)

        let trashedFolderItem = try XCTUnwrap(trashedFolderItemMaybe)
        XCTAssertEqual(
            trashedFolderItem.itemIdentifier.rawValue + trashedItemIdSuffix,
            remoteTrashedFolderItem?.identifier
        )
        // The mock remote interface renames items when trashing them, so, ensure this is synced
        XCTAssertEqual(trashedFolderItem.metadata.fileName, remoteTrashedFolderItem?.name)
        XCTAssertEqual(trashedFolderItem.metadata.isTrashed, true)
        XCTAssertEqual(
            trashedFolderItem.metadata.trashbinOriginalLocation,
            (renamedFolderMetadata.serverUrl + "/" + renamedFolderMetadata.fileName)
                .replacingOccurrences(of: Self.account.davFilesUrl + "/", with: "")
        )
        XCTAssertEqual(trashedFolderItem.parentItemIdentifier, .trashContainer)

        let trashChildItemMetadata = Self.dbManager.itemMetadata(ocId: itemMetadata.ocId)
        XCTAssertNotNil(trashChildItemMetadata)
        XCTAssertEqual(trashChildItemMetadata?.isTrashed, true)
        XCTAssertEqual(
            trashChildItemMetadata?.serverUrl,
            trashedFolderItem.metadata.serverUrl + "/" + trashedFolderItem.metadata.fileName
        )
        XCTAssertEqual(trashChildItemMetadata?.trashbinFileName, itemMetadata.fileName)
        XCTAssertEqual(
            trashChildItemMetadata?.trashbinOriginalLocation,
            (renamedFolderMetadata.serverUrl + "/" + renamedFolderMetadata.fileName + "/" + itemMetadata.fileName)
                .replacingOccurrences(of: Self.account.davFilesUrl + "/", with: "")
        )
    }

    func testTrashAndMoveFileOutOfTrash() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let trashItem = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .trashContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (trashedItemMaybe, trashError) = await item.modify(
            itemTarget: trashItem,
            changedFields: [.parentItemIdentifier],
            contents: nil,
            dbManager: Self.dbManager
        )
        XCTAssertNil(trashError)
        let trashedItem = try XCTUnwrap(trashedItemMaybe)
        XCTAssertEqual(trashedItem.parentItemIdentifier, .trashContainer)

        let (untrashedItemMaybe, untrashError) = await trashedItem.modify(
            itemTarget: item,
            changedFields: [.parentItemIdentifier],
            contents: nil,
            dbManager: Self.dbManager
        )
        XCTAssertNil(untrashError)
        let untrashedItem = try XCTUnwrap(untrashedItemMaybe)
        XCTAssertEqual(untrashedItem.parentItemIdentifier, .rootContainer)
    }

    func testMoveTrashedFileOutOfTrash() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)

        let trashItemMetadata = remoteTrashItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(trashItemMetadata)

        let folderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(folderMetadata)

        let trashItem = Item(
            metadata: trashItemMetadata,
            parentItemIdentifier: .trashContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let untrashedTargetItem = Item(
            metadata: trashItemMetadata,
            parentItemIdentifier: .init(remoteFolder.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (untrashedItemMaybe, untrashError) = await trashItem.modify(
            itemTarget: untrashedTargetItem,
            changedFields: [.parentItemIdentifier],
            contents: nil,
            dbManager: Self.dbManager
        )
        XCTAssertNil(untrashError)
        let untrashedItem = try XCTUnwrap(untrashedItemMaybe)
        XCTAssertEqual(untrashedItem.parentItemIdentifier, .init(remoteFolder.identifier))
    }

    func testMoveTrashedFileOutOfTrashAndRenameAndModifyContents() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)

        let trashItemMetadata = remoteTrashItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(trashItemMetadata)

        let folderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(folderMetadata)

        let newContents = try XCTUnwrap("I've changed!".data(using: .utf8))
        let newContentsUrl = FileManager.default.temporaryDirectory.appendingPathComponent("test")
        try newContents.write(to: newContentsUrl)

        var targetItemMetadata = SendableItemMetadata(value: trashItemMetadata)
        targetItemMetadata.serverUrl = Self.account.davFilesUrl
        targetItemMetadata.fileName = "new-file.txt"
        targetItemMetadata.fileNameView = "new-file.txt"
        targetItemMetadata.name = "new-file.txt"
        targetItemMetadata.size = Int64(newContents.count)
        targetItemMetadata.trashbinFileName = ""
        targetItemMetadata.trashbinOriginalLocation = ""
        targetItemMetadata.trashbinDeletionTime = Date()

        let trashItem = Item(
            metadata: trashItemMetadata,
            parentItemIdentifier: .trashContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let targetItem = Item(
            metadata: targetItemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedUntrashedItemMaybe, error) = await trashItem.modify(
            itemTarget: targetItem,
            changedFields: [.parentItemIdentifier, .filename, .contents],
            contents: newContentsUrl,
            dbManager: Self.dbManager
        )
        XCTAssertNil(error)

        let modifiedUntrashedItem = try XCTUnwrap(modifiedUntrashedItemMaybe)

        XCTAssertEqual(modifiedUntrashedItem.parentItemIdentifier, .rootContainer)
        XCTAssertEqual(modifiedUntrashedItem.itemIdentifier, targetItem.itemIdentifier)
        XCTAssertEqual(modifiedUntrashedItem.filename, targetItem.filename)
        XCTAssertEqual(modifiedUntrashedItem.documentSize?.int64Value, targetItemMetadata.size)

        XCTAssertEqual(remoteTrashItem.name, targetItem.filename)
        XCTAssertEqual(remoteTrashItem.data, newContents)
    }

    func testMoveFileOutOfTrashWithExistingIdenticallyNamedFile() async throws {
        // Make sure that we properly get the post-untrash state of the target item and not the
        // identically-named file in the location the file has been untrashed to
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)

        remoteTrashItem.trashbinOriginalLocation =
            remoteItem.remotePath.replacingOccurrences(of: Self.account.davFilesUrl + "/", with: "")

        let trashItemMetadata = remoteTrashItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(trashItemMetadata)

        let folderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(folderMetadata)

        let trashItem = Item(
            metadata: trashItemMetadata,
            parentItemIdentifier: .trashContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let untrashedTargetItem = Item(
            metadata: trashItemMetadata,
            parentItemIdentifier: .init(rootItem.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (untrashedItemMaybe, untrashError) = await trashItem.modify(
            itemTarget: untrashedTargetItem,
            changedFields: [.parentItemIdentifier],
            contents: nil,
            dbManager: Self.dbManager
        )
        XCTAssertNil(untrashError)
        let untrashedItem = try XCTUnwrap(untrashedItemMaybe)
        XCTAssertEqual(untrashedItem.itemIdentifier, trashItem.itemIdentifier)
        XCTAssertEqual(untrashedItem.parentItemIdentifier, .init(rootItem.identifier))
    }

    func testMoveFolderOutOfTrash() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let trashFolderMetadata = remoteTrashFolder.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(trashFolderMetadata)

        let trashFolderChildItemMetadata =
            remoteTrashFolderChildItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(trashFolderChildItemMetadata)

        let trashedFolderItem = Item(
            metadata: trashFolderMetadata,
            parentItemIdentifier: .trashContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let untrashedTargetItem = Item(
            metadata: trashFolderMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (untrashedFolderItemMaybe, untrashError) = await trashedFolderItem.modify(
            itemTarget: untrashedTargetItem,
            changedFields: [.parentItemIdentifier],
            contents: nil,
            dbManager: Self.dbManager
        )
        XCTAssertNil(untrashError)
        let untrashedItem = try XCTUnwrap(untrashedFolderItemMaybe)
        XCTAssertEqual(untrashedItem.parentItemIdentifier, .rootContainer)
        XCTAssertEqual(remoteTrashFolder.children.count, 1)
        XCTAssertTrue(remoteTrashFolder.remotePath.hasPrefix(Self.account.davFilesUrl))

        let untrashedFolderChildItemMaybe =
            Self.dbManager.itemMetadata(ocId: remoteTrashFolderChildItem.identifier)
        let untrashedFolderChildItem = try XCTUnwrap(untrashedFolderChildItemMaybe)
        XCTAssertEqual(remoteTrashFolder.children.first?.identifier, untrashedFolderChildItem.ocId)
        XCTAssertEqual(
            remoteTrashFolderChildItem.remotePath,
            remoteTrashFolder.remotePath + "/" + remoteTrashFolderChildItem.name
        )
        XCTAssertEqual(untrashedFolderChildItem.serverUrl, remoteTrashFolder.remotePath)
    }

    func testMoveFolderOutOfTrashAndRename() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)

        let trashFolderMetadata = remoteTrashFolder.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(trashFolderMetadata)

        var renamedTrashFolderMetadata = SendableItemMetadata(value: trashFolderMetadata)
        renamedTrashFolderMetadata.apply(fileName: "renamed-folder")
        renamedTrashFolderMetadata.serverUrl = Self.account.davFilesUrl
        renamedTrashFolderMetadata.trashbinFileName = ""
        renamedTrashFolderMetadata.trashbinOriginalLocation = ""
        renamedTrashFolderMetadata.trashbinDeletionTime = Date()

        let trashFolderChildItemMetadata =
            remoteTrashFolderChildItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(trashFolderChildItemMetadata)

        let trashedFolderItem = Item(
            metadata: trashFolderMetadata,
            parentItemIdentifier: .trashContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let untrashedTargetItem = Item(
            metadata: renamedTrashFolderMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (untrashedFolderItemMaybe, untrashError) = await trashedFolderItem.modify(
            itemTarget: untrashedTargetItem,
            changedFields: [.parentItemIdentifier, .filename],
            contents: nil,
            dbManager: Self.dbManager
        )
        XCTAssertNil(untrashError)
        let untrashedFolderItem = try XCTUnwrap(untrashedFolderItemMaybe)
        XCTAssertEqual(untrashedFolderItem.parentItemIdentifier, .rootContainer)
        XCTAssertEqual(untrashedFolderItem.filename, renamedTrashFolderMetadata.fileName)
        XCTAssertEqual(remoteTrashFolder.children.count, 1)
        XCTAssertEqual(remoteTrashFolder.name, renamedTrashFolderMetadata.fileName)
        XCTAssertTrue(remoteTrashFolder.remotePath.hasPrefix(Self.account.davFilesUrl))

        let untrashedFolderChildItemMaybe =
            Self.dbManager.itemMetadata(ocId: remoteTrashFolderChildItem.identifier)
        let untrashedFolderChildItem = try XCTUnwrap(untrashedFolderChildItemMaybe)
        XCTAssertEqual(remoteTrashFolder.children.first?.identifier, untrashedFolderChildItem.ocId)
        XCTAssertEqual(
            remoteTrashFolderChildItem.remotePath,
            remoteTrashFolder.remotePath + "/" + remoteTrashFolderChildItem.name
        )
        XCTAssertEqual(untrashedFolderChildItem.serverUrl, remoteTrashFolder.remotePath)
    }

    func testModifyFileContentsChunked() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        let chunkSize = 2
        let newContents = Data(repeating: 1, count: chunkSize * 3)
        let newContentsUrl = FileManager.default.temporaryDirectory.appendingPathComponent("test")
        try newContents.write(to: newContentsUrl)

        var targetItemMetadata = SendableItemMetadata(value: itemMetadata)
        targetItemMetadata.date = .init()
        targetItemMetadata.size = Int64(newContents.count)

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let targetItem = Item(
            metadata: targetItemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItemMaybe, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.contents, .contentModificationDate],
            contents: newContentsUrl,
            forcedChunkSize: chunkSize,
            dbManager: Self.dbManager
        )
        XCTAssertNil(error)
        let modifiedItem = try XCTUnwrap(modifiedItemMaybe)

        XCTAssertEqual(modifiedItem.itemIdentifier, targetItem.itemIdentifier)
        XCTAssertEqual(modifiedItem.contentModificationDate, targetItem.contentModificationDate)
        XCTAssertEqual(modifiedItem.documentSize?.intValue, newContents.count)

        XCTAssertEqual(remoteItem.data, newContents)
        XCTAssertEqual(remoteInterface.lastChunkedUploadOverwrite, true)
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: itemMetadata.ocId)?.chunkUploadId)
    }

    func testGuardedChunkedModifyKeepsTheDestinationETagAndLock() async throws {
        let account = Self.account
        let dbManager = Self.dbManager
        let remote = MockRemoteInterface(account: account, rootItem: rootItem)
        let lockToken = "existing-lock"
        var metadata = remoteItem.toItemMetadata(account: account)
        metadata.lockToken = lockToken
        metadata.session = UploadRecovery.conflict(needsRefresh: false).makeSessionIdentifier()
        dbManager.addItemMetadata(metadata)
        let item = Item(
            metadata: metadata,
            parentItemIdentifier: .rootContainer,
            account: account,
            remoteInterface: remote,
            dbManager: dbManager
        )

        let contents = Data("Edit after conflict refresh".utf8)
        let contentsURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try contents.write(to: contentsURL)
        defer { try? FileManager.default.removeItem(at: contentsURL) }
        let (reported, error) = await item.modify(
            itemTarget: item,
            baseVersion: item.itemVersion,
            changedFields: [.contents],
            contents: contentsURL,
            forcedChunkSize: 8,
            dbManager: dbManager
        )

        XCTAssertNil(error)
        XCTAssertEqual(reported?.itemIdentifier, item.itemIdentifier)
        XCTAssertEqual(remote.chunkUploadOperationCount, 1)
        XCTAssertEqual(remote.lastChunkedUploadDestinationEtag, metadata.etag)
        XCTAssertEqual(remote.lastUploadIfMatchHeader, "\"\(metadata.etag)\"")
        XCTAssertEqual(remote.lastUploadIfHeader, "<\(metadata.remotePath())> (<opaquelocktoken:\(lockToken)>)")
        XCTAssertEqual(remoteItem.data, contents)
    }

    func testSuccessfulChunkedModifyPreservesChunkUploadIdentifierWhenCleanupFails() async throws {
        let chunkSize = 2
        let newContents = Data(repeating: 1, count: chunkSize * 3)
        let newContentsUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent("failed-cleanup-chunked-modify-\(UUID().uuidString)")
        try newContents.write(to: newContentsUrl)
        defer { try? FileManager.default.removeItem(at: newContentsUrl) }

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.returnsChunkUploadDirectory = false
        remoteInterface.removeLocalChunksError = CocoaError(.fileWriteNoPermission)

        let chunksDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("failed-cleanup-chunks-\(UUID().uuidString)", isDirectory: true)
        remoteInterface.chunkUploadDirectory = chunksDirectory
        defer { try? FileManager.default.removeItem(at: chunksDirectory) }

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        let modificationDate = Date(timeIntervalSince1970: 1_700_000_000)
        var targetItemMetadata = SendableItemMetadata(value: itemMetadata)
        targetItemMetadata.date = modificationDate
        targetItemMetadata.size = Int64(newContents.count)

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let targetItem = Item(
            metadata: targetItemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.contents, .contentModificationDate],
            contents: newContentsUrl,
            forcedChunkSize: chunkSize,
            dbManager: Self.dbManager
        )

        XCTAssertNil(error)
        XCTAssertNotNil(modifiedItem)
        let checksum = try CreateUploadChecksum.header(
            forFileAt: newContentsUrl.path,
            cancellation: NetworkOperationCancellation(log: FileProviderLogMock())
        )
        XCTAssertNil(remoteInterface.lastChunkUploadChecksumHeader)
        XCTAssertEqual(remoteInterface.lastChunkAssemblyChecksum, checksum)
        XCTAssertEqual(
            Self.dbManager.itemMetadata(ocId: itemMetadata.ocId)?.chunkUploadId,
            chunkUploadIdentifier(
                forItemWithIdentifier: itemMetadata.ocId,
                fileSize: Int64(newContents.count),
                modificationDate: modificationDate
            )
        )
    }

    func testFailedChunkedModifyPreservesChunkUploadIdentifier() async throws {
        let chunkSize = 2
        let newContents = Data(repeating: 1, count: chunkSize * 3)
        let newContentsUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent("failed-chunked-modify-\(UUID().uuidString)")
        try newContents.write(to: newContentsUrl)
        defer { try? FileManager.default.removeItem(at: newContentsUrl) }

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.uploadError = NKError(statusCode: 500, fallbackDescription: "Upload failed")
        remoteInterface.chunkUploadCompletedChunkCount = 1
        let chunksDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("failed-modify-chunks-\(UUID().uuidString)", isDirectory: true)
        remoteInterface.chunkUploadDirectory = chunksDirectory
        defer { try? FileManager.default.removeItem(at: chunksDirectory) }

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        let modificationDate = Date(timeIntervalSince1970: 1_700_000_000)
        let uploadIdentifier = chunkUploadIdentifier(
            forItemWithIdentifier: itemMetadata.ocId,
            fileSize: Int64(newContents.count),
            modificationDate: modificationDate
        )
        var targetItemMetadata = SendableItemMetadata(value: itemMetadata)
        targetItemMetadata.date = modificationDate
        targetItemMetadata.size = Int64(newContents.count)

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let targetItem = Item(
            metadata: targetItemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.contents, .contentModificationDate],
            contents: newContentsUrl,
            forcedChunkSize: chunkSize,
            dbManager: Self.dbManager
        )

        XCTAssertNil(modifiedItem)
        XCTAssertNotNil(error)
        let storedMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: itemMetadata.ocId))
        XCTAssertEqual(storedMetadata.status, Status.uploadError.rawValue)
        XCTAssertEqual(storedMetadata.chunkUploadId, uploadIdentifier)
    }

    func testModifyFileContentsChunkedResumed() async throws {
        let chunkSize = 2
        let newContents = Data(repeating: 1, count: chunkSize * 3)
        let newContentsUrl = FileManager.default.temporaryDirectory.appendingPathComponent("test")
        try newContents.write(to: newContentsUrl)

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        // The chunk id is derived from (item, size, modificationDate); seed the prior interrupted
        // attempt under exactly that derived id so the resume path recognises identical content.
        let modificationDate = Date(timeIntervalSince1970: 1_700_000_000)
        let chunkUploadId = chunkUploadIdentifier(
            forItemWithIdentifier: itemMetadata.ocId,
            fileSize: Int64(newContents.count),
            modificationDate: modificationDate
        )

        let previousUploadedChunkNum = 1
        let preexistingChunk = RemoteFileChunk(
            fileName: String(previousUploadedChunkNum),
            size: Int64(chunkSize),
            remoteChunkStoreFolderName: chunkUploadId
        )
        remoteInterface.currentChunks = [chunkUploadId: [preexistingChunk]]

        Self.dbManager.addRemoteFileChunks([
            RemoteFileChunk(
                fileName: String(previousUploadedChunkNum + 1),
                size: Int64(chunkSize),
                remoteChunkStoreFolderName: chunkUploadId
            ),
            RemoteFileChunk(
                fileName: String(previousUploadedChunkNum + 2),
                size: Int64(chunkSize),
                remoteChunkStoreFolderName: chunkUploadId
            )
        ])

        var targetItemMetadata = SendableItemMetadata(value: itemMetadata)
        targetItemMetadata.date = modificationDate
        targetItemMetadata.size = Int64(newContents.count)

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let targetItem = Item(
            metadata: targetItemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItemMaybe, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.contents, .contentModificationDate],
            contents: newContentsUrl,
            forcedChunkSize: chunkSize,
            dbManager: Self.dbManager
        )
        XCTAssertNil(error)
        let modifiedItem = try XCTUnwrap(modifiedItemMaybe)

        XCTAssertEqual(modifiedItem.itemIdentifier, targetItem.itemIdentifier)
        XCTAssertEqual(modifiedItem.contentModificationDate, targetItem.contentModificationDate)
        XCTAssertEqual(modifiedItem.documentSize?.intValue, newContents.count)

        XCTAssertEqual(remoteItem.data, newContents)
        XCTAssertEqual(
            remoteInterface.completedChunkTransferSize[chunkUploadId],
            Int64(newContents.count) - preexistingChunk.size
        )
    }

    func testModifyDoesNotPropagateIgnoredFile() async {
        let ignoredMatcher = IgnoredFilesMatcher(ignoreList: ["*.bak", "/logs/"], log: FileProviderLogMock())
        let metadata = SendableItemMetadata(
            ocId: "ignored-modify-id",
            fileName: "error.bak",
            account: Self.account
        )
        let item = Item(
            metadata: metadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: MockRemoteInterface(account: Self.account, rootItem: rootItem),
            dbManager: Self.dbManager
        )
        let (resultItem, error) = await item.modify(
            itemTarget: item,
            changedFields: [.contents],
            contents: nil,
            ignoredFiles: ignoredMatcher,
            dbManager: Self.dbManager
        )
        XCTAssertEqual(error as? NSFileProviderError, NSFileProviderError(.excludedFromSync))
        XCTAssertNotNil(resultItem)
        XCTAssertEqual(resultItem?.metadata.fileName, "error.bak")
    }

    func testDeleteAfterExcludedDestinationIsLocalOnly() async {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)
        XCTAssertTrue(Self.dbManager.markItemAsExcludedFromSync(ocId: itemMetadata.ocId))

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let deletionError = await item.delete(dbManager: Self.dbManager)

        XCTAssertNil(deletionError)
        XCTAssertTrue(rootItem.children.contains { $0.identifier == remoteItem.identifier })
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: itemMetadata.ocId)?.deleted, true)
        XCTAssertFalse(Self.dbManager.isItemExcludedFromSync(ocId: itemMetadata.ocId))
    }

    func testModifyIntoIgnoredDestinationKeepsRemoteItemWhenCleanupFails() async {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        remoteInterface.deleteError = .urlError
        let ignoredMatcher = IgnoredFilesMatcher(ignoreList: ["*.blend1"], log: FileProviderLogMock())

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        var targetMetadata = SendableItemMetadata(value: itemMetadata)
        targetMetadata.name = "item.blend1"
        targetMetadata.fileName = "item.blend1"
        targetMetadata.fileNameView = "item.blend1"

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let targetItem = Item(
            metadata: targetMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.filename],
            contents: nil,
            ignoredFiles: ignoredMatcher,
            dbManager: Self.dbManager
        )

        XCTAssertNil(modifiedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .serverUnreachable)
        XCTAssertTrue(rootItem.children.contains { $0.identifier == remoteItem.identifier })
        XCTAssertFalse(Self.dbManager.isItemExcludedFromSync(ocId: itemMetadata.ocId))
    }

    func testModifyIntoIgnoredDestinationKeepsExclusionAfterPermanentRemoteDeleteFailure() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        remoteInterface.deleteError = NKError(statusCode: 403, fallbackDescription: "Forbidden")
        let ignoredMatcher = IgnoredFilesMatcher(ignoreList: ["*.blend1"], log: FileProviderLogMock())
        let domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier("test-domain-permanent-delete-failure"),
            displayName: "test"
        )
        let proxy = ExclusionCapturingAppProxy()

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        var targetMetadata = SendableItemMetadata(value: itemMetadata)
        targetMetadata.apply(fileName: "item.blend1")

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let targetItem = Item(
            metadata: targetMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.filename],
            contents: nil,
            ignoredFiles: ignoredMatcher,
            domain: domain,
            dbManager: Self.dbManager,
            appProxy: proxy
        )

        XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertEqual(modifiedItem?.filename, "item.blend1")
        XCTAssertTrue(rootItem.children.contains { $0.identifier == remoteItem.identifier })
        XCTAssertTrue(Self.dbManager.isItemExcludedFromSync(ocId: itemMetadata.ocId))
        XCTAssertEqual(proxy.captured.first?.reason, ItemExclusionReporter.reasonText(for: .remoteDeletionFailed))

        let storedMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: itemMetadata.ocId))
        let storedItem = Item(
            metadata: storedMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let deletionError = await storedItem.delete(dbManager: Self.dbManager)
        XCTAssertNil(deletionError)
        XCTAssertFalse(Self.dbManager.isItemExcludedFromSync(ocId: itemMetadata.ocId))
        XCTAssertTrue(rootItem.children.contains { $0.identifier == remoteItem.identifier })
    }

    func testModifyCreatesFileThatWasPreviouslyIgnoredWithContentsUrlProvided() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let ignoredMatcher = IgnoredFilesMatcher(ignoreList: ["/logs/"], log: FileProviderLogMock())

        let tempFileName = UUID().uuidString
        let tempUrl = FileManager.default.temporaryDirectory.appendingPathComponent(tempFileName)
        let modifiedData = try XCTUnwrap("Hello world".data(using: .utf8))
        try modifiedData.write(to: tempUrl)

        var metadata = SendableItemMetadata(
            ocId: UUID().uuidString, // We will still be holding the ID given by fileproviderd
            fileName: "error.bak",
            account: Self.account
        )
        // Imitate expected uploaded/downloaded state
        metadata.uploaded = false
        metadata.downloaded = true
        Self.dbManager.addItemMetadata(metadata)

        var modifiedMetadata = metadata
        modifiedMetadata.size = Int64(modifiedData.count)

        let item = Item(
            metadata: modifiedMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (resultItem, error) = await item.modify(
            itemTarget: item,
            changedFields: [.contents],
            contents: tempUrl,
            ignoredFiles: ignoredMatcher,
            dbManager: Self.dbManager
        )

        // Then it should not error and should not propagate changes
        XCTAssertNil(error)
        XCTAssertNotNil(resultItem)

        XCTAssertFalse(rootItem.children.isEmpty)
        let remoteItem = try XCTUnwrap(
            rootItem.children.first { $0.identifier == resultItem?.itemIdentifier.rawValue }
        )
        XCTAssertEqual(remoteItem.name, metadata.fileName)
        XCTAssertEqual(remoteItem.data, modifiedData)
    }

    func testModifyLockFileCompletesWithoutSyncing() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        // Construct lock file metadata
        let lockFileName = ".~lock.test.doc#"
        var lockFileMetadata = SendableItemMetadata(
            ocId: "lock-id", fileName: lockFileName, account: Self.account
        )
        lockFileMetadata.classFile = "lock"

        let lockItem = Item(
            metadata: lockFileMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        // Simulate new contents, even though this shouldn't matter
        let tempUrl = FileManager.default.temporaryDirectory.appendingPathComponent(lockFileName)
        let tempData = try XCTUnwrap(Data("updated lock file".utf8))
        try tempData.write(to: tempUrl)

        var newParent = SendableItemMetadata(ocId: "np", fileName: "np", account: Self.account)
        newParent.serverUrl = Self.account.davFilesUrl
        Self.dbManager.addItemMetadata(newParent)
        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: newParent.ocId))

        var modifiedMetadata = lockFileMetadata
        modifiedMetadata.fileName = ".~lock.newtest.doc#"
        modifiedMetadata.size = Int64(tempData.count)
        modifiedMetadata.date = Date()
        modifiedMetadata.creationDate = Date(timeIntervalSinceNow: -100)
        let modifyTemplateItem = Item(
            metadata: modifiedMetadata,
            parentItemIdentifier: .init(newParent.ocId),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await lockItem.modify(
            itemTarget: modifyTemplateItem,
            changedFields: [
                .filename, .contents, .parentItemIdentifier, .creationDate, .contentModificationDate
            ],
            contents: tempUrl,
            dbManager: Self.dbManager
        )

        XCTAssertNil(error)
        XCTAssertEqual(modifiedItem?.itemIdentifier, lockItem.itemIdentifier)
        XCTAssertEqual(modifiedItem?.filename, modifiedMetadata.fileName)
        XCTAssertEqual(modifiedItem?.documentSize?.intValue, tempData.count)
        XCTAssertEqual(modifiedItem?.parentItemIdentifier.rawValue, newParent.ocId)
        XCTAssertEqual(modifiedItem?.contentModificationDate, modifiedMetadata.date)
        XCTAssertEqual(modifiedItem?.creationDate, modifiedMetadata.creationDate)
    }

    func testModifyLockFileToNonLockFileCompletesWithSync() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        // Construct lock file metadata
        let lockFileName = ".~lock.test.doc#"
        var lockFileMetadata = SendableItemMetadata(
            ocId: "lock-id", fileName: lockFileName, account: Self.account
        )
        lockFileMetadata.classFile = "lock"

        let lockItem = Item(
            metadata: lockFileMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        // Simulate new contents, even though this shouldn't matter
        let tempUrl = FileManager.default.temporaryDirectory.appendingPathComponent(lockFileName)
        let tempData = try XCTUnwrap(Data("updated, no longer a lock file".utf8))
        try tempData.write(to: tempUrl)

        let newParent = remoteFolder.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(newParent)
        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: newParent.ocId))

        var modifiedMetadata = lockFileMetadata
        modifiedMetadata.fileName = "nolongerlock.txt"
        modifiedMetadata.size = Int64(tempData.count)
        modifiedMetadata.date = Date()
        modifiedMetadata.creationDate = Date(timeIntervalSinceNow: -100)
        let modifyTemplateItem = Item(
            metadata: modifiedMetadata,
            parentItemIdentifier: .init(newParent.ocId),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (modifiedItem, error) = await lockItem.modify(
            itemTarget: modifyTemplateItem,
            changedFields: [
                .filename, .contents, .parentItemIdentifier, .creationDate, .contentModificationDate
            ],
            contents: tempUrl,
            dbManager: Self.dbManager
        )

        XCTAssertNil(error)

        let remoteItem = try XCTUnwrap(
            remoteFolder.children.first(where: { $0.name == modifiedMetadata.fileName })
        )

        // remote will always give new ocId on create
        XCTAssertNotEqual(modifiedItem?.itemIdentifier, lockItem.itemIdentifier)
        XCTAssertNotEqual(modifiedItem?.itemVersion.contentVersion, lockItem.itemVersion.contentVersion)

        XCTAssertEqual(modifiedItem?.itemIdentifier.rawValue, remoteItem.identifier)
        XCTAssertEqual(modifiedItem?.metadata.etag, remoteItem.versionIdentifier)

        XCTAssertEqual(modifiedItem?.filename, modifiedMetadata.fileName)
        XCTAssertEqual(modifiedItem?.documentSize?.intValue, tempData.count)
        XCTAssertEqual(modifiedItem?.parentItemIdentifier.rawValue, newParent.ocId)
        XCTAssertEqual(modifiedItem?.contentModificationDate, modifiedMetadata.date)

        XCTAssertNotEqual(modifiedItem?.metadata.classFile, "lock")
    }

    func testMoveToTrashFailsWhenNoTrashInCapabilities() async {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        XCTAssert(remoteInterface.capabilities.contains(##""undelete": true,"##))
        remoteInterface.capabilities =
            remoteInterface.capabilities.replacingOccurrences(of: ##""undelete": true,"##, with: "")

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let trashItem = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .trashContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (_, error) = await item.modify(
            itemTarget: trashItem,
            changedFields: [.parentItemIdentifier],
            contents: nil,
            dbManager: Self.dbManager
        )
        XCTAssertNotNil(error)
        XCTAssertEqual((error as NSError?)?.code, NSFeatureUnsupportedError)
    }
}
