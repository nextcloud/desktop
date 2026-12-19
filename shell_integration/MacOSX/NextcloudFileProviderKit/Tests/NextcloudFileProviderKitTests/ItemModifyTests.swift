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

    func testCancelledUploadRemainsUnuploadedAfterCompleteListing() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let listingInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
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

        @Sendable func assertListingReportsPendingUpload() async {
            let listing = await Enumerator.readServerUrl(
                Self.account.davFilesUrl,
                account: Self.account,
                remoteInterface: listingInterface,
                dbManager: dbManager,
                depth: .targetAndDirectChildren,
                persistDeletions: false,
                log: log
            )
            XCTAssertNil(listing.error)
            let listed = listing.metadatas?.first { $0.ocId == ocId }
            XCTAssertEqual(listed?.uploaded, false)
            XCTAssertEqual(listed?.etag, localETag)
            XCTAssertEqual(listed?.size, localSize)
        }

        remoteInterface.uploadHandler = {
            // Another device changes the server copy while the PUT is paused.
            let remoteCopy = listingInterface.rootItem?.children.first { $0.identifier == ocId }
            remoteCopy?.versionIdentifier = remoteETag
            remoteCopy?.data = remoteContents
            await assertListingReportsPendingUpload()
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
        await assertListingReportsPendingUpload()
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
        remoteInterface.uploadCommittedETag = "assembled-etag"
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
            staleLockToken: nil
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
        // The lock token is the upload precondition, so the pre-lock ETag is not sent as If-Match.
        XCTAssertNil(remoteInterface.lastUploadIfMatchHeader)
        XCTAssertEqual((error as? CocoaError)?.code, .fileWriteUnknown)
        let updatedMetadata = Self.dbManager.itemMetadata(ocId: itemMetadata.ocId)
        XCTAssertNil(updatedMetadata?.lockToken)
        XCTAssertEqual(updatedMetadata?.status, Status.uploadAwaitingReconciliation.rawValue)
    }

    func testModifyPassesIfMatchWithoutConflictOption() async throws {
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

        let (modifiedItem, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.contents, .contentModificationDate],
            contents: newContentsUrl,
            dbManager: Self.dbManager
        )

        XCTAssertNil(error)
        XCTAssertNotNil(modifiedItem)
        XCTAssertEqual(
            remoteInterface.lastUploadIfMatchHeader, "\"0\"",
            "Content upload must carry If-Match set to the quoted base etag."
        )
    }

    func testModifyBeforeFirstSyncUsesVerifiedServerVersion() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.enforceUploadIfMatch = true

        var itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        itemMetadata.uploaded = true
        itemMetadata.downloaded = true
        Self.dbManager.addItemMetadata(itemMetadata)
        remoteItem.versionIdentifier = "first-sync-server-etag"
        let initialRemoteContents = remoteItem.data

        let contents = Data("Updated content".utf8)
        let contentsURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: contentsURL) }
        try contents.write(to: contentsURL)

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let baseVersion = NSFileProviderItemVersion(
            contentVersion: NSFileProviderItemVersion.beforeFirstSyncComponent,
            metadataVersion: item.itemVersion.metadataVersion
        )

        if #available(macOS 26.0, *) {
            let (modifiedItem, error) = await item.modify(
                itemTarget: item,
                baseVersion: baseVersion,
                changedFields: [.contents],
                contents: contentsURL,
                options: .failOnConflict,
                dbManager: Self.dbManager
            )
            XCTAssertNil(modifiedItem)
            XCTAssertEqual((error as? NSFileProviderError)?.code, .localVersionConflictingWithServer)
            XCTAssertEqual(remoteInterface.uploadOperationCount, 0)
            XCTAssertEqual(remoteItem.data, initialRemoteContents)
        }

        itemMetadata.status = Status.uploadError.rawValue
        Self.dbManager.addItemMetadata(itemMetadata)
        let (modifiedItem, error) = await item.modify(
            itemTarget: item,
            baseVersion: baseVersion,
            changedFields: [.contents],
            contents: contentsURL,
            dbManager: Self.dbManager
        )
        XCTAssertNil(error)
        XCTAssertNotNil(modifiedItem)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 1)
        XCTAssertEqual(remoteInterface.lastUploadIfMatchHeader, "\"first-sync-server-etag\"")
        XCTAssertEqual(remoteItem.data, contents)
    }

    func testModifyBeforeFirstSyncDoesNotRenameAReusedServerPath() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)
        remoteItem.identifier = "reused-path-item"
        let originalPath = remoteItem.remotePath

        let contentsURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: contentsURL) }
        try Data("Updated content".utf8).write(to: contentsURL)

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        var targetMetadata = itemMetadata
        targetMetadata.fileName = "renamed.txt"
        let target = Item(
            metadata: targetMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let baseVersion = NSFileProviderItemVersion(
            contentVersion: NSFileProviderItemVersion.beforeFirstSyncComponent,
            metadataVersion: item.itemVersion.metadataVersion
        )

        let (modifiedItem, error) = await item.modify(
            itemTarget: target,
            baseVersion: baseVersion,
            changedFields: [.contents, .filename],
            contents: contentsURL,
            dbManager: Self.dbManager
        )
        XCTAssertNil(modifiedItem)
        XCTAssertEqual((error as? CocoaError)?.code, .fileWriteUnknown)
        XCTAssertEqual(remoteItem.remotePath, originalPath)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 0)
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

    func testModifyReportsNativeConflictAfterFolderListing() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("Native fail-on-conflict requires macOS 26+")
        }

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.enforceUploadIfMatch = true

        var itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        itemMetadata.uploaded = true
        itemMetadata.downloaded = true
        Self.dbManager.addItemMetadata(itemMetadata)
        remoteItem.versionIdentifier = "server-after-conflict"
        let serverContents = remoteItem.data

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
            baseVersion: item.itemVersion,
            changedFields: [.contents, .contentModificationDate],
            contents: newContentsUrl,
            options: .failOnConflict,
            dbManager: Self.dbManager
        )

        XCTAssertNil(modifiedItem)
        XCTAssertEqual((error as? CocoaError)?.code, .fileWriteUnknown)
        XCTAssertEqual(remoteInterface.lastUploadIfMatchHeader, "\"0\"")

        let updated = Self.dbManager.itemMetadata(ocId: itemMetadata.ocId)
        XCTAssertEqual(updated?.status, Status.uploadAwaitingReconciliation.rawValue)
        XCTAssertEqual(updated?.hasPendingUpload, true)
        XCTAssertEqual(updated?.etag, itemMetadata.etag)

        let read = await Enumerator.readServerUrl(
            Self.account.davFilesUrl,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            depth: .targetAndDirectChildren,
            log: FileProviderLogMock()
        )

        XCTAssertNil(read.error)
        XCTAssertEqual(read.changes?.updated.first { $0.ocId == itemMetadata.ocId }?.etag, remoteItem.versionIdentifier)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: itemMetadata.ocId)?.etag, remoteItem.versionIdentifier)

        let (retriedItem, retryError) = await item.modify(
            itemTarget: targetItem,
            baseVersion: item.itemVersion,
            changedFields: [.contents],
            contents: newContentsUrl,
            options: .failOnConflict,
            dbManager: Self.dbManager
        )

        XCTAssertNil(retriedItem)
        XCTAssertEqual((retryError as? NSFileProviderError)?.code, .localVersionConflictingWithServer)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 1)
        XCTAssertEqual(remoteItem.data, serverContents)
    }

    func testChunkedModifyWithoutConflictOptionLeavesRejectionPending() async throws {
        try await assertChunkedModifyLeavesRejectionPending(preparationError: nil)
    }

    func testChunkFolderFailureLeavesTheEditAwaitingAListing() async throws {
        try await assertChunkedModifyLeavesRejectionPending(preparationError: .errorChunkCreateFolder)
    }

    private func assertChunkedModifyLeavesRejectionPending(preparationError: NKError?) async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.enforceUploadIfMatch = true
        remoteInterface.chunkPreparationError = preparationError

        var itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        itemMetadata.uploaded = true
        itemMetadata.downloaded = true
        Self.dbManager.addItemMetadata(itemMetadata)
        remoteItem.versionIdentifier = "server-after-conflict"
        let serverContents = remoteItem.data

        let newContentsUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try "Updated content".write(to: newContentsUrl, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: newContentsUrl) }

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
            forcedChunkSize: 3,
            dbManager: Self.dbManager
        )

        XCTAssertNil(modifiedItem)
        let nsError = error as NSError?
        XCTAssertEqual(nsError?.domain, NSCocoaErrorDomain)
        XCTAssertEqual(nsError?.code, NSFileWriteUnknownError)
        XCTAssertEqual(remoteInterface.lastUploadIfMatchHeader, preparationError == nil ? "\"0\"" : nil)
        XCTAssertEqual(remoteInterface.uploadOperationCount, preparationError == nil ? 1 : 0)
        XCTAssertEqual(remoteItem.data, serverContents)
        let pending = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: itemMetadata.ocId))
        XCTAssertTrue(pending.hasPendingUpload)
        XCTAssertEqual(pending.status, Status.uploadAwaitingReconciliation.rawValue)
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
        XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize, "A write refused despite this client's own lock is not retried without its token.")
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

    /// A move refused because the item is locked is retried once the lock ends.
    func testMoveIsRetriedWhenLocked() async throws {
        try await assertMove(statusCode: 423, expected: .retried)
    }

    private enum ExpectedMoveOutcome: Equatable {
        case success
        case failure(NSFileProviderError.Code)
        /// Failed with the error the system retries for a refusal which ends by itself.
        case retried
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
            case .retried:
                XCTAssertNil(moved)
                XCTAssertEqual((error as NSError?)?.domain, NSCocoaErrorDomain)
                XCTAssertEqual((error as NSError?)?.code, NSFileWriteUnknownError)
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

    /// Verify the framework callback sequence caused by excluding a remotely synced bundle which gained a symbolic link.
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

        let (modifiedItem, error) = try await bundleItem.modify(
            itemTarget: bundleItem,
            changedFields: [.contents],
            contents: LocalBundleFixture.make(named: bundleFilename, withSymbolicLink: true),
            dbManager: Self.dbManager
        )

        XCTAssertNotNil(modifiedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertTrue(Self.dbManager.isItemExcludedFromSync(ocId: bundleMetadata.ocId))
        XCTAssertEqual(remoteInterface.uploadOperationCount, 0)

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

    /// A package on the ignore list which gained a symbolic link is still excluded from sync on modification, but without the bundle warning in the activity view.
    func testModifyIgnoredBundleIsExcludedWithoutBundleReport() async {
        let proxy = ExclusionCapturingAppProxy()
        let (bundleMetadata, modifiedItem, error) = await modifyBundleWithIgnoreList(named: "Talk.key", appProxy: proxy)

        XCTAssertNotNil(modifiedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertTrue(Self.dbManager.isItemExcludedFromSync(ocId: bundleMetadata.ocId))
        XCTAssertTrue(proxy.captured.isEmpty)
    }

    /// A package that is not on the ignore list produces the bundle warning when it gains a symbolic link.
    func testModifyBundleNotOnIgnoreListReportsExclusion() async {
        let proxy = ExclusionCapturingAppProxy()
        let filename = "Presentation.pages"
        let (bundleMetadata, modifiedItem, error) = await modifyBundleWithIgnoreList(named: filename, appProxy: proxy)

        XCTAssertNotNil(modifiedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertTrue(Self.dbManager.isItemExcludedFromSync(ocId: bundleMetadata.ocId))
        XCTAssertEqual(proxy.captured.map(\.fileName), [filename])
        XCTAssertEqual(proxy.captured.first?.reason, ItemExclusionReporter.reasonText(for: .bundleGainedUnsupportedEntry("Current")))
    }

    /// A package renamed off the ignore list still produces the bundle warning, because it is refused without being on the list.
    func testModifyRenamedIgnoredBundleReportsExclusion() async {
        let proxy = ExclusionCapturingAppProxy()
        let (bundleMetadata, modifiedItem, error) = await modifyBundleWithIgnoreList(named: "Talk.key", renamingTo: "Talk.pages", appProxy: proxy)

        XCTAssertEqual(modifiedItem?.filename, "Talk.pages")
        XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertTrue(Self.dbManager.isItemExcludedFromSync(ocId: bundleMetadata.ocId))
        XCTAssertEqual(proxy.captured.count, 1)
        XCTAssertEqual(proxy.captured.first?.reason, ItemExclusionReporter.reasonText(for: .bundleGainedUnsupportedEntry("Current")))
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
        XCTAssertEqual(proxy.captured.first?.reason, ItemExclusionReporter.reasonText(for: .bundleGainedUnsupportedEntry("Current")))
    }

    /// A bundle on the server as this client last transferred it: `Index.zip` and `Data/image.png`, with matching bundle base entries and modification dates equal to the local fixture's.
    private func makeSyncedBundle(named name: String = "test.key", localUrl: URL, remoteInterface: MockRemoteInterface) throws -> (Item, MockRemoteItem) {
        let remoteBundle = MockRemoteItem(identifier: "\(name)-id", name: name, remotePath: Self.account.davFilesUrl + "/" + name, directory: true, account: Self.account.ncKitAccount, username: Self.account.username, userId: Self.account.id, serverUrl: Self.account.serverUrl)
        remoteBundle.parent = rootItem
        rootItem.children.append(remoteBundle)

        let addChild = { (relativePath: String, parent: MockRemoteItem, directory: Bool) -> MockRemoteItem in
            let modificationDate = try? FileManager.default.attributesOfItem(atPath: localUrl.appendingPathComponent(relativePath).path)[.modificationDate] as? Date
            let child = MockRemoteItem(
                identifier: "\(name)/\(relativePath)-id",
                versionIdentifier: "etag-\(relativePath)",
                name: (relativePath as NSString).lastPathComponent,
                remotePath: remoteBundle.remotePath + "/" + relativePath,
                directory: directory,
                modificationDate: modificationDate ?? Date(),
                data: directory ? nil : (try? Data(contentsOf: localUrl.appendingPathComponent(relativePath))),
                account: Self.account.ncKitAccount,
                username: Self.account.username,
                userId: Self.account.id,
                serverUrl: Self.account.serverUrl
            )
            child.parent = parent
            parent.children.append(child)
            return child
        }

        _ = addChild("Index.zip", remoteBundle, false)
        let dataFolder = addChild("Data", remoteBundle, true)
        _ = addChild("Data/image.png", dataFolder, false)

        var metadata = remoteBundle.toItemMetadata(account: Self.account)
        metadata.contentType = UTType.package.identifier
        Self.dbManager.addItemMetadata(metadata)
        Self.dbManager.replaceBundleSyncBase(ocId: metadata.ocId, entries: [
            "": ("synced-version", true, 0, 0),
            "Index.zip": localBaseEntry("Index.zip", in: localUrl),
            "Data": ("", true, 0, 0),
            "Data/image.png": localBaseEntry("Data/image.png", in: localUrl)
        ])

        let item = Item(metadata: metadata, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager)
        return (item, remoteBundle)
    }

    /// The base entry of a local file as this client would have recorded it: the etag the synced fixture gives it on the server, and the file's local size and date.
    private func localBaseEntry(_ relativePath: String, in localUrl: URL) -> FilesDatabaseManager.BundleSyncBaseEntry {
        let attributes = try? FileManager.default.attributesOfItem(atPath: localUrl.appendingPathComponent(relativePath).path)
        return ("etag-" + relativePath, false, (attributes?[.size] as? NSNumber)?.int64Value ?? 0, (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
    }

    private func modifyBundleContents(
        _ item: Item,
        contents: URL,
        baseVersion: NSFileProviderItemVersion = NSFileProviderItemVersion(),
        options: NSFileProviderModifyItemOptions = [],
        progress: Progress = .init(),
        appProxy: (any AppProtocol)? = nil,
        serverVersionKept: (@Sendable () -> Void)? = nil
    ) async -> (Item?, Error?) {
        // The system describes the bundle as it finds it on disk, which is a package.
        var targetMetadata = item.metadata
        targetMetadata.contentType = UTType.package.identifier
        let target = Item(metadata: targetMetadata, parentItemIdentifier: item.parentItemIdentifier, account: Self.account, remoteInterface: item.remoteInterface, dbManager: Self.dbManager)

        return await item.modify(
            itemTarget: target,
            baseVersion: baseVersion,
            changedFields: [.contents],
            contents: contents,
            options: options,
            domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("test-domain-bundle"), displayName: "test"),
            progress: progress,
            dbManager: Self.dbManager,
            appProxy: appProxy,
            serverVersionKept: serverVersionKept
        )
    }

    private func conflictCopy(of name: String = "test") -> MockRemoteItem? {
        rootItem.children.first { $0.name.hasPrefix(name + " (conflicted copy ") }
    }

    /// A changed bundle uploads only what changed, leaves unchanged files alone, records the new state as the next base, and a second change right after it is no conflict.
    func testModifyBundleUploadsOnlyChangedEntries() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        let remoteImage = try XCTUnwrap(remoteBundle.children.first { $0.name == "Data" }?.children.first)

        try Data("changed index".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        try Data("new".utf8).write(to: localUrl.appendingPathComponent("Data/new.png"))

        let (modifiedItem, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(error)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 2)
        let remoteIndex = try XCTUnwrap(remoteBundle.children.first { $0.name == "Index.zip" })
        XCTAssertEqual(remoteIndex.data, Data("changed index".utf8))
        XCTAssertEqual(remoteImage.versionIdentifier, "etag-Data/image.png")
        XCTAssertEqual(remoteBundle.children.first { $0.name == "Data" }?.children.map(\.name).sorted(), ["image.png", "new.png"])
        let base = try XCTUnwrap(Self.dbManager.bundleSyncBase(ocId: item.itemIdentifier.rawValue))
        XCTAssertEqual(Set(base.keys), ["", "Index.zip", "Data", "Data/image.png", "Data/new.png"])
        XCTAssertEqual(base["Index.zip"]?.etag, remoteIndex.versionIdentifier)
        XCTAssertFalse(base[""]?.etag.isEmpty ?? true)

        try Data("changed again".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        let (_, secondError) = try await modifyBundleContents(XCTUnwrap(modifiedItem), contents: localUrl)

        XCTAssertNil(secondError)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 3)
        XCTAssertEqual(remoteIndex.data, Data("changed again".utf8))
        XCTAssertNil(conflictCopy())
    }

    /// A folder removed locally is removed on the server file by file, and its entries leave the base.
    func testModifyBundleDeletesLocallyRemovedFolder() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        try FileManager.default.removeItem(at: localUrl.appendingPathComponent("Data"))

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(error)
        XCTAssertEqual(remoteBundle.children.map(\.name), ["Index.zip"])
        XCTAssertEqual(remoteInterface.uploadOperationCount, 0)
        XCTAssertEqual(Set(Self.dbManager.bundleSyncBase(ocId: item.itemIdentifier.rawValue)?.keys ?? [:].keys), ["", "Index.zip"])
    }

    /// A folder replaced locally by a file of the same name replaces the folder on the server.
    func testModifyBundleReplacesFolderWithFile() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        try FileManager.default.removeItem(at: localUrl.appendingPathComponent("Data"))
        try Data("now a file".utf8).write(to: localUrl.appendingPathComponent("Data"))

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(error)
        let replaced = try XCTUnwrap(remoteBundle.children.first { $0.name == "Data" })
        XCTAssertFalse(replaced.directory)
        XCTAssertEqual(replaced.data, Data("now a file".utf8))
        XCTAssertNil(conflictCopy())
    }

    /// A file another client added inside the bundle is a conflict: it stays on the server, and the local version goes to a conflict copy.
    func testModifyBundleWithFileAddedOnServerKeepsBothVersions() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        let dataFolder = try XCTUnwrap(remoteBundle.children.first { $0.name == "Data" })
        let extra = MockRemoteItem(identifier: "extra-id", name: "extra.png", remotePath: dataFolder.remotePath + "/extra.png", data: Data("theirs".utf8), account: Self.account.ncKitAccount, username: Self.account.username, userId: Self.account.id, serverUrl: Self.account.serverUrl)
        extra.parent = dataFolder
        dataFolder.children.append(extra)
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(error)
        XCTAssertTrue(dataFolder.children.contains { $0.name == "extra.png" })
        XCTAssertEqual(remoteBundle.children.first { $0.name == "Index.zip" }?.data, Data("index".utf8))
        XCTAssertEqual(try XCTUnwrap(conflictCopy()).children.first { $0.name == "Index.zip" }?.data, Data("mine".utf8))
    }

    /// A file another client deleted inside the bundle is a conflict: it is not created again in the server copy.
    func testModifyBundleWithFileDeletedOnServerKeepsBothVersions() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        let dataFolder = try XCTUnwrap(remoteBundle.children.first { $0.name == "Data" })
        dataFolder.children = []
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(error)
        XCTAssertTrue(dataFolder.children.isEmpty)
        XCTAssertNotNil(conflictCopy())
    }

    /// Names on the server which differ only in case cannot both exist in a bundle on this Mac, so nothing is written, no conflict copy is made, and the user is told which name to rename.
    func testModifyBundleWithCaseOnlyNameVariantsIsReported() async throws {
        let localUrl = try LocalBundleFixture.make(named: "test.key")

        guard try localUrl.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false else {
            throw XCTSkip("The temporary folder is on a case-sensitive volume.")
        }

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        let variant = MockRemoteItem(identifier: "variant-id", versionIdentifier: "etag-index.zip", name: "index.zip", remotePath: remoteBundle.remotePath + "/index.zip", data: Data("other".utf8), account: Self.account.ncKitAccount, username: Self.account.username, userId: Self.account.id, serverUrl: Self.account.serverUrl)
        variant.parent = remoteBundle
        remoteBundle.children.append(variant)
        Self.dbManager.setBundleSyncBaseEntry(ocId: item.itemIdentifier.rawValue, path: "index.zip", entry: ("etag-index.zip", false, 5, 0))
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        let proxy = ExclusionCapturingAppProxy()

        let (_, error) = await modifyBundleContents(item, contents: localUrl, appProxy: proxy)

        XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
        XCTAssertEqual(variant.data, Data("other".utf8))
        XCTAssertEqual(remoteBundle.children.first { $0.name == "Index.zip" }?.data, Data("index".utf8))
        XCTAssertNil(conflictCopy())
        XCTAssertEqual(proxy.captured.first?.reason, ItemExclusionReporter.reasonText(for: .bundleWithCaseOnlyNames("index.zip")))
    }

    /// A local bundle based on another version than the one this client last transferred, as when the system discarded a download, is a conflict.
    func testModifyBundleBasedOnAnotherVersionKeepsBothVersions() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        Self.dbManager.setBundleSyncBaseEntry(ocId: item.itemIdentifier.rawValue, path: "", entry: ("downloaded-version", true, 0, 0))
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))

        let (_, error) = await modifyBundleContents(item, contents: localUrl, baseVersion: NSFileProviderItemVersion(contentVersion: Data("older-version".utf8), metadataVersion: Data()))

        XCTAssertNil(error)
        XCTAssertEqual(remoteBundle.children.first { $0.name == "Index.zip" }?.data, Data("index".utf8))
        XCTAssertNotNil(conflictCopy())
    }

    /// A server folder that replaced the bundle under the same name is never written into.
    func testModifyBundleWhoseServerFolderWasReplacedKeepsBothVersions() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        remoteBundle.identifier = "replacement-id"
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(error)
        XCTAssertEqual(remoteBundle.children.first { $0.name == "Index.zip" }?.data, Data("index".utf8))
        XCTAssertNotNil(conflictCopy())
    }

    /// A change larger than the available quota is refused before anything is written, and reported.
    func testModifyBundleOverQuotaWritesNothing() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        remoteBundle.quotaAvailableBytes = 3
        try Data("larger than the quota".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        let proxy = QuotaCapturingAppProxy()

        let (modifiedItem, error) = await modifyBundleContents(item, contents: localUrl, appProxy: proxy)

        XCTAssertNil(modifiedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .insufficientQuota)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 0)
        XCTAssertEqual(proxy.capturedItems.map(\.fileName), ["test.key"])
    }

    /// A cancelled transfer writes nothing.
    func testModifyBundleCancelledWritesNothing() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, _) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        let progress = Progress()
        progress.cancel()

        let (modifiedItem, error) = await modifyBundleContents(item, contents: localUrl, progress: progress)

        XCTAssertNil(modifiedItem)
        XCTAssertNotNil(error)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 0)
        XCTAssertNil(conflictCopy())
    }

    /// A base from a download requested after a conflict counts only once the local bundle holds a file exactly as downloaded; otherwise the local bundle may be an older version which the system kept, so it is a conflict and overwrites nothing.
    func testModifyBundleNotHoldingTheDownloadedVersionKeepsBothVersions() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        var downloaded = Self.dbManager.bundleSyncBase(ocId: item.itemIdentifier.rawValue) ?? [:]
        downloaded[""] = ("downloaded-version", true, FilesDatabaseManager.bundleBaseUnconfirmedDownload, 0)
        downloaded["Index.zip"]?.modificationDate += 60
        downloaded["Data/image.png"]?.modificationDate += 60
        Self.dbManager.replaceBundleSyncBase(ocId: item.itemIdentifier.rawValue, entries: downloaded)
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(error)
        XCTAssertEqual(remoteBundle.children.first { $0.name == "Index.zip" }?.data, Data("index".utf8))
        XCTAssertNotNil(conflictCopy())
        // The download following this second conflict is trusted, so saves which rewrite every file end the conflicts.
        XCTAssertEqual(Self.dbManager.bundleSyncBase(ocId: item.itemIdentifier.rawValue)?[""]?.size, FilesDatabaseManager.bundleBaseAwaitingDownloadAfterRepeatedConflict)
    }

    /// Without the server's naming rules, fetched or cached, nothing is written and the system retries once the server is reachable.
    func testModifyBundleWithoutCapabilitiesIsRetriedLater() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        remoteInterface.capabilities = ""
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, _) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertEqual((error as? NSFileProviderError)?.code, .serverUnreachable)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 0)
    }

    /// After this client's own upload, a member replaced by an older file, as a copy which keeps its date brings it in, is an ordinary edit.
    func testModifyBundleWithOlderReplacementFileUploadsIt() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        let image = localUrl.appendingPathComponent("Data/image.png")
        try Data("older photo".utf8).write(to: image)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)], ofItemAtPath: image.path)

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(error)
        XCTAssertEqual(remoteBundle.children.first { $0.name == "Data" }?.children.first?.data, Data("older photo".utf8))
        XCTAssertNil(conflictCopy())
    }

    /// A retried conflict keeps the name of its first conflict copy, even when the local bundle changed meanwhile, so no second copy is started.
    func testModifyBundleConflictRetryReusesTheConflictCopy() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        remoteBundle.children.first { $0.name == "Index.zip" }?.versionIdentifier = "etag-theirs"
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        remoteInterface.uploadError = NKError(statusCode: 503, fallbackDescription: "Service unavailable.")
        let (_, firstError) = await modifyBundleContents(item, contents: localUrl)
        XCTAssertNotNil(firstError)

        remoteInterface.uploadError = nil
        try Data("mine again".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(120)], ofItemAtPath: localUrl.appendingPathComponent("Index.zip").path)
        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(error)
        let copies = rootItem.children.filter { $0.name.hasPrefix("test (conflicted copy ") }
        XCTAssertEqual(copies.count, 1)
        XCTAssertEqual(copies.first?.children.first { $0.name == "Index.zip" }?.data, Data("mine again".utf8))
    }

    /// A conflict copy larger than the available quota is refused before its folder exists.
    func testModifyBundleConflictCopyOverQuotaCreatesNothing() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        remoteBundle.children.first { $0.name == "Index.zip" }?.versionIdentifier = "etag-theirs"
        rootItem.quotaAvailableBytes = 3
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertEqual((error as? NSFileProviderError)?.code, .insufficientQuota)
        XCTAssertNil(conflictCopy())
    }

    /// A bundle holding a name the server refuses, here a `.part` file, is excluded before anything is written.
    func testModifyBundleWithNameTheServerRefusesIsExcluded() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        let proxy = ExclusionCapturingAppProxy()
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        try Data("partial".utf8).write(to: localUrl.appendingPathComponent("Data/render.part"))

        let (_, error) = await modifyBundleContents(item, contents: localUrl, appProxy: proxy)

        XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 0)
        XCTAssertEqual(remoteBundle.children.first { $0.name == "Index.zip" }?.data, Data("index".utf8))
        XCTAssertEqual(proxy.captured.first?.reason, ItemExclusionReporter.reasonText(for: .bundleGainedUnsupportedEntry("Data/render.part")))
    }

    /// Another client's change to a file this client leaves alone, found after the uploads, stops the transfer before anything is removed.
    func testModifyBundleChecksServerBeforeRemoving() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        try FileManager.default.removeItem(at: localUrl.appendingPathComponent("Data"))
        try Data("new".utf8).write(to: localUrl.appendingPathComponent("New.zip"))

        remoteInterface.uploadHandler = {
            // Another client rewrites `Index.zip`, which is unchanged locally, while this client uploads `New.zip`.
            remoteInterface.rootItem?.children.first { $0.name == "test.key" }?.children.first { $0.name == "Index.zip" }?.versionIdentifier = "etag-theirs"
        }

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(error)
        XCTAssertEqual(remoteBundle.children.first { $0.name == "Data" }?.children.map(\.name), ["image.png"])
        XCTAssertNotNil(conflictCopy())
    }

    /// A transfer cancelled while it runs is reported as cancelled, not as a failure to synchronize.
    func testModifyBundleCancelledDuringUploadReportsCancellation() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, _) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        try Data("new".utf8).write(to: localUrl.appendingPathComponent("New.zip"))
        let progress = Progress()
        remoteInterface.uploadHandler = { progress.cancel() }

        let (_, error) = await modifyBundleContents(item, contents: localUrl, progress: progress)

        XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 1)
    }

    /// A transfer whose final check fails partway stays in upload state with its recorded version and stored row untouched, so the next attempt can tell.
    func testModifyBundleFailingFinalCheckStaysInUploadState() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, _) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        let storedEtag = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue)).etag
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        remoteInterface.uploadHandler = {
            // The bundle itself still reads, its folder `Data` no longer does.
            remoteInterface.rootItem?.children.first { $0.name == "test.key" }?.versionIdentifier = "etag-after-upload"
            remoteInterface.enumerateErrorBySuffix["/test.key/Data"] = NKError(statusCode: 503, fallbackDescription: "Service unavailable.")
        }

        let (modifiedItem, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(modifiedItem)
        XCTAssertNotNil(error)
        let stored = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue))
        XCTAssertEqual(stored.status, Status.uploadError.rawValue)
        XCTAssertEqual(stored.etag, storedEtag)
        XCTAssertEqual(Self.dbManager.bundleSyncBase(ocId: item.itemIdentifier.rawValue)?[""]?.etag, "synced-version")
    }

    /// A bundle stored as a plain folder, whose package type only the system knows, still has its contents change transferred.
    func testModifyBundleKnownOnlyToTheSystemIsTransferred() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "Project.ncpkgtest")
        let (_, remoteBundle) = try makeSyncedBundle(named: "Project.ncpkgtest", localUrl: localUrl, remoteInterface: remoteInterface)
        var storedMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "Project.ncpkgtest-id"))
        storedMetadata.contentType = UTType.folder.identifier
        Self.dbManager.addItemMetadata(storedMetadata)
        let stored = Item(metadata: storedMetadata, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager)
        var targetMetadata = storedMetadata
        targetMetadata.contentType = UTType.package.identifier
        let target = Item(metadata: targetMetadata, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager)
        XCTAssertFalse(stored.isBundleOrPackage)
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))

        let (_, error) = await stored.modify(itemTarget: target, changedFields: [.contents], contents: localUrl, dbManager: Self.dbManager)

        XCTAssertNil(error)
        XCTAssertEqual(remoteBundle.children.first { $0.name == "Index.zip" }?.data, Data("mine".utf8))
    }

    /// A large entry with a long path inside a bundle is uploaded in chunks.
    func testModifyBundleUploadsLongPathInChunks() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        let longName = String(repeating: "Long name ", count: 12) + ".bin"
        try Data(repeating: 7, count: 32).write(to: localUrl.appendingPathComponent("Data").appendingPathComponent(longName))

        let (_, error) = await item.modify(itemTarget: item, changedFields: [.contents], contents: localUrl, forcedChunkSize: 8, dbManager: Self.dbManager)

        XCTAssertNil(error)
        XCTAssertEqual(remoteBundle.children.first { $0.name == "Data" }?.children.first { $0.name == longName }?.data, Data(repeating: 7, count: 32))
    }

    /// A bundle with a file whose name has a control character, such as the `Icon\r` of a custom Finder icon, is excluded before anything is written.
    func testModifyBundleWithControlCharacterNameIsExcluded() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        try Data().write(to: localUrl.appendingPathComponent("Icon\r"))

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 0)
        XCTAssertEqual(remoteBundle.children.first { $0.name == "Index.zip" }?.data, Data("index".utf8))
    }

    /// A document file which only carries an execute bit, as after a copy from a volume which marks every file executable, does not exclude the bundle.
    func testModifyBundleWithExecutableBitOnDocumentIsTransferred() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: localUrl.appendingPathComponent("Index.zip").path)

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(error)
        XCTAssertEqual(remoteBundle.children.first { $0.name == "Index.zip" }?.data, Data("mine".utf8))
    }

    /// A folder removed locally is removed on the server only when nothing new was added to it meanwhile; otherwise the result is a conflict and the added file stays.
    func testModifyBundleKeepsFolderSomeoneAddedTo() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        let dataFolder = try XCTUnwrap(remoteBundle.children.first { $0.name == "Data" })
        try FileManager.default.removeItem(at: localUrl.appendingPathComponent("Data"))
        let account = Self.account
        remoteInterface.deleteCallHandler = {
            // Another client adds a file to `Data` while this client removes its contents.
            guard !dataFolder.children.contains(where: { $0.name == "late.png" }) else {
                return
            }

            let late = MockRemoteItem(identifier: "late-id", name: "late.png", remotePath: dataFolder.remotePath + "/late.png", data: Data("late".utf8), account: account.ncKitAccount, username: account.username, userId: account.id, serverUrl: account.serverUrl)
            late.parent = dataFolder
            dataFolder.children.append(late)
        }

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(error)
        XCTAssertTrue(remoteBundle.children.contains { $0 === dataFolder })
        XCTAssertTrue(dataFolder.children.contains { $0.name == "late.png" })
        XCTAssertNotNil(conflictCopy())
    }

    /// A conflict copy which was completed is never written into again by a later conflict: that one gets a new copy.
    func testModifyBundleLaterConflictDoesNotWriteIntoFinishedCopy() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        remoteBundle.children.first { $0.name == "Index.zip" }?.versionIdentifier = "etag-theirs"
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        let (_, firstError) = await modifyBundleContents(item, contents: localUrl)
        XCTAssertNil(firstError)
        let firstCopy = try XCTUnwrap(conflictCopy())

        remoteBundle.children.first { $0.name == "Index.zip" }?.versionIdentifier = "etag-theirs-again"
        try Data("mine again".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(error)
        XCTAssertEqual(firstCopy.children.first { $0.name == "Index.zip" }?.data, Data("mine".utf8))
        XCTAssertEqual(rootItem.children.filter { $0.name.hasPrefix("test (conflicted copy ") }.count, 2)
    }

    /// A write of this client whose response was lost is recognized on the next attempt, which completes without a conflict copy.
    func testModifyBundleRecoversFromLostUploadResponse() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        remoteInterface.uploadResponseError = NKError(statusCode: 504, fallbackDescription: "Gateway timeout.")
        let (_, firstError) = await modifyBundleContents(item, contents: localUrl)
        XCTAssertNotNil(firstError)

        remoteInterface.uploadResponseError = nil
        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(error)
        XCTAssertEqual(remoteBundle.children.first { $0.name == "Index.zip" }?.data, Data("mine".utf8))
        XCTAssertNil(conflictCopy())
    }

    /// A changed bundle reaches the server's upload area completely before any file is placed, and an empty file, which has nothing to stage, is written in place.
    func testModifyBundleStagesEveryFileBeforePlacingAny() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        try Data("new".utf8).write(to: localUrl.appendingPathComponent("Data/new.png"))
        try Data().write(to: localUrl.appendingPathComponent("Empty.txt"))

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(error)
        let log = remoteInterface.stagingLog
        let staged = ["Data/new.png", "Index.zip"].map { remoteBundle.remotePath + "/" + $0 }
        XCTAssertEqual(log.filter { $0.hasPrefix("stage ") }.sorted(), staged.map { "stage " + $0 })
        XCTAssertEqual(log.filter { $0.hasPrefix("assemble ") }.sorted(), staged.map { "assemble " + $0 })
        XCTAssertLessThan(try XCTUnwrap(log.lastIndex { $0.hasPrefix("stage ") }), try XCTUnwrap(log.firstIndex { $0.hasPrefix("assemble ") }))
        XCTAssertTrue(remoteInterface.stagedUploads.isEmpty)
        XCTAssertEqual(remoteBundle.children.first { $0.name == "Index.zip" }?.data, Data("mine".utf8))
        XCTAssertEqual(remoteBundle.children.first { $0.name == "Data" }?.children.first { $0.name == "new.png" }?.data, Data("new".utf8))
        XCTAssertEqual(remoteBundle.children.first { $0.name == "Empty.txt" }?.data, Data())
        XCTAssertNil(conflictCopy())
    }

    /// A file the server refuses while the bundle is staged leaves the server copy as it was, and the next attempt transfers the bundle without a conflict.
    func testModifyBundleRefusedWhileStagingLeavesServerCopyUntouched() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        let remoteIndex = try XCTUnwrap(remoteBundle.children.first { $0.name == "Index.zip" })
        let remoteImage = try XCTUnwrap(remoteBundle.children.first { $0.name == "Data" }?.children.first { $0.name == "image.png" })
        let originalIndex = remoteIndex.data
        let originalImage = remoteImage.data
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        try Data("my image".utf8).write(to: localUrl.appendingPathComponent("Data/image.png"))
        let refusal = NKError(statusCode: 403, fallbackDescription: "Refused by an access rule.")
        remoteInterface.uploadHandler = {
            if remoteInterface.stagingLog.count == 2 {
                remoteInterface.uploadError = refusal
            }
        }

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNotNil(error)
        XCTAssertFalse(remoteInterface.stagingLog.contains { $0.hasPrefix("assemble ") })
        XCTAssertEqual(remoteIndex.data, originalIndex)
        XCTAssertEqual(remoteImage.data, originalImage)

        remoteInterface.uploadHandler = nil
        remoteInterface.uploadError = nil
        let (_, retryError) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(retryError)
        XCTAssertEqual(remoteIndex.data, Data("mine".utf8))
        XCTAssertEqual(remoteImage.data, Data("my image".utf8))
        XCTAssertNil(conflictCopy())
    }

    /// A change someone else makes while the bundle is staged is found before anything is placed, so the server copy keeps that change whole and the local version goes to a conflict copy.
    func testModifyBundleChangedWhileStagingPlacesNothing() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        let remoteIndex = try XCTUnwrap(remoteBundle.children.first { $0.name == "Index.zip" })
        let originalIndex = remoteIndex.data
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        remoteInterface.uploadHandler = {
            let image = remoteInterface.rootItem?.children.first { $0.name == "test.key" }?.children.first { $0.name == "Data" }?.children.first { $0.name == "image.png" }
            image?.versionIdentifier = "etag-theirs"
            image?.data = Data("theirs".utf8)
        }

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(error)
        XCTAssertEqual(remoteInterface.stagingLog, ["stage " + remoteBundle.remotePath + "/Index.zip"])
        XCTAssertEqual(remoteIndex.data, originalIndex)
        XCTAssertEqual(remoteBundle.children.first { $0.name == "Data" }?.children.first { $0.name == "image.png" }?.data, Data("theirs".utf8))
        XCTAssertEqual(conflictCopy()?.children.first { $0.name == "Index.zip" }?.data, Data("mine".utf8))
    }

    /// A file in a folder the change adds is staged before the folder exists on the server, and placed once the folder is created.
    func testModifyBundleAddingFolderStagesItsFileBeforeCreatingIt() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        try FileManager.default.createDirectory(at: localUrl.appendingPathComponent("New"), withIntermediateDirectories: true)
        try Data("new".utf8).write(to: localUrl.appendingPathComponent("New/a.png"))
        remoteInterface.uploadHandler = {
            XCTAssertNil(remoteInterface.rootItem?.children.first { $0.name == "test.key" }?.children.first { $0.name == "New" })
        }

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(error)
        XCTAssertEqual(remoteInterface.stagingLog, ["stage", "assemble"].map { $0 + " " + remoteBundle.remotePath + "/New/a.png" })
        XCTAssertEqual(remoteBundle.children.first { $0.name == "New" }?.children.first { $0.name == "a.png" }?.data, Data("new".utf8))
        XCTAssertNil(conflictCopy())
    }

    /// A file someone else removes while the bundle is staged ends the transfer as a conflict, although the server reports the removed file as missing rather than as a failed precondition.
    func testModifyBundleFileRemovedWhileStagingIsConflict() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        let remoteIndex = try XCTUnwrap(remoteBundle.children.first { $0.name == "Index.zip" })
        let originalIndex = remoteIndex.data
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        try Data("my image".utf8).write(to: localUrl.appendingPathComponent("Data/image.png"))
        remoteInterface.uploadHandler = {
            remoteInterface.rootItem?.children.first { $0.name == "test.key" }?.children.first { $0.name == "Data" }?.children.removeAll { $0.name == "image.png" }
        }

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(error)
        XCTAssertFalse(remoteInterface.stagingLog.contains { $0.hasPrefix("assemble ") })
        XCTAssertEqual(remoteIndex.data, originalIndex)
        XCTAssertEqual(conflictCopy()?.children.first { $0.name == "Index.zip" }?.data, Data("mine".utf8))
    }

    /// A staged file the server removed before it was placed, as it does with old upload folders, is uploaded again in place, and the transfer completes.
    func testModifyBundleWithExpiredStagingUploadsAgain() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        let remoteIndex = try XCTUnwrap(remoteBundle.children.first { $0.name == "Index.zip" })
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        remoteInterface.enumerateHandler = {
            remoteInterface.stagedUploads = [:]
        }

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(error)
        XCTAssertEqual(remoteInterface.stagingLog, ["stage", "assemble"].map { $0 + " " + remoteBundle.remotePath + "/Index.zip" })
        XCTAssertEqual(remoteInterface.uploadOperationCount, 2)
        XCTAssertEqual(remoteIndex.data, Data("mine".utf8))
        XCTAssertNil(conflictCopy())
    }

    /// A staged file whose placement the server refuses for now, because another request holds the file, ends the transfer with an error the system retries, not one it holds back for good.
    func testModifyBundleRefusedByALockIsRetried() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        let remoteIndex = try XCTUnwrap(remoteBundle.children.first { $0.name == "Index.zip" })
        let originalIndex = remoteIndex.data
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        remoteInterface.assemblyError = NKError(statusCode: 423, fallbackDescription: "Locked")

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertEqual((error as NSError?)?.domain, NSCocoaErrorDomain)
        XCTAssertEqual((error as NSError?)?.code, NSFileWriteUnknownError)
        XCTAssertEqual(remoteIndex.data, originalIndex)

        remoteInterface.assemblyError = nil
        let (_, retryError) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(retryError)
        XCTAssertEqual(remoteIndex.data, Data("mine".utf8))
        XCTAssertNil(conflictCopy())
    }

    /// A bundle deleted on the server leaves upload state, so the next listing reports the deletion and the system can decide about the local edit.
    func testModifyBundleDeletedOnServerLeavesUploadState() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, _) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        rootItem.children.removeAll { $0.name == "test.key" }
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))

        _ = await modifyBundleContents(item, contents: localUrl)

        let stored = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue))
        XCTAssertEqual(stored.status, Status.normal.rawValue)
        XCTAssertTrue(stored.uploaded)
    }

    /// A bundle whose name looks like an Office lock file still has its contents change uploaded.
    func testModifyBundleNamedLikeLockFileIsTransferred() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "~$Draft.key")
        let (item, remoteBundle) = try makeSyncedBundle(named: "~$Draft.key", localUrl: localUrl, remoteInterface: remoteInterface)
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(error)
        XCTAssertEqual(remoteBundle.children.first { $0.name == "Index.zip" }?.data, Data("mine".utf8))
    }

    /// A name forbidden by the server's announced rules, here a character, excludes the bundle before anything is written.
    func testModifyBundleWithNameForbiddenByCapabilitiesIsExcluded() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        remoteInterface.capabilities = remoteInterface.capabilities.replacingOccurrences(of: "\"blacklisted_files\": [", with: "\"forbidden_filename_characters\": [\":\"],\n\"blacklisted_files\": [")
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, _) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        try Data("take".utf8).write(to: localUrl.appendingPathComponent("Data/Vox: take 2.wav"))

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 0)
    }

    /// A Mach-O file with an execute bit excludes the bundle like a script does.
    func testModifyBundleWithMachOExecutableIsExcluded() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, _) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        let tool = localUrl.appendingPathComponent("Data/tool")
        try Data([0xCF, 0xFA, 0xED, 0xFE, 0x07, 0x00]).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 0)
    }

    /// A synchronized bundle which gained an executable file is excluded, and its server copy stays.
    func testModifyBundleWithExecutableIsExcluded() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key", withExecutable: true)
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        let proxy = ExclusionCapturingAppProxy()

        let (_, error) = await modifyBundleContents(item, contents: localUrl, appProxy: proxy)

        XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 0)
        XCTAssertNil(remoteBundle.children.first { $0.name == "run.sh" })
        XCTAssertEqual(proxy.captured.first?.reason, ItemExclusionReporter.reasonText(for: .bundleGainedUnsupportedEntry("run.sh")))
    }

    /// When the bundle changed on the server too, the server copy stays untouched, the local version goes to a conflict copy of the whole bundle, and the system is told to fetch the server version.
    func testModifyBundleChangedOnServerKeepsBothVersions() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        let remoteImage = try XCTUnwrap(remoteBundle.children.first { $0.name == "Data" }?.children.first)
        remoteImage.versionIdentifier = "etag-theirs"
        remoteImage.data = Data("theirs".utf8)
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        let serverVersionKept = OSAllocatedUnfairLock(initialState: false)

        let (modifiedItem, error) = await modifyBundleContents(item, contents: localUrl, serverVersionKept: { serverVersionKept.withLock { $0 = true } })

        XCTAssertNil(error)
        XCTAssertEqual(modifiedItem?.itemIdentifier, item.itemIdentifier)
        XCTAssertTrue(serverVersionKept.withLock { $0 })
        XCTAssertEqual(remoteBundle.children.first { $0.name == "Index.zip" }?.data, Data("index".utf8))
        XCTAssertEqual(remoteImage.data, Data("theirs".utf8))
        let copy = try XCTUnwrap(rootItem.children.first { $0.name.hasPrefix("test (conflicted copy ") && $0.name.hasSuffix(").key") })
        XCTAssertEqual(copy.children.first { $0.name == "Index.zip" }?.data, Data("mine".utf8))
        XCTAssertEqual(copy.children.first { $0.name == "Data" }?.children.first { $0.name == "image.png" }?.data, Data("image".utf8))
    }

    /// When the system asks to fail on conflicts, a bundle changed on both sides is refused with the conflict error before anything is written.
    func testModifyBundleChangedOnServerFailsOnConflictWhenAsked() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("The conflict error needs macOS 26.")
        }

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        remoteBundle.children.first { $0.name == "Index.zip" }?.versionIdentifier = "etag-theirs"
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))

        let (modifiedItem, error) = await modifyBundleContents(item, contents: localUrl, options: [.failOnConflict])

        XCTAssertNil(modifiedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .localVersionConflictingWithServer)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 0)
        XCTAssertFalse(rootItem.children.contains { $0.name.contains("conflicted copy") })
    }

    /// A bundle this client never transferred has no base, so its first modification keeps both versions instead of guessing.
    func testModifyBundleWithoutBaseKeepsBothVersions() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        Self.dbManager.replaceBundleSyncBase(ocId: item.itemIdentifier.rawValue, entries: [:])
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(error)
        XCTAssertEqual(remoteBundle.children.first { $0.name == "Index.zip" }?.data, Data("index".utf8))
        let copy = try XCTUnwrap(rootItem.children.first { $0.name.hasPrefix("test (conflicted copy ") })
        XCTAssertEqual(copy.children.first { $0.name == "Index.zip" }?.data, Data("mine".utf8))
    }

    /// A conflict copy that cannot be completed is reported as an error, and neither the server copy nor the local bundle is replaced.
    func testModifyBundleConflictCopyFailureChangesNothing() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        remoteBundle.children.first { $0.name == "Index.zip" }?.versionIdentifier = "etag-theirs"
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))
        remoteInterface.uploadError = NKError(statusCode: 503, fallbackDescription: "Service unavailable.")
        let serverVersionKept = OSAllocatedUnfairLock(initialState: false)

        let (modifiedItem, error) = await modifyBundleContents(item, contents: localUrl, serverVersionKept: { serverVersionKept.withLock { $0 = true } })

        XCTAssertNil(modifiedItem)
        XCTAssertNotNil(error)
        XCTAssertFalse(serverVersionKept.withLock { $0 })
        XCTAssertEqual(remoteBundle.children.first { $0.name == "Index.zip" }?.data, Data("index".utf8))
    }

    /// A write another client makes during the transfer is never overwritten: the server refuses the upload, and the local version goes to a conflict copy.
    func testModifyBundleKeepsOtherClientsWriteDuringTransfer() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        let remoteIndex = try XCTUnwrap(remoteBundle.children.first { $0.name == "Index.zip" })
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))

        remoteInterface.uploadHandler = {
            // Another client writes `Index.zip` once, while this client's upload of it is under way.
            guard let index = remoteInterface.rootItem?.children.first(where: { $0.name == "test.key" })?.children.first(where: { $0.name == "Index.zip" }),
                  index.versionIdentifier == "etag-Index.zip"
            else {
                return
            }

            index.versionIdentifier = "etag-theirs"
            index.data = Data("theirs".utf8)
        }

        let (_, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(error)
        XCTAssertEqual(remoteIndex.data, Data("theirs".utf8))
        let copy = try XCTUnwrap(rootItem.children.first { $0.name.hasPrefix("test (conflicted copy ") })
        XCTAssertEqual(copy.children.first { $0.name == "Index.zip" }?.data, Data("mine".utf8))
    }

    /// A bundle deleted on the server and then edited locally is left alone on both sides, and is not reported as a missing item.
    func testModifyBundleDeletedOnServerWritesNothing() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, _) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        rootItem.children.removeAll { $0.name == "test.key" }
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))

        let (modifiedItem, error) = await modifyBundleContents(item, contents: localUrl)

        XCTAssertNil(modifiedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 0)
        XCTAssertFalse(rootItem.children.contains { $0.name.hasSuffix(".key") })
    }

    /// Renaming a synchronized bundle moves it on the server without uploading its contents.
    func testModifyBundleRenameMovesOnServer() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        var targetMetadata = item.metadata
        targetMetadata.fileName = "renamed.key"
        targetMetadata.fileNameView = "renamed.key"
        let target = Item(metadata: targetMetadata, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager)

        let (modifiedItem, error) = await item.modify(itemTarget: target, changedFields: [.filename], contents: nil, dbManager: Self.dbManager)

        XCTAssertNil(error)
        XCTAssertEqual(modifiedItem?.filename, "renamed.key")
        XCTAssertEqual(remoteBundle.name, "renamed.key")
        XCTAssertEqual(remoteBundle.children.count, 2)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 0)
    }

    /// A bundle whose last transfer failed can still be renamed: its folder has no content version to verify, and the next transfer checks its contents.
    func testModifyBundleRenameAfterFailedTransferMovesOnServer() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, remoteBundle) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        var failed = item.metadata
        failed.status = Status.uploadError.rawValue
        failed.uploaded = false
        Self.dbManager.addItemMetadata(failed)
        let failedItem = Item(metadata: failed, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager)
        var targetMetadata = failed
        targetMetadata.fileName = "renamed.key"
        targetMetadata.fileNameView = "renamed.key"
        let target = Item(metadata: targetMetadata, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager)

        let (modifiedItem, error) = await failedItem.modify(itemTarget: target, changedFields: [.filename], contents: nil, dbManager: Self.dbManager)

        XCTAssertNil(error)
        XCTAssertEqual(modifiedItem?.filename, "renamed.key")
        XCTAssertEqual(remoteBundle.name, "renamed.key")
    }

    /// The partial server folder of an unfinished conflict copy may be deleted on the server before the retry. The retry makes the copy again instead of being held back by the row of the deleted folder.
    func testModifyBundleRetiresRowOfDeletedPartialConflictCopy() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        let localUrl = try LocalBundleFixture.make(named: "test.key")
        let (item, _) = try makeSyncedBundle(localUrl: localUrl, remoteInterface: remoteInterface)
        let copyDate = Date(timeIntervalSince1970: 1_700_000_000)
        Self.dbManager.setBundleSyncBaseEntry(ocId: item.itemIdentifier.rawValue, path: "", entry: ("downloaded-version", true, 0, copyDate.timeIntervalSince1970))
        let copyName = Item.bundleConflictCopyName(for: "test.key", date: copyDate)
        let deletedCopy = MockRemoteItem(identifier: "deleted-copy-id", name: copyName, remotePath: Self.account.davFilesUrl + "/" + copyName, directory: true, account: Self.account.ncKitAccount, username: Self.account.username, userId: Self.account.id, serverUrl: Self.account.serverUrl)
        var staleCopy = deletedCopy.toItemMetadata(account: Self.account)
        staleCopy.status = Status.uploadError.rawValue
        staleCopy.uploaded = false
        Self.dbManager.addItemMetadata(staleCopy)
        try Data("mine".utf8).write(to: localUrl.appendingPathComponent("Index.zip"))

        let (_, error) = await modifyBundleContents(item, contents: localUrl, baseVersion: NSFileProviderItemVersion(contentVersion: Data("older-version".utf8), metadataVersion: Data()))

        XCTAssertNil(error)
        let copy = try XCTUnwrap(conflictCopy())
        XCTAssertEqual(copy.name, copyName)
        XCTAssertEqual(copy.children.first { $0.name == "Index.zip" }?.data, Data("mine".utf8))
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: "deleted-copy-id")?.deleted, true)
    }

    /// Modifies the contents of a bundle folder that is on the server and in the database to contain a symbolic link, optionally renaming it or moving it into another folder below the root.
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

        changedFields.insert(.contents)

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
            contents: try? LocalBundleFixture.make(named: filename, withSymbolicLink: true),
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
        await assertIgnoredDestinationDeleteFailureIsRetried(.urlError)
    }

    /// A remote item locked by another request is no permanent refusal, so the move into an ignored destination is retried.
    func testModifyIntoIgnoredDestinationIsRetriedWhenRemoteItemIsLocked() async {
        await assertIgnoredDestinationDeleteFailureIsRetried(NKError(statusCode: 423, fallbackDescription: "Locked"))
    }

    private func assertIgnoredDestinationDeleteFailureIsRetried(_ deleteError: NKError) async {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        remoteInterface.deleteError = deleteError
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

    func testMoveFolderToTrashReportsFailedChildListing() async {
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
        rootItem.children = [remoteFolder]
        remoteFolder.parent = rootItem
        remoteInterface.enumerateErrorBySuffix["folder (trashed)"] = NKError(error: URLError(.notConnectedToInternet))

        let folderMetadata = remoteFolder.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(folderMetadata)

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

        let (_, error) = await folderItem.modify(
            itemTarget: trashFolderItem,
            changedFields: [.parentItemIdentifier],
            contents: nil,
            dbManager: Self.dbManager
        )
        XCTAssertEqual((error as? NSFileProviderError)?.code, .serverUnreachable)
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

    func testMoveFolderToTrashMovesUnmatchedChildrenBelowTrashedFolder() async throws {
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

        var itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        itemMetadata.fileId = ""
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
        let trashedFolderItem = try XCTUnwrap(trashedFolderItemMaybe)
        XCTAssertNotEqual(trashedFolderItem.metadata.fileName, folderMetadata.fileName)

        let trashChildItemMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: itemMetadata.ocId))
        XCTAssertEqual(
            trashChildItemMetadata.serverUrl,
            trashedFolderItem.metadata.serverUrl + "/" + trashedFolderItem.metadata.fileName
        )
        XCTAssertEqual(
            Self.dbManager.parentItemIdentifierFromMetadata(trashChildItemMetadata)?.rawValue,
            folderMetadata.ocId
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
        let uploadId = try XCTUnwrap(remoteInterface.currentChunks.keys.first)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: itemMetadata.ocId)?.chunkUploadId, uploadId)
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
        let uploadIdentifier = try XCTUnwrap(remoteInterface.currentChunks.keys.first)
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

        let modificationDate = Date(timeIntervalSince1970: 1_700_000_000)
        let cancellation = NetworkOperationCancellation(log: FileProviderLogMock())
        let checksum = try CreateUploadChecksum.header(forFileAt: newContentsUrl.path, cancellation: cancellation)
        let chunkUploadId = chunkUploadIdentifier(
            forItemWithIdentifier: itemMetadata.ocId,
            fileSize: Int64(newContents.count),
            modificationDate: modificationDate,
            version: (itemMetadata.remotePath(), checksum)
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
