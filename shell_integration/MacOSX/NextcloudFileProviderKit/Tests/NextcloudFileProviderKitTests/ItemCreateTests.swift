//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
@preconcurrency import FileProvider
import GRDB
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
import NextcloudKit
import TestInterface
import UniformTypeIdentifiers
import XCTest

/// Captures the quota XPC calls so tests can verify the extension informs the main app on
/// quota refusals (per-item + per-folder summary). See nextcloud/desktop#9598.
final class QuotaCapturingAppProxy: NSObject, AppProtocol {
    struct ItemCapture: Equatable {
        let fileName: String
        let fileBytes: Int64?
        let availableBytes: Int64?
        let domainIdentifier: String
    }

    var capturedItems: [ItemCapture] = []
    var capturedSummaryDomains: [String] = []

    func presentFileActions(_: String, path _: String, remoteItemPath _: String, withDomainIdentifier _: String) {}
    func presentUnifiedSharing(forItem _: String, localPath _: String, remoteItemPath _: String, forDomainIdentifier _: String) {}
    func openItemInBrowser(_: String, remoteItemPath _: String, forDomainIdentifier _: String) {}
    func copyInternalLink(forItem _: String, remoteItemPath _: String, forDomainIdentifier _: String) {}
    func reportSyncStatus(_: String, forDomainIdentifier _: String) {}
    func reportItemExcluded(fromSync _: String, fileName _: String, reason _: String, forDomainIdentifier _: String, itemIdentifier _: String?) {}

    func reportInsufficientQuota(
        forItem _: String,
        fileName: String,
        fileBytes: NSNumber?,
        availableBytes: NSNumber?,
        forDomainIdentifier domainIdentifier: String
    ) {
        capturedItems.append(
            ItemCapture(
                fileName: fileName,
                fileBytes: fileBytes?.int64Value,
                availableBytes: availableBytes?.int64Value,
                domainIdentifier: domainIdentifier
            )
        )
    }

    func reportInsufficientQuotaSummary(forDomainIdentifier domainIdentifier: String) {
        capturedSummaryDomains.append(domainIdentifier)
    }
}

final class ItemCreateTests: NextcloudFileProviderKitTestCase {
    static let account = Account(
        user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd"
    )
    private static let attemptedContents = Data("stored contents".utf8)
    private static let attemptedChecksum = "SHA256:e78d42f505e9545356b716a57342aaa87c469b579ea440dd5eb8348d66521bbc"
    private static let uploadedModificationDate = Date(timeIntervalSince1970: 1_700_000_000)
    private static let differentContents = Data("edited contents".utf8)
    private static let differentChecksum = "SHA256:9369c08d1eda93053bb7eb7762af624349d64dd00a876230f5c524b7925b9281"
    private static let replacementContents = Data("edited contents v2".utf8)
    private static let replacementChecksum = "SHA256:d37a589c1b8e2237e61d8e1adf913933f4abec870df45f092fa8007d0fb738b2"
    private static let editedRetryChunkSizes: [Int?] = [nil, 4]

    var rootItem: MockRemoteItem!
    static let dbManager = try! FilesDatabaseManager(account: account, databaseDirectory: makeDatabaseDirectory(), fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"), log: FileProviderLogMock())

    override func setUp() {
        super.setUp()
        setUpDatabase(Self.dbManager)
        rootItem = MockRemoteItem.rootItem(account: Self.account)
    }

    override func tearDown() {
        rootItem.children = []
        super.tearDown()
    }

    private func assertCreatingFilePreservesRemoteCollision(
        chunkSize: Int?,
        cachedItemIdentifier: String? = "existing-id",
        remoteLookupError: NKError? = nil
    ) async throws {
        let existingContents = Data("Remote version".utf8)
        let existingItem = MockRemoteItem(
            identifier: "existing-id",
            name: "document.txt",
            remotePath: Self.account.davFilesUrl + "/document.txt",
            data: existingContents,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        existingItem.parent = rootItem
        rootItem.children = [existingItem]
        let activeChunkUploadId = "active-chunk-upload"
        let hasActiveUpload = cachedItemIdentifier == existingItem.identifier
        if let cachedItemIdentifier {
            var existingMetadata = SendableItemMetadata(
                ocId: cachedItemIdentifier,
                fileName: existingItem.name,
                account: Self.account
            )
            existingMetadata.classFile = NKTypeClassFile.document.rawValue
            if hasActiveUpload {
                existingMetadata.status = Status.uploading.rawValue
                existingMetadata.chunkUploadId = activeChunkUploadId
            }
            Self.dbManager.addItemMetadata(existingMetadata)
        }
        let cachedItem = Self.dbManager.itemMetadata(
            account: Self.account.ncKitAccount,
            locatedAtRemoteUrl: existingItem.remotePath
        )
        XCTAssertEqual(cachedItem?.ocId, cachedItemIdentifier)

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.enumerateErrorBySuffix[existingItem.name] = remoteLookupError
        var templateMetadata = SendableItemMetadata(
            ocId: "new-local-id", fileName: existingItem.name, account: Self.account
        )
        templateMetadata.classFile = NKTypeClassFile.document.rawValue
        let template = Item(
            metadata: templateMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let localContents = Data("Different local version".utf8)
        let localURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try localContents.write(to: localURL)
        defer { try? FileManager.default.removeItem(at: localURL) }

        let (createdItem, error) = await Item.create(
            basedOn: template,
            contents: localURL,
            account: Self.account,
            remoteInterface: remoteInterface,
            forcedChunkSize: chunkSize,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        XCTAssertNil(createdItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .filenameCollision)
        let collidingItem = (error as NSError?)?.userInfo[NSFileProviderErrorItemKey] as? NSFileProviderItem
        let storedItem = Self.dbManager.itemMetadata(ocId: existingItem.identifier)
        if remoteLookupError == nil {
            XCTAssertEqual(collidingItem?.itemIdentifier.rawValue, existingItem.identifier)
            XCTAssertEqual(collidingItem?.parentItemIdentifier, .rootContainer)
            XCTAssertEqual(collidingItem?.filename, existingItem.name)
        } else {
            XCTAssertNil(collidingItem)
        }
        if hasActiveUpload {
            XCTAssertEqual(storedItem?.status, Status.uploading.rawValue)
            XCTAssertEqual(storedItem?.chunkUploadId, activeChunkUploadId)
        } else {
            XCTAssertNil(storedItem)
        }
        let cachedItemAfterCollision = Self.dbManager.itemMetadata(
            account: Self.account.ncKitAccount,
            locatedAtRemoteUrl: existingItem.remotePath
        )
        XCTAssertEqual(cachedItemAfterCollision?.ocId, cachedItemIdentifier)
        XCTAssertEqual(existingItem.data, existingContents)
        XCTAssertEqual(rootItem.children.count, 1)
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: "new-local-id"))
        if chunkSize == nil {
            XCTAssertEqual(remoteInterface.lastUploadIfNoneMatchHeader, "*")
        } else {
            XCTAssertEqual(remoteInterface.chunkUploadOperationCount, 0)
        }

        if cachedItemIdentifier == nil, remoteLookupError == nil {
            let enumerator = try Enumerator(
                enumeratedItemIdentifier: .rootContainer,
                account: Self.account,
                remoteInterface: remoteInterface,
                dbManager: Self.dbManager,
                log: FileProviderLogMock()
            )
            let observer = MockChangeObserver(enumerator: enumerator)
            try await observer.enumerateChanges()

            XCTAssertTrue(observer.changedItems.contains { $0.itemIdentifier.rawValue == existingItem.identifier })
            XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: existingItem.identifier))
        }
    }

    func testCreateFolder() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        var folderItemMetadata = SendableItemMetadata(
            ocId: "folder-id", fileName: "folder", account: Self.account
        )
        folderItemMetadata.directory = true
        folderItemMetadata.classFile = NKTypeClassFile.directory.rawValue
        folderItemMetadata.serverUrl = Self.account.davFilesUrl

        let folderItemTemplate = Item(
            metadata: folderItemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let (createdItemMaybe, error) = await Item.create(
            basedOn: folderItemTemplate,
            contents: nil,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        let createdItem = try XCTUnwrap(createdItemMaybe)

        XCTAssertNil(error)
        XCTAssertNotNil(createdItem)
        XCTAssertEqual(createdItem.metadata.fileName, folderItemMetadata.fileName)
        XCTAssertEqual(createdItem.metadata.directory, true)

        XCTAssertNotNil(rootItem.children.first { $0.name == folderItemMetadata.name })
        XCTAssertNotNil(
            rootItem.children.first { $0.identifier == createdItem.itemIdentifier.rawValue }
        )
        let remoteItem = rootItem.children.first { $0.name == folderItemMetadata.name }
        XCTAssertTrue(remoteItem?.directory ?? false)

        let dbItem = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: createdItem.itemIdentifier.rawValue)
        )
        XCTAssertEqual(dbItem.fileName, folderItemMetadata.fileName)
        XCTAssertEqual(dbItem.fileNameView, folderItemMetadata.fileNameView)
        XCTAssertEqual(dbItem.directory, folderItemMetadata.directory)
        XCTAssertEqual(dbItem.serverUrl, folderItemMetadata.serverUrl)
        XCTAssertEqual(dbItem.ocId, createdItem.itemIdentifier.rawValue)
        XCTAssertTrue(dbItem.downloaded)
        XCTAssertTrue(dbItem.uploaded)
        XCTAssertTrue(createdItem.isDownloaded)
        XCTAssertTrue(createdItem.isUploaded)
    }

    private func createFolderWhereServerHasItem(directory: Bool) async -> (remoteItem: MockRemoteItem, createdItem: Item?, error: Error?) {
        let remoteItem = MockRemoteItem(
            identifier: "existing-id",
            name: "folder",
            remotePath: Self.account.davFilesUrl + "/folder",
            directory: directory,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        remoteItem.parent = rootItem
        rootItem.children = [remoteItem]
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        var templateMetadata = SendableItemMetadata(ocId: "new-local-id", fileName: remoteItem.name, account: Self.account)
        templateMetadata.directory = true
        templateMetadata.classFile = NKTypeClassFile.directory.rawValue
        let template = Item(
            metadata: templateMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let (createdItem, error) = await Item.create(
            basedOn: template,
            contents: nil,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        return (remoteItem, createdItem, error)
    }

    func testCreateFolderAdoptsFolderAlreadyOnServer() async {
        let (remoteFolder, createdItem, error) = await createFolderWhereServerHasItem(directory: true)

        XCTAssertNil(error)
        XCTAssertEqual(createdItem?.itemIdentifier.rawValue, remoteFolder.identifier)
        XCTAssertEqual(rootItem.children.count, 1)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: remoteFolder.identifier)?.directory, true)
    }

    func testCreateFolderReportsCollisionWithFileOnServer() async {
        let (_, createdItem, error) = await createFolderWhereServerHasItem(directory: false)

        XCTAssertNil(createdItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .filenameCollision)
    }

    func testCancellationDuringChunkPreparationDoesNotCreateFile() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let progress = Progress()
        remoteInterface.chunkPreparationHandler = {
            progress.cancel()
            let cancelled = await waitForCancellation()
            XCTAssertTrue(cancelled, "Chunk preparation must receive cancellation")
        }
        let fileUrl = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        try Data(repeating: 1, count: 8).write(to: fileUrl)
        defer { try? FileManager.default.removeItem(at: fileUrl) }
        var metadata = SendableItemMetadata(ocId: UUID().uuidString, fileName: fileUrl.lastPathComponent, account: Self.account)
        metadata.classFile = NKTypeClassFile.document.rawValue
        let template = Item(metadata: metadata, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager)

        let (createdItem, error) = await Item.create(
            basedOn: template,
            contents: fileUrl,
            account: Self.account,
            remoteInterface: remoteInterface,
            forcedChunkSize: 3,
            progress: progress,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        XCTAssertNil(createdItem)
        XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
        XCTAssertTrue(progress.isCancelled)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 0)
        XCTAssertTrue(rootItem.children.isEmpty)
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: metadata.ocId))
    }

    func testCancellationDuringUploadDoesNotCreateFile() async throws {
        for chunkSize in [8, 3] {
            let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
            let progress = Progress()
            let data = Data(repeating: 1, count: 8)
            let isChunked = chunkSize < data.count
            let session = isChunked ? nil : Session(startRequestsImmediately: false)
            let request = session?.upload(Data(), to: "https://example.invalid/resource")
            let urlSession = URLSession(configuration: .ephemeral)
            defer { urlSession.invalidateAndCancel() }
            let (networkTask, networkCompletion) = try observedNetworkTask(
                in: urlSession,
                url: XCTUnwrap(URL(string: "https://example.invalid/resource"))
            )
            remoteInterface.uploadRequest = request
            remoteInterface.uploadTask = networkTask
            remoteInterface.uploadHandler = {
                progress.cancel()
                let cancelled = await waitForCancellation()
                XCTAssertTrue(cancelled, "Cancellation must reach the create operation")
            }
            remoteInterface.chunkUploadCompletedChunkCount = 1
            let chunkDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            remoteInterface.chunkUploadDirectory = chunkDirectory
            defer { try? FileManager.default.removeItem(at: chunkDirectory) }
            let fileUrl = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
            try data.write(to: fileUrl)
            defer { try? FileManager.default.removeItem(at: fileUrl) }
            var metadata = SendableItemMetadata(ocId: UUID().uuidString, fileName: fileUrl.lastPathComponent, account: Self.account)
            metadata.classFile = NKTypeClassFile.document.rawValue
            let template = Item(metadata: metadata, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager)

            let (createdItem, error) = await Item.create(
                basedOn: template,
                contents: fileUrl,
                account: Self.account,
                remoteInterface: remoteInterface,
                forcedChunkSize: chunkSize,
                progress: progress,
                dbManager: Self.dbManager,
                log: FileProviderLogMock()
            )

            XCTAssertNil(createdItem)
            XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
            let cancellationCode = try await nextTestValue(from: networkCompletion)
            XCTAssertEqual(cancellationCode, NSURLErrorCancelled)
            if !isChunked {
                XCTAssertTrue(try XCTUnwrap(request).isCancelled)
            }
            XCTAssertEqual(remoteInterface.uploadOperationCount, 1)
            XCTAssertTrue(rootItem.children.isEmpty)
            XCTAssertNil(Self.dbManager.itemMetadata(ocId: metadata.ocId))
            let uploadIds = try XCTUnwrap(Self.dbManager.remoteChunkStoreFolderNames())
                .filter { $0.hasPrefix(chunkUploadIdentifierPrefix(forItemWithIdentifier: metadata.ocId)) }
            let remainingChunks = try Set(uploadIds).flatMap { uploadId in
                try XCTUnwrap(Self.dbManager.remoteFileChunks(uploadId: uploadId))
            }
            XCTAssertEqual(remainingChunks.map(\.fileName).sorted(), isChunked ? ["2", "3"] : [])
            for chunk in remainingChunks {
                XCTAssertTrue(FileManager.default.fileExists(atPath: chunkDirectory.appendingPathComponent(chunk.fileName).path))
            }
        }
    }

    func testCancellationDuringSuccessfulChunkAssemblyPersistsCreatedItem() async throws {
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
        let contents = Data(repeating: 1, count: 8)
        let contentsURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        try contents.write(to: contentsURL)
        defer { try? FileManager.default.removeItem(at: contentsURL) }
        var metadata = SendableItemMetadata(ocId: UUID().uuidString, fileName: contentsURL.lastPathComponent, account: Self.account)
        metadata.classFile = NKTypeClassFile.document.rawValue
        let template = Item(metadata: metadata, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager)

        let (createdItem, error) = await Item.create(
            basedOn: template,
            contents: contentsURL,
            account: Self.account,
            remoteInterface: remoteInterface,
            forcedChunkSize: 3,
            progress: progress,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        XCTAssertTrue(progress.isCancelled)
        XCTAssertNil(error)
        let item = try XCTUnwrap(createdItem)
        let remote = try XCTUnwrap(rootItem.children.first)
        let stored = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: remote.identifier))
        XCTAssertEqual(item.itemIdentifier.rawValue, remote.identifier)
        XCTAssertEqual(stored.etag, remote.versionIdentifier)
        XCTAssertEqual(stored.size, Int64(contents.count))
        XCTAssertTrue(stored.uploaded)
        XCTAssertTrue(stored.downloaded)
        XCTAssertEqual(stored.status, Status.normal.rawValue)
        XCTAssertNil(stored.sessionError)
        XCTAssertEqual(remote.data, contents)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: chunksDirectory.path))
        XCTAssertTrue(try XCTUnwrap(Self.dbManager.remoteChunkStoreFolderNames()).isEmpty)
    }

    func testCreateFile() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        var fileItemMetadata = SendableItemMetadata(
            ocId: "file-id", fileName: "file", account: Self.account
        )
        fileItemMetadata.classFile = NKTypeClassFile.document.rawValue

        let tempUrl = FileManager.default.temporaryDirectory.appendingPathComponent("file")
        try Data("Hello world".utf8).write(to: tempUrl)

        let fileItemTemplate = Item(
            metadata: fileItemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let (createdItemMaybe, error) = await Item.create(
            basedOn: fileItemTemplate,
            contents: tempUrl,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        let createdItem = try XCTUnwrap(createdItemMaybe)

        XCTAssertNil(error)
        XCTAssertNotNil(createdItem)
        XCTAssertEqual(createdItem.metadata.fileName, fileItemMetadata.fileName)
        XCTAssertEqual(createdItem.metadata.directory, fileItemMetadata.directory)

        let remoteItem = try XCTUnwrap(
            rootItem.children.first { $0.identifier == createdItem.itemIdentifier.rawValue }
        )
        XCTAssertEqual(remoteItem.name, fileItemMetadata.fileName)
        XCTAssertEqual(remoteItem.directory, fileItemMetadata.directory)
        XCTAssertEqual(remoteInterface.lastUploadIfNoneMatchHeader, "*")

        let dbItem = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: createdItem.itemIdentifier.rawValue)
        )
        XCTAssertEqual(dbItem.fileName, fileItemMetadata.fileName)
        XCTAssertEqual(dbItem.fileNameView, fileItemMetadata.fileNameView)
        XCTAssertEqual(dbItem.directory, fileItemMetadata.directory)
        XCTAssertEqual(dbItem.serverUrl, fileItemMetadata.serverUrl)
        XCTAssertEqual(dbItem.ocId, createdItem.itemIdentifier.rawValue)
        XCTAssertTrue(dbItem.downloaded)
        XCTAssertTrue(dbItem.uploaded)
        XCTAssertTrue(createdItem.isDownloaded)
        XCTAssertTrue(createdItem.isUploaded)
    }

    func testCreateFileDoesNotOverwriteExistingRemoteFile() async throws {
        try await assertCreatingFilePreservesRemoteCollision(chunkSize: nil)
    }

    func testCreateChunkedFileDoesNotOverwriteExistingRemoteFile() async throws {
        try await assertCreatingFilePreservesRemoteCollision(chunkSize: 2)
    }

    func testCreateReportsRemoteOnlyCollisionAndLeavesDiscoveryToEnumeration() async throws {
        try await assertCreatingFilePreservesRemoteCollision(
            chunkSize: nil,
            cachedItemIdentifier: nil
        )
    }

    func testCreateReportsCurrentRemoteItemWhenCachedItemHasSameName() async throws {
        try await assertCreatingFilePreservesRemoteCollision(
            chunkSize: nil,
            cachedItemIdentifier: "old-id"
        )
    }

    func testCreateKeepsFilenameCollisionWhenRemoteLookupFails() async throws {
        try await assertCreatingFilePreservesRemoteCollision(
            chunkSize: nil,
            cachedItemIdentifier: "old-id",
            remoteLookupError: NKError(statusCode: 404, fallbackDescription: "File not found")
        )
    }

    private func assertCreateChecksumRecovery(
        remoteChecksum: String?,
        remoteContents: Data = ItemCreateTests.attemptedContents,
        remoteModificationDate: Date = ItemCreateTests.uploadedModificationDate,
        remoteListsModificationDate: Bool = true,
        modificationDate: Date? = ItemCreateTests.uploadedModificationDate.addingTimeInterval(0.5),
        firstFailure: (remoteError: NKError, fileProviderCode: NSFileProviderError.Code)? = (
            NKError(error: URLError(.networkConnectionLost)),
            .serverUnreachable
        ),
        forcedChunkSize: Int? = nil,
        failsBeforeAssembly: Bool = false,
        retryOnceWhileOffline: Bool = false,
        retryOnceWhileDestinationIsUnavailable: Bool = false,
        destinationInitiallyAbsent: Bool = false,
        shouldRecover: Bool = false
    ) async throws {
        let account = Self.account
        let name = "lost-response.txt"
        let remotePath = account.davFilesUrl + "/" + name
        let committedIdentifier = "committed-id"
        let remoteInterface = MockRemoteInterface(account: account, rootItem: rootItem)
        remoteInterface.targetChecksumsByPath[remotePath] = remoteChecksum
        if !remoteListsModificationDate {
            remoteInterface.targetPathsWithoutModificationDate.insert(remotePath)
        }
        var templateMetadata = SendableItemMetadata(ocId: "stable-template-id", fileName: name, account: account)
        templateMetadata.classFile = NKTypeClassFile.document.rawValue
        if let modificationDate {
            templateMetadata.date = modificationDate
        }
        let contents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Self.attemptedContents.write(to: contents)
        defer { try? FileManager.default.removeItem(at: contents) }

        let databaseDirectory = makeDatabaseDirectory()
        defer { try? FileManager.default.removeItem(at: databaseDirectory) }
        let suiteName = "ItemCreateTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let domainIdentifier = NSFileProviderDomainIdentifier(suiteName)
        let log = FileProviderLogMock()

        func openDatabase() throws -> FilesDatabaseManager {
            try FilesDatabaseManager(
                account: account,
                databaseDirectory: databaseDirectory,
                fileProviderDomainIdentifier: domainIdentifier,
                log: log,
                defaults: defaults
            )
        }

        func create(using dbManager: FilesDatabaseManager) async -> (Item?, Error?) {
            let template: NSFileProviderItem = if modificationDate == nil {
                MockFileProviderItem(
                    identifier: NSFileProviderItemIdentifier(templateMetadata.ocId),
                    filename: name,
                    isUploaded: false
                )
            } else {
                Item(
                    metadata: templateMetadata,
                    parentItemIdentifier: .rootContainer,
                    account: account,
                    remoteInterface: remoteInterface,
                    dbManager: dbManager
                )
            }
            return await Item.create(
                basedOn: template,
                contents: contents,
                account: account,
                remoteInterface: remoteInterface,
                forcedChunkSize: forcedChunkSize,
                progress: Progress(),
                dbManager: dbManager,
                log: log
            )
        }

        let installRemoteFile: @Sendable () -> Void = { [weak remoteInterface] in
            guard let rootItem = remoteInterface?.rootItem else { return }
            let committed = MockRemoteItem(
                identifier: committedIdentifier,
                name: name,
                remotePath: remotePath,
                modificationDate: remoteModificationDate,
                data: remoteContents,
                account: account.ncKitAccount,
                username: account.username,
                userId: account.id,
                serverUrl: account.serverUrl
            )
            committed.parent = rootItem
            rootItem.children = [committed]
        }

        let committedBeforeReply = firstFailure?.fileProviderCode == .serverUnreachable && !failsBeforeAssembly
        let collidedOnAssembly = firstFailure?.fileProviderCode == .filenameCollision
        if let firstFailure {
            let dbManager = try openDatabase()
            if committedBeforeReply {
                remoteInterface.uploadHandler = { installRemoteFile() }
            }
            if collidedOnAssembly {
                // The new file appears after the chunked create's preflight.
                remoteInterface.chunkPreparationHandler = { installRemoteFile() }
            } else if failsBeforeAssembly {
                remoteInterface.chunkTransferError = firstFailure.remoteError
            } else {
                remoteInterface.uploadError = firstFailure.remoteError
            }
            let (item, error) = await create(using: dbManager)

            XCTAssertNil(item)
            XCTAssertEqual((error as? NSFileProviderError)?.code, firstFailure.fileProviderCode)
            if forcedChunkSize != nil {
                XCTAssertEqual(remoteInterface.chunkUploadOperationCount, 1)
                XCTAssertNil(remoteInterface.lastChunkUploadChecksumHeader)
                XCTAssertEqual(remoteInterface.lastChunkAssemblyChecksum, failsBeforeAssembly ? nil : Self.attemptedChecksum)
            } else {
                XCTAssertEqual(remoteInterface.lastUploadChecksumHeader, Self.attemptedChecksum)
            }
            let pendingCreate = dbManager.pendingCreateUpload(itemIdentifier: templateMetadata.ocId)
            XCTAssertEqual(pendingCreate?.checksum, committedBeforeReply ? Self.attemptedChecksum : nil)
            XCTAssertNil(dbManager.itemMetadata(ocId: committedIdentifier))
            XCTAssertEqual(rootItem.children.first?.data, committedBeforeReply || collidedOnAssembly ? remoteContents : nil)
            remoteInterface.uploadHandler = nil
            remoteInterface.uploadError = nil
            remoteInterface.chunkPreparationHandler = nil
            remoteInterface.chunkTransferError = nil
        }
        if rootItem.children.isEmpty {
            installRemoteFile()
        }
        if retryOnceWhileOffline {
            let dbManager = try openDatabase()
            try await dbManager.writer.write { [itemIdentifier = templateMetadata.ocId] db in
                try db.execute(
                    sql: "UPDATE pendingCreateUpload SET startedAt = 1 WHERE itemIdentifier = ?",
                    arguments: [itemIdentifier]
                )
            }
            let offline = NKError(error: URLError(.notConnectedToInternet))
            remoteInterface.enumerateErrorBySuffix[name] = offline
            remoteInterface.uploadError = offline
            let (item, error) = await create(using: dbManager)

            XCTAssertNil(item)
            XCTAssertEqual((error as? NSFileProviderError)?.code, .serverUnreachable)
            XCTAssertEqual(dbManager.pendingCreateUpload(itemIdentifier: templateMetadata.ocId)?.checksum, Self.attemptedChecksum)
            XCTAssertNil(dbManager.itemMetadata(ocId: committedIdentifier))
            remoteInterface.enumerateErrorBySuffix.removeValue(forKey: name)
            remoteInterface.uploadError = nil
        }
        if retryOnceWhileDestinationIsUnavailable {
            let dbManager = try openDatabase()
            remoteInterface.enumerateErrorBySuffix[name] = NKError(statusCode: 503, fallbackDescription: "Destination lookup failed")
            var failedDestinationLookups = 0
            remoteInterface.enumerateCallHandler = { path, depth, _, _, _, _, _, _ in
                if path == remotePath, depth == .target {
                    failedDestinationLookups += 1
                }
            }
            let (item, error) = await create(using: dbManager)

            XCTAssertNil(item)
            XCTAssertEqual((error as? NSFileProviderError)?.code, .serverUnreachable)
            XCTAssertEqual(failedDestinationLookups, 1)
            XCTAssertEqual(dbManager.pendingCreateUpload(itemIdentifier: templateMetadata.ocId)?.checksum, Self.attemptedChecksum)
            XCTAssertNil(dbManager.itemMetadata(ocId: committedIdentifier))
            remoteInterface.enumerateErrorBySuffix.removeValue(forKey: name)
            remoteInterface.enumerateCallHandler = nil
        }
        if shouldRecover, !destinationInitiallyAbsent {
            rootItem.quotaAvailableBytes = 0
        }

        var retryTargetReads = 0
        remoteInterface.enumerateCallHandler = { [weak remoteInterface] path, depth, _, _, _, _, _, _ in
            guard path == remotePath, depth == .target else { return }
            retryTargetReads += 1
            if destinationInitiallyAbsent {
                remoteInterface?.enumerateErrorBySuffix[name] = retryTargetReads == 1
                    ? NKError(statusCode: 404, fallbackDescription: "Not Found")
                    : nil
            }
        }
        let dbManager = try openDatabase()
        let (item, error) = await create(using: dbManager)

        let remoteItem = try XCTUnwrap(rootItem.children.first)
        XCTAssertEqual(remoteInterface.downloadOperationCount, 0)
        XCTAssertEqual(rootItem.children.count, 1)
        XCTAssertEqual(remoteItem.data, remoteContents)
        XCTAssertNil(dbManager.itemMetadata(ocId: templateMetadata.ocId))
        XCTAssertEqual(
            dbManager.pendingCreateUpload(itemIdentifier: templateMetadata.ocId)?.checksum,
            committedBeforeReply && !shouldRecover ? Self.attemptedChecksum : nil
        )
        if committedBeforeReply {
            XCTAssertEqual(retryTargetReads, destinationInitiallyAbsent ? 2 : 1)
            if forcedChunkSize == nil {
                XCTAssertEqual(remoteInterface.uploadOperationCount, destinationInitiallyAbsent ? 2 : 1)
            }
        }
        if forcedChunkSize != nil {
            let skippedChunkUpload = collidedOnAssembly || (committedBeforeReply && !destinationInitiallyAbsent)
            XCTAssertEqual(remoteInterface.chunkUploadOperationCount, skippedChunkUpload ? 1 : 2)
        }
        if shouldRecover {
            XCTAssertNil(error)
            XCTAssertEqual(item?.itemIdentifier.rawValue, committedIdentifier)
            XCTAssertEqual(item?.metadata.etag, remoteItem.versionIdentifier)
            XCTAssertEqual(dbManager.itemMetadata(ocId: committedIdentifier)?.uploaded, true)
        } else {
            XCTAssertNil(item)
            XCTAssertEqual((error as? NSFileProviderError)?.code, .filenameCollision)
            let occupant = (error as NSError?)?.userInfo[NSFileProviderErrorItemKey] as? NSFileProviderItem
            XCTAssertEqual(occupant?.itemIdentifier.rawValue, committedIdentifier)
            XCTAssertNil(dbManager.itemMetadata(ocId: committedIdentifier))
        }
    }

    func testCreateRecoversMatchingChecksumAfterLostResponse() async throws {
        try await assertCreateChecksumRecovery(
            remoteChecksum: Self.attemptedChecksum,
            shouldRecover: true
        )
    }

    func testCreateRecoversMatchingChecksumAfterAnOfflineRetryPastTheOldCutoff() async throws {
        try await assertCreateChecksumRecovery(
            remoteChecksum: Self.attemptedChecksum,
            retryOnceWhileOffline: true,
            shouldRecover: true
        )
    }

    func testCreateRecoversMatchingChecksumAfterProxyErrors() async throws {
        for status in [520, 524] {
            rootItem.children = []
            rootItem.quotaAvailableBytes = -1
            try await assertCreateChecksumRecovery(
                remoteChecksum: Self.attemptedChecksum,
                firstFailure: (
                    NKError(statusCode: status, fallbackDescription: "Lost origin reply"),
                    .serverUnreachable
                ),
                shouldRecover: true
            )
        }
    }

    func testCreateRecoversMatchingChecksumWhenDestinationAppearsDuringRetry() async throws {
        try await assertCreateChecksumRecovery(
            remoteChecksum: Self.attemptedChecksum,
            destinationInitiallyAbsent: true,
            shouldRecover: true
        )
    }

    func testCreateRetriesWhenRecoveryLookupFails() async throws {
        try await assertCreateChecksumRecovery(
            remoteChecksum: Self.attemptedChecksum,
            retryOnceWhileDestinationIsUnavailable: true,
            shouldRecover: true
        )
    }

    func testChunkedCreateRetriesWhenRecoveryLookupFails() async throws {
        try await assertCreateChecksumRecovery(
            remoteChecksum: Self.attemptedChecksum,
            forcedChunkSize: 4,
            retryOnceWhileDestinationIsUnavailable: true,
            shouldRecover: true
        )
    }

    func testCreateKeepsCollisionWhenPostPreconditionLookupHasDifferentChecksum() async throws {
        try await assertCreateChecksumRecovery(
            remoteChecksum: Self.differentChecksum,
            remoteContents: Self.differentContents,
            destinationInitiallyAbsent: true
        )
    }

    func testCreateKeepsCollisionAfterLostResponseWhenRemoteChecksumDiffers() async throws {
        try await assertCreateChecksumRecovery(
            remoteChecksum: Self.differentChecksum,
            remoteContents: Self.differentContents
        )
    }

    func testCreateRecoversMatchingSizeAndMtimeWhenRemoteChecksumIsMissing() async throws {
        try await assertCreateChecksumRecovery(
            remoteChecksum: nil,
            shouldRecover: true
        )
    }

    func testCreateKeepsCollisionForMatchingSizeAndMtimeWithNoPriorAttempt() async throws {
        try await assertCreateChecksumRecovery(
            remoteChecksum: nil,
            firstFailure: nil
        )
    }

    private enum EditedCreateRetryResult {
        case updated
        case missingChecksum
        case differentChecksum
        case destinationChanged
        case replyLost
        case writeNotApplied
    }

    private func assertEditedCreateRetry(chunkSize: Int?, result: EditedCreateRetryResult) async throws {
        let account = Self.account
        let dbManager = Self.dbManager
        setUpDatabase(dbManager)
        let filename = "edited-retry.txt"
        let destination = account.davFilesUrl + "/" + filename
        let previousEtag = "earlier-etag"
        let remoteContents = result == .differentChecksum ? Self.differentContents : Self.attemptedContents
        let file = MockRemoteItem(
            identifier: "earlier-upload-id",
            versionIdentifier: previousEtag,
            name: filename,
            remotePath: destination,
            modificationDate: Self.uploadedModificationDate,
            data: remoteContents,
            account: account.ncKitAccount,
            username: account.username,
            userId: account.id,
            serverUrl: account.serverUrl
        )
        file.parent = rootItem
        rootItem.children = [file]

        let remoteInterface = MockRemoteInterface(account: account, rootItem: rootItem)
        remoteInterface.targetChecksumsByPath[destination] = switch result {
            case .updated, .destinationChanged, .replyLost, .writeNotApplied: Self.attemptedChecksum
            case .missingChecksum: nil
            case .differentChecksum: Self.differentChecksum
        }
        if result == .destinationChanged {
            remoteInterface.uploadHandler = { [weak remoteInterface] in
                guard let remoteInterface, let destinationItem = remoteInterface.rootItem?.children.first else { return }
                destinationItem.data = Self.differentContents
                destinationItem.versionIdentifier = "newer-etag"
                remoteInterface.targetChecksumsByPath[destination] = Self.differentChecksum
            }
        }
        if result == .replyLost {
            remoteInterface.uploadReplyError = NKError(error: URLError(.networkConnectionLost))
        } else if result == .writeNotApplied {
            remoteInterface.uploadError = NKError(error: URLError(.networkConnectionLost))
        }

        let updatedContents = result == .missingChecksum ? Self.differentContents : Self.replacementContents
        let localURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try updatedContents.write(to: localURL)
        defer { try? FileManager.default.removeItem(at: localURL) }
        var metadata = SendableItemMetadata(ocId: "local-create-id", fileName: filename, account: account)
        metadata.classFile = NKTypeClassFile.document.rawValue
        metadata.date = Self.uploadedModificationDate
        XCTAssertTrue(dbManager.recordPendingCreateUpload(.init(
            account: account.ncKitAccount,
            itemIdentifier: metadata.ocId,
            remotePath: destination,
            checksum: Self.attemptedChecksum
        )))
        let template = Item(
            metadata: metadata,
            parentItemIdentifier: .rootContainer,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager
        )
        func create() async -> (Item?, Error?) {
            await Item.create(
                basedOn: template,
                contents: localURL,
                account: account,
                remoteInterface: remoteInterface,
                forcedChunkSize: chunkSize,
                progress: Progress(),
                dbManager: dbManager,
                log: FileProviderLogMock()
            )
        }

        if result == .replyLost || result == .writeNotApplied {
            let (created, error) = await create()

            XCTAssertNil(created)
            XCTAssertEqual((error as? NSFileProviderError)?.code, .serverUnreachable)
            XCTAssertEqual(file.data, result == .replyLost ? updatedContents : remoteContents)
            let pendingReplacement = dbManager.pendingCreateUpload(itemIdentifier: metadata.ocId)
            XCTAssertEqual(pendingReplacement?.checksum, Self.replacementChecksum)
            XCTAssertEqual(pendingReplacement?.baseOcId, file.identifier)
            XCTAssertEqual(pendingReplacement?.baseEtag, previousEtag)
            XCTAssertNil(dbManager.itemMetadata(ocId: file.identifier))

            remoteInterface.uploadReplyError = nil
            remoteInterface.uploadError = nil
            if result == .replyLost {
                file.versionIdentifier = "replacement-etag"
                remoteInterface.targetChecksumsByPath[destination] = Self.replacementChecksum
            } else {
                remoteInterface.targetChecksumsByPath[destination] = nil
            }
        }

        let (created, error) = await create()

        XCTAssertEqual(rootItem.children.map(\.identifier), [file.identifier])
        XCTAssertEqual(remoteInterface.downloadOperationCount, 0)
        switch result {
            case .updated, .replyLost, .writeNotApplied:
                XCTAssertNil(error)
                XCTAssertEqual(created?.itemIdentifier.rawValue, file.identifier)
                XCTAssertEqual(created?.metadata.etag, file.versionIdentifier)
                XCTAssertEqual(file.data, updatedContents)
                XCTAssertEqual(dbManager.itemMetadata(ocId: file.identifier)?.size, Int64(updatedContents.count))
                XCTAssertNil(dbManager.pendingCreateUpload(itemIdentifier: metadata.ocId))
                if chunkSize == nil {
                    XCTAssertEqual(remoteInterface.lastUploadIfMatchHeader, "\"\(previousEtag)\"")
                    XCTAssertNil(remoteInterface.lastUploadIfNoneMatchHeader)
                    XCTAssertEqual(remoteInterface.lastUploadChecksumHeader, Self.replacementChecksum)
                } else {
                    XCTAssertEqual(remoteInterface.chunkUploadOperationCount, result == .writeNotApplied ? 2 : 1)
                    XCTAssertEqual(remoteInterface.lastChunkedUploadOverwrite, true)
                    XCTAssertEqual(remoteInterface.lastChunkedUploadDestinationEtag, previousEtag)
                    XCTAssertEqual(remoteInterface.lastChunkAssemblyChecksum, Self.replacementChecksum)
                }
                XCTAssertEqual(remoteInterface.uploadOperationCount, result == .writeNotApplied ? 2 : 1)
            case .missingChecksum, .differentChecksum:
                XCTAssertNil(created)
                XCTAssertEqual((error as? NSFileProviderError)?.code, .filenameCollision)
                XCTAssertEqual(file.data, remoteContents)
                XCTAssertEqual(remoteInterface.uploadOperationCount, 0)
                XCTAssertEqual(remoteInterface.chunkUploadOperationCount, 0)
            case .destinationChanged:
                XCTAssertNil(created)
                XCTAssertEqual((error as? NSFileProviderError)?.code, .filenameCollision)
                XCTAssertEqual(file.data, Self.differentContents)
                XCTAssertEqual(file.versionIdentifier, "newer-etag")
                XCTAssertNil(dbManager.itemMetadata(ocId: file.identifier))
                XCTAssertEqual(dbManager.pendingCreateUpload(itemIdentifier: metadata.ocId)?.checksum, Self.attemptedChecksum)
                XCTAssertEqual(remoteInterface.uploadOperationCount, 1)
        }
    }

    func testCreateUpdatesEarlierUploadAfterLocalEdit() async throws {
        for chunkSize in Self.editedRetryChunkSizes {
            try await assertEditedCreateRetry(chunkSize: chunkSize, result: .updated)
        }
    }

    func testCreateDoesNotUpdateEarlierUploadWithoutMatchingRemoteChecksum() async throws {
        for chunkSize in Self.editedRetryChunkSizes {
            try await assertEditedCreateRetry(chunkSize: chunkSize, result: .missingChecksum)
            try await assertEditedCreateRetry(chunkSize: chunkSize, result: .differentChecksum)
        }
    }

    func testCreateKeepsNewerDestinationAfterEarlierUploadIsRecognized() async throws {
        for chunkSize in Self.editedRetryChunkSizes {
            try await assertEditedCreateRetry(chunkSize: chunkSize, result: .destinationChanged)
        }
    }

    func testCreateRecoversUpdatedContentsAfterReplacementReplyIsLost() async throws {
        for chunkSize in Self.editedRetryChunkSizes {
            try await assertEditedCreateRetry(chunkSize: chunkSize, result: .replyLost)
        }
    }

    func testCreateRetriesReplacementWhenTheOriginalServerVersionRemains() async throws {
        for chunkSize in Self.editedRetryChunkSizes {
            try await assertEditedCreateRetry(chunkSize: chunkSize, result: .writeNotApplied)
        }
    }

    func testConcurrentCreateForSameItemReturnsRetryableError() async throws {
        let account = Self.account
        let dbManager = Self.dbManager
        let remoteInterface = MockRemoteInterface(account: account, rootItem: rootItem)
        let (uploadStarted, started) = AsyncStream<Bool>.makeStream()
        let (uploadCanFinish, release) = AsyncStream<Void>.makeStream()
        remoteInterface.uploadHandler = {
            started.yield(true)
            var iterator = uploadCanFinish.makeAsyncIterator()
            _ = await iterator.next()
        }

        let filename = "concurrent-create.txt"
        let localURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Self.attemptedContents.write(to: localURL)
        defer { try? FileManager.default.removeItem(at: localURL) }
        var metadata = SendableItemMetadata(ocId: "same-local-id", fileName: filename, account: account)
        metadata.classFile = NKTypeClassFile.document.rawValue
        let template = Item(
            metadata: metadata,
            parentItemIdentifier: .rootContainer,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager
        )
        let create: @Sendable () async -> (Item?, Error?) = {
            await Item.create(
                basedOn: template,
                contents: localURL,
                account: account,
                remoteInterface: remoteInterface,
                progress: Progress(),
                dbManager: dbManager,
                log: FileProviderLogMock()
            )
        }

        let first = Task { await create() }
        defer {
            release.finish()
            started.finish()
            first.cancel()
        }
        let didStartUpload = try await nextTestValue(from: uploadStarted)
        XCTAssertEqual(didStartUpload, true)

        let second = Task { await create() }
        defer { second.cancel() }
        let (simultaneousItem, simultaneousError) = try await testTaskValue(of: second)
        XCTAssertNil(simultaneousItem)
        XCTAssertEqual((simultaneousError as? NSFileProviderError)?.code, .serverUnreachable)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 1)

        release.finish()
        let (created, error) = try await testTaskValue(of: first)
        XCTAssertNil(error)
        let createdIdentifier = try XCTUnwrap(created?.itemIdentifier.rawValue)
        XCTAssertEqual(rootItem.children.map(\.identifier), [createdIdentifier])
        XCTAssertEqual(dbManager.itemMetadata(ocId: createdIdentifier)?.uploaded, true)
        XCTAssertNil(dbManager.pendingCreateUpload(itemIdentifier: metadata.ocId))
        XCTAssertEqual(remoteInterface.uploadOperationCount, 1)
    }

    func testCreateKeepsCollisionForMatchingChecksumWithNoPriorAttempt() async throws {
        try await assertCreateChecksumRecovery(
            remoteChecksum: Self.attemptedChecksum,
            firstFailure: nil
        )
    }

    func testCreateKeepsCollisionForMatchingChecksumAfterDefiniteRejection() async throws {
        try await assertCreateChecksumRecovery(
            remoteChecksum: Self.attemptedChecksum,
            firstFailure: (
                NKError(statusCode: 507, fallbackDescription: "Insufficient Storage"),
                .insufficientQuota
            )
        )
    }

    func testChunkedCreateRecoversMatchingChecksumAfterLostMoveResponse() async throws {
        try await assertCreateChecksumRecovery(
            remoteChecksum: Self.attemptedChecksum,
            firstFailure: (
                NKError(error: URLError(.timedOut)),
                .serverUnreachable
            ),
            forcedChunkSize: 4,
            shouldRecover: true
        )
    }

    func testChunkedCreateRecoversMatchingSizeAndMtimeWhenRemoteChecksumIsMissing() async throws {
        try await assertCreateChecksumRecovery(
            remoteChecksum: nil,
            remoteContents: Self.differentContents,
            forcedChunkSize: 4,
            shouldRecover: true
        )
    }

    func testChunkedCreateKeepsCollisionForDifferentSizeWhenRemoteChecksumIsMissing() async throws {
        try await assertCreateChecksumRecovery(
            remoteChecksum: nil,
            remoteContents: Self.attemptedContents + Data([0]),
            forcedChunkSize: 4
        )
    }

    func testChunkedCreateKeepsCollisionForDifferentMtimeWhenRemoteChecksumIsMissing() async throws {
        try await assertCreateChecksumRecovery(
            remoteChecksum: nil,
            remoteModificationDate: Self.uploadedModificationDate.addingTimeInterval(1),
            forcedChunkSize: 4
        )
    }

    func testChunkedCreateKeepsCollisionWhenMtimeWasNotSentAndRemoteChecksumIsMissing() async throws {
        try await assertCreateChecksumRecovery(
            remoteChecksum: nil,
            modificationDate: nil,
            forcedChunkSize: 4
        )
    }

    func testChunkedCreateKeepsCollisionWhenRemoteMtimeAndChecksumAreMissing() async throws {
        try await assertCreateChecksumRecovery(
            remoteChecksum: nil,
            remoteListsModificationDate: false,
            forcedChunkSize: 4
        )
    }

    func testChunkedCreateRecoversMatchingChecksumWhenDestinationAppearsDuringRetry() async throws {
        try await assertCreateChecksumRecovery(
            remoteChecksum: Self.attemptedChecksum,
            forcedChunkSize: 4,
            destinationInitiallyAbsent: true,
            shouldRecover: true
        )
    }

    func testChunkedCreateKeepsCollisionAfterChunkTransferFails() async throws {
        try await assertCreateChecksumRecovery(
            remoteChecksum: Self.attemptedChecksum,
            forcedChunkSize: 4,
            failsBeforeAssembly: true
        )
    }

    func testChunkedCreateKeepsCollisionAfterMovePreconditionFails() async throws {
        try await assertCreateChecksumRecovery(
            remoteChecksum: Self.attemptedChecksum,
            firstFailure: (
                NKError(statusCode: 412, fallbackDescription: "Precondition Failed"),
                .filenameCollision
            ),
            forcedChunkSize: 4
        )
    }

    func testChunkedCreateDoesNotReportMissingUploadSessionAsFilenameCollision() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.uploadError = NKError(statusCode: 412, fallbackDescription: "Missing metadata for chunked upload.")

        let itemIdentifier = UUID().uuidString
        var metadata = SendableItemMetadata(
            ocId: itemIdentifier, fileName: "document.txt", account: Self.account
        )
        metadata.classFile = NKTypeClassFile.document.rawValue
        let template = Item(
            metadata: metadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let contents = Data("Contents requiring multiple chunks".utf8)
        let localURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try contents.write(to: localURL)
        let chunkSize = 8
        let log = FileProviderLogMock()
        defer {
            try? FileManager.default.removeItem(at: localURL)
            discardChunkUploads(
                forItemIdentifiers: [itemIdentifier],
                usingRemoteInterface: remoteInterface,
                dbManager: Self.dbManager,
                logger: FileProviderLogger(category: "ItemCreateTests", log: log)
            )
        }

        let (createdItem, error) = await Item.create(
            basedOn: template,
            contents: localURL,
            account: Self.account,
            remoteInterface: remoteInterface,
            forcedChunkSize: chunkSize,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: log
        )

        XCTAssertNil(createdItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
        XCTAssertTrue(rootItem.children.isEmpty)
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: itemIdentifier))
        XCTAssertEqual(remoteInterface.lastChunkedUploadOverwrite, false)
    }

    /// Regression test for the same root cause as
    /// `testModifyFilePreservesLocalContentModificationDateWhenServerTruncates`,
    /// but on the create path: when the server truncates the upload-response
    /// mtime to 1 s precision, the returned `Item.creationDate` and
    /// `Item.contentModificationDate` must reflect the template's sub-second
    /// values rather than the truncated server response.
    func testCreateFilePreservesLocalDatesWhenServerTruncates() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.uploadResponseMtimeTruncation = 1.0

        let preciseCreationDate = Date(timeIntervalSince1970: 1_747_564_300.123456)
        let preciseMtime = Date(timeIntervalSince1970: 1_747_564_337.456789)

        var fileItemMetadata = SendableItemMetadata(
            ocId: "file-precise-dates", fileName: "file-precise-dates", account: Self.account
        )
        fileItemMetadata.classFile = NKTypeClassFile.document.rawValue
        fileItemMetadata.creationDate = preciseCreationDate
        fileItemMetadata.date = preciseMtime

        let tempUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent("file-precise-dates")
        try Data("Hello, precise dates!".utf8).write(to: tempUrl)

        let fileItemTemplate = Item(
            metadata: fileItemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let (createdItemMaybe, error) = await Item.create(
            basedOn: fileItemTemplate,
            contents: tempUrl,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        XCTAssertNil(error)
        let createdItem = try XCTUnwrap(createdItemMaybe)

        XCTAssertEqual(createdItem.creationDate, preciseCreationDate)
        XCTAssertEqual(createdItem.contentModificationDate, preciseMtime)

        let truncatedMtime = Date(
            timeIntervalSince1970: preciseMtime.timeIntervalSince1970.rounded(.down)
        )
        XCTAssertNotEqual(truncatedMtime, preciseMtime)
        XCTAssertNotEqual(createdItem.contentModificationDate, truncatedMtime)

        let dbItem = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: createdItem.itemIdentifier.rawValue)
        )
        XCTAssertEqual(dbItem.creationDate, preciseCreationDate)
        XCTAssertEqual(dbItem.date, preciseMtime)
    }

    /// Defensive coverage for the secondary fallback: if the system passes a
    /// template whose `creationDate` / `contentModificationDate` are nil (an
    /// `NSFileProviderItem` not built from one of our `Item` instances), the
    /// fix must fall through to the server's response date rather than
    /// silently substituting `Date()` (the previous behaviour, which would
    /// anchor the new metadata to the current wall clock for no good reason).
    func testCreateFileFallsBackToServerDateWhenTemplateHasNilDates() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        let template: NSFileProviderItem = MockFileProviderItem(
            identifier: .init("file-nil-dates"),
            filename: "file-nil-dates",
            isUploaded: false
        )
        // MockFileProviderItem doesn't declare creationDate / contentModificationDate, so
        // both flow through the @objc-optional protocol's default-nil. That's exactly the
        // shape this test wants: an item from outside our `Item` type where the system
        // simply didn't furnish those fields.
        XCTAssertNil(template.creationDate ?? nil, "Test setup expects template.creationDate to be nil")
        XCTAssertNil(template.contentModificationDate ?? nil, "Test setup expects template.contentModificationDate to be nil")

        let tempUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent("file-nil-dates")
        try Data("Hello, nil dates!".utf8).write(to: tempUrl)

        let beforeUpload = Date()
        let (createdItemMaybe, error) = await Item.create(
            basedOn: template,
            contents: tempUrl,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let afterUpload = Date()
        XCTAssertNil(error)
        let createdItem = try XCTUnwrap(createdItemMaybe)

        // The mock echoes the (defaulted-to-now) mtime back as the response,
        // so the resulting dates should equal the server-derived value rather
        // than a second invocation of `Date()` taken after the response. We
        // can't pin to an exact value (the mock initialises with `Date()` when
        // the template hands it nil), but it must land within the upload
        // window — and `creationDate` and `contentModificationDate` must agree
        // with each other.
        let creationDate = try XCTUnwrap(createdItem.creationDate)
        let modificationDate = try XCTUnwrap(createdItem.contentModificationDate)
        XCTAssertEqual(creationDate, modificationDate, "Both dates should derive from the same server response value")
        XCTAssertGreaterThanOrEqual(creationDate, beforeUpload)
        XCTAssertLessThanOrEqual(creationDate, afterUpload)
    }

    /// Pre-flight quota gate: when the parent's `quotaAvailableBytes` is below the local
    /// file size, refuse the upload up-front with `.insufficientQuota` and never call
    /// the remote upload endpoint. See nextcloud/desktop#9598.
    func testCreateFileBlockedByInsufficientQuota() async throws {
        rootItem.quotaAvailableBytes = 4 // less than the file we're about to upload
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        var fileItemMetadata = SendableItemMetadata(
            ocId: "file-id", fileName: "file", account: Self.account
        )
        fileItemMetadata.classFile = NKTypeClassFile.document.rawValue

        let tempUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent("quota-blocked-create")
        try Data("Hello world".utf8).write(to: tempUrl) // 11 bytes > 4 bytes available

        let fileItemTemplate = Item(
            metadata: fileItemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let (createdItem, error) = await Item.create(
            basedOn: fileItemTemplate,
            contents: tempUrl,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        XCTAssertNil(createdItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .insufficientQuota)
        // No upload was attempted: the file did not appear under the remote root.
        XCTAssertNil(rootItem.children.first { $0.name == fileItemMetadata.fileName })
    }

    /// When an upload is refused by the pre-flight quota gate, the extension must inform the
    /// main app via XPC so it can surface a per-item activity entry plus a per-folder summary
    /// entry with a "Retry all uploads" button. See nextcloud/desktop#9598.
    func testCreateFileRefusedByQuotaReportsToMainApp() async throws {
        rootItem.quotaAvailableBytes = 4
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        var fileItemMetadata = SendableItemMetadata(
            ocId: "file-id", fileName: "file-quota-report", account: Self.account
        )
        fileItemMetadata.classFile = NKTypeClassFile.document.rawValue

        let tempUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent("quota-report-create")
        try Data("Hello world".utf8).write(to: tempUrl) // 11 bytes > 4 bytes available

        let domainIdentifier = NSFileProviderDomainIdentifier(UUID().uuidString)
        let domain = NSFileProviderDomain(
            identifier: domainIdentifier,
            displayName: "test"
        )
        let proxy = QuotaCapturingAppProxy()

        let fileItemTemplate = Item(
            metadata: fileItemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let (createdItem, error) = await Item.create(
            basedOn: fileItemTemplate,
            contents: tempUrl,
            domain: domain,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            appProxy: proxy,
            log: FileProviderLogMock()
        )

        XCTAssertNil(createdItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .insufficientQuota)

        XCTAssertEqual(proxy.capturedItems.count, 1)
        let itemCapture = try XCTUnwrap(proxy.capturedItems.first)
        XCTAssertEqual(itemCapture.fileName, "file-quota-report")
        XCTAssertEqual(itemCapture.domainIdentifier, domainIdentifier.rawValue)
        XCTAssertEqual(itemCapture.fileBytes, 11)

        XCTAssertEqual(proxy.capturedSummaryDomains, [domainIdentifier.rawValue])
    }

    /// Negative `quotaAvailableBytes` (the default for accounts with no quota set) must
    /// not trigger the new pre-flight gate; the upload proceeds normally.
    func testCreateFileWithUnknownQuotaProceeds() async throws {
        XCTAssertEqual(rootItem.quotaAvailableBytes, -1) // default sentinel
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        var fileItemMetadata = SendableItemMetadata(
            ocId: "file-id", fileName: "file-no-quota", account: Self.account
        )
        fileItemMetadata.classFile = NKTypeClassFile.document.rawValue

        let tempUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent("quota-unknown-create")
        try Data("Hello world".utf8).write(to: tempUrl)

        let fileItemTemplate = Item(
            metadata: fileItemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let (createdItemMaybe, error) = await Item.create(
            basedOn: fileItemTemplate,
            contents: tempUrl,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        XCTAssertNil(error)
        let createdItem = try XCTUnwrap(createdItemMaybe)
        XCTAssertNotNil(rootItem.children.first { $0.identifier == createdItem.itemIdentifier.rawValue })
    }

    func testCreateFileIntoFolder() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        var folderItemMetadata = SendableItemMetadata(
            ocId: "folder-id", fileName: "folder", account: Self.account
        )
        folderItemMetadata.directory = true
        folderItemMetadata.classFile = NKTypeClassFile.directory.rawValue
        folderItemMetadata.serverUrl = Self.account.davFilesUrl

        let folderItemTemplate = Item(
            metadata: folderItemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (createdFolderItemMaybe, folderError) = await Item.create(
            basedOn: folderItemTemplate,
            contents: nil,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        XCTAssertNil(folderError)
        let createdFolderItem = try XCTUnwrap(createdFolderItemMaybe)

        let fileRelativeRemotePath = "/folder"
        var fileItemMetadata = SendableItemMetadata(
            ocId: "file-id", fileName: "file", account: Self.account
        )
        fileItemMetadata.classFile = NKTypeClassFile.document.rawValue
        fileItemMetadata.serverUrl = Self.account.davFilesUrl + fileRelativeRemotePath

        let fileItemTemplate = Item(
            metadata: fileItemMetadata,
            parentItemIdentifier: createdFolderItem.itemIdentifier,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let tempUrl = FileManager.default.temporaryDirectory.appendingPathComponent("file")
        try Data("Hello world".utf8).write(to: tempUrl)

        let (createdFileItemMaybe, fileError) = await Item.create(
            basedOn: fileItemTemplate,
            contents: tempUrl,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let createdFileItem = try XCTUnwrap(createdFileItemMaybe)

        XCTAssertNil(fileError)
        XCTAssertNotNil(createdFileItem)

        let remoteFolderItem = rootItem.children.first { $0.name == "folder" }
        XCTAssertNotNil(remoteFolderItem)
        XCTAssertFalse(remoteFolderItem?.children.isEmpty ?? true)

        let dbItem = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: createdFileItem.itemIdentifier.rawValue)
        )
        XCTAssertEqual(dbItem.fileName, fileItemMetadata.fileName)
        XCTAssertEqual(dbItem.fileNameView, fileItemMetadata.fileNameView)
        XCTAssertEqual(dbItem.directory, fileItemMetadata.directory)
        XCTAssertEqual(dbItem.serverUrl, fileItemMetadata.serverUrl)
        XCTAssertEqual(dbItem.ocId, createdFileItem.itemIdentifier.rawValue)
        XCTAssertTrue(dbItem.downloaded)
        XCTAssertTrue(dbItem.uploaded)

        let parentDbItem = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: createdFolderItem.itemIdentifier.rawValue)
        )
        XCTAssertEqual(parentDbItem.fileName, folderItemMetadata.fileName)
        XCTAssertEqual(parentDbItem.fileNameView, folderItemMetadata.fileNameView)
        XCTAssertEqual(parentDbItem.directory, folderItemMetadata.directory)
        XCTAssertEqual(parentDbItem.serverUrl, folderItemMetadata.serverUrl)
        XCTAssertTrue(parentDbItem.downloaded)
        XCTAssertTrue(parentDbItem.uploaded)
    }

    func testCreateSymbolicLinkReportsLocalExclusionWithoutTouchingRemoteFile() async throws {
        let filename = "tool"
        let folderName = "Scripts"
        let folderID = "scripts-id"
        let existingContents = Data("existing remote file".utf8)
        let existingFile = MockRemoteItem(
            identifier: "remote-tool",
            name: filename,
            remotePath: Self.account.davFilesUrl + "/" + folderName + "/" + filename,
            data: existingContents,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        let folder = MockRemoteItem(
            identifier: folderID,
            name: folderName,
            remotePath: Self.account.davFilesUrl + "/" + folderName,
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        existingFile.parent = folder
        folder.children = [existingFile]
        folder.parent = rootItem
        rootItem.children = [folder]
        var folderMetadata = SendableItemMetadata(ocId: folderID, fileName: folderName, account: Self.account)
        folderMetadata.directory = true
        folderMetadata.serverUrl = Self.account.davFilesUrl
        Self.dbManager.addItemMetadata(folderMetadata)

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let proxy = ExclusionCapturingAppProxy()
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("test"), displayName: "test")
        for (itemID, parentIdentifier, expectedPath) in [
            ("__fp/fs/fileID(100)", NSFileProviderItemIdentifier.rootContainer, "/tool"),
            ("__fp/fs/fileID(101)", NSFileProviderItemIdentifier(folderID), "/Scripts/tool")
        ] {
            var metadata = SendableItemMetadata(ocId: itemID, fileName: filename, account: Self.account)
            metadata.contentType = UTType.symbolicLink.identifier
            let template = Item(
                metadata: metadata,
                parentItemIdentifier: parentIdentifier,
                account: Self.account,
                remoteInterface: remoteInterface,
                dbManager: Self.dbManager
            )

            let (created, error) = await Item.create(
                basedOn: template,
                contents: nil,
                domain: domain,
                account: Self.account,
                remoteInterface: remoteInterface,
                progress: Progress(),
                dbManager: Self.dbManager,
                appProxy: proxy,
                log: FileProviderLogMock()
            )

            XCTAssertNil(created)
            XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
            let report = try XCTUnwrap(proxy.captured.last)
            XCTAssertEqual(report.itemIdentifier, itemID)
            XCTAssertEqual(report.relativePath, expectedPath)
            XCTAssertEqual(report.fileName, filename)
            XCTAssertEqual(report.domainIdentifier, domain.identifier.rawValue)
            XCTAssertEqual(report.reason, ItemExclusionReporter.reasonText(for: .symbolicLink))
            XCTAssertNil(Self.dbManager.itemMetadata(ocId: itemID))
            XCTAssertTrue(Self.dbManager.acknowledgeUntrackedExclusionDeletion(ocId: itemID))
            XCTAssertFalse(Self.dbManager.acknowledgeUntrackedExclusionDeletion(ocId: itemID))
        }

        XCTAssertEqual(proxy.captured.count, 2)
        XCTAssertEqual(rootItem.children.map(\.identifier), [folderID])
        XCTAssertEqual(folder.children.map(\.identifier), [existingFile.identifier])
        XCTAssertEqual(folder.children.first?.data, existingContents)
    }

    func testSymbolicLinkExclusionAndCleanupFinishSyncWithoutError() async {
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("test-symlink-exclusion"), displayName: "Test")
        let log = FileProviderLogMock()
        let fileProvider = FileProviderExtension(domain: domain)
        let proxy = ExclusionCapturingAppProxy()
        fileProvider.ncAccount = Self.account
        fileProvider.dbManager = Self.dbManager
        fileProvider.ignoredFiles = IgnoredFilesMatcher(ignoreList: [], log: log)
        fileProvider.app = proxy

        let itemID = "__fp/fs/fileID(102)"
        var metadata = SendableItemMetadata(ocId: itemID, fileName: "tool", account: Self.account)
        metadata.contentType = UTType.symbolicLink.identifier
        let template = Item(
            metadata: metadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: MockRemoteInterface(account: Self.account, rootItem: rootItem),
            dbManager: Self.dbManager
        )

        let createError: Error? = await withCheckedContinuation { continuation in
            _ = fileProvider.createItem(basedOn: template, fields: [], contents: nil, request: NSFileProviderRequest()) {
                _, _, _, error in
                continuation.resume(returning: error)
            }
        }
        XCTAssertEqual((createError as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertEqual(proxy.reportedSyncStatuses, ["SYNC_STARTED", "SYNC_FINISHED"])
        XCTAssertEqual(proxy.captured.map(\.itemIdentifier), [itemID])

        guard Self.dbManager.isItemExcludedFromSync(ocId: itemID) else {
            XCTFail("The extension must record the exclusion before acknowledging deletion.")
            return
        }
        let deleteError: Error? = await withCheckedContinuation { continuation in
            _ = fileProvider.deleteItem(identifier: template.itemIdentifier, baseVersion: template.itemVersion, request: NSFileProviderRequest()) {
                continuation.resume(returning: $0)
            }
        }
        XCTAssertNil(deleteError)
        XCTAssertFalse(Self.dbManager.isItemExcludedFromSync(ocId: itemID))
        XCTAssertEqual(proxy.reportedSyncStatuses, ["SYNC_STARTED", "SYNC_FINISHED", "SYNC_STARTED", "SYNC_FINISHED"])
    }

    func testUntrackedExclusionDoesNotMarkAnExistingItem() {
        let itemID = "existing-item"
        var metadata = SendableItemMetadata(ocId: itemID, fileName: "tool", account: Self.account)
        metadata.serverUrl = Self.account.davFilesUrl
        Self.dbManager.addItemMetadata(metadata)

        XCTAssertFalse(Self.dbManager.markItemAsExcludedFromSync(ocId: itemID, onlyIfUntracked: true))
        XCTAssertFalse(Self.dbManager.isItemExcludedFromSync(ocId: itemID))

        XCTAssertTrue(Self.dbManager.markItemAsExcludedFromSync(ocId: itemID))
        XCTAssertFalse(Self.dbManager.acknowledgeUntrackedExclusionDeletion(ocId: itemID))
        XCTAssertTrue(Self.dbManager.isItemExcludedFromSync(ocId: itemID))
    }

    /// Verify that bundles are refused at the file provider boundary with `.excludedFromSync`
    /// and that nothing is uploaded to the (mock) server. Replaces the previous
    /// `testCreateBundle` test, which validated the now-removed recursive-mirror code path.
    /// See https://github.com/nextcloud/desktop/issues/9827.
    func testCreateBundleIsExcluded() async {
        let keynoteBundleFilename = "test.key"
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        var bundleItemMetadata = SendableItemMetadata(
            ocId: "keynotebundleid", fileName: keynoteBundleFilename, account: Self.account
        )
        bundleItemMetadata.directory = true
        bundleItemMetadata.serverUrl = Self.account.davFilesUrl
        bundleItemMetadata.classFile = NKTypeClassFile.directory.rawValue
        bundleItemMetadata.contentType = UTType.bundle.identifier

        let bundleItemTemplate = Item(
            metadata: bundleItemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (item, error) = await Item.create(
            basedOn: bundleItemTemplate,
            contents: nil,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        // The exclusion path returns a placeholder item plus the system-recognised exclusion error.
        XCTAssertNotNil(item)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)

        // Nothing should have reached the (mock) server.
        XCTAssertNil(rootItem.children.first { $0.name == keynoteBundleFilename })
    }

    /// Same expectation for `.app` (`com.apple.application-bundle`) — historically the most
    /// problematic bundle type for our recursive-mirror approach because of internal symlinks.
    func testCreateDotAppIsExcluded() async {
        let appFilename = "Test.app"
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        var appMetadata = SendableItemMetadata(
            ocId: "test-app-id", fileName: appFilename, account: Self.account
        )
        appMetadata.directory = true
        appMetadata.serverUrl = Self.account.davFilesUrl
        appMetadata.classFile = NKTypeClassFile.directory.rawValue
        appMetadata.contentType = UTType.applicationBundle.identifier

        let appItemTemplate = Item(
            metadata: appMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (item, error) = await Item.create(
            basedOn: appItemTemplate,
            contents: nil,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        XCTAssertNotNil(item)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertNil(rootItem.children.first { $0.name == appFilename })
    }

    /// A package on the ignore list, such as Keka's temporary `.kextraction` output, is excluded
    /// without the bundle warning in the activity view.
    func testCreateIgnoredBundleIsExcludedWithoutBundleReport() async {
        let proxy = ExclusionCapturingAppProxy()
        let filename = "Archive.kextraction"

        let (item, error) = await createWithIgnoreList(named: filename, isPackageFolder: true, appProxy: proxy)

        XCTAssertNotNil(item)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertNil(rootItem.children.first { $0.name == filename })
        XCTAssertTrue(proxy.captured.isEmpty)
    }

    /// A package that is not on the ignore list still produces the bundle warning.
    func testCreateBundleNotOnIgnoreListReportsExclusion() async {
        let proxy = ExclusionCapturingAppProxy()
        let filename = "Presentation.key"

        let (item, error) = await createWithIgnoreList(named: filename, isPackageFolder: true, appProxy: proxy)

        XCTAssertNotNil(item)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertNil(rootItem.children.first { $0.name == filename })
        XCTAssertEqual(proxy.captured.map(\.fileName), [filename])
        XCTAssertEqual(proxy.captured.first?.reason, ItemExclusionReporter.reasonText(for: .bundle))
    }

    /// An ignored plain file whose extension makes it count as a package, and whose name looks like an Office lock file, is excluded rather than handled as a lock file.
    func testCreateIgnoredPlainFileWithPackageExtensionIsNotHandledAsLockFile() async {
        let proxy = ExclusionCapturingAppProxy()
        let filename = "~$Report.app"

        // A file the lock-file handling would pick as the target of the lock, by its name.
        let lockTarget = MockRemoteItem(
            identifier: "report-target",
            name: "Report.app",
            remotePath: Self.account.davFilesUrl + "/Report.app",
            data: Data("report".utf8),
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        lockTarget.parent = rootItem
        rootItem.children = [lockTarget]
        Self.dbManager.addItemMetadata(lockTarget.toItemMetadata(account: Self.account))

        let (item, error) = await createWithIgnoreList(named: filename, isPackageFolder: false, appProxy: proxy)

        XCTAssertNotNil(item)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertFalse(lockTarget.locked, "An ignored item must not lock another file on the server.")
        XCTAssertNotEqual(Self.dbManager.itemMetadata(ocId: "\(filename)-id")?.isLockFileOfLocalOrigin, true, "An ignored item must not be stored as a lock file.")
        XCTAssertTrue(proxy.captured.isEmpty)
    }

    private func createWithIgnoreList(named filename: String, isPackageFolder: Bool, appProxy: ExclusionCapturingAppProxy) async -> (Item?, Error?) {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        var metadata = SendableItemMetadata(ocId: "\(filename)-id", fileName: filename, account: Self.account)
        metadata.serverUrl = Self.account.davFilesUrl
        if isPackageFolder {
            metadata.directory = true
            metadata.classFile = NKTypeClassFile.directory.rawValue
            metadata.contentType = UTType.package.identifier
        }

        let template = Item(
            metadata: metadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        return await Item.create(
            basedOn: template,
            contents: nil,
            domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("test-domain-package"), displayName: "test"),
            account: Self.account,
            remoteInterface: remoteInterface,
            ignoredFiles: IgnoredFilesMatcher(ignoreList: ["*.kextraction", "~$*"], log: FileProviderLogMock()),
            progress: Progress(),
            dbManager: Self.dbManager,
            appProxy: appProxy,
            log: FileProviderLogMock()
        )
    }

    func testCreateFileChunked() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        var fileItemMetadata = SendableItemMetadata(
            ocId: "file-id", fileName: "file", account: Self.account
        )
        fileItemMetadata.classFile = NKTypeClassFile.document.rawValue

        let chunkSize = 2
        let tempUrl = FileManager.default.temporaryDirectory.appendingPathComponent("file")
        let tempData = Data(repeating: 1, count: chunkSize * 3)
        try tempData.write(to: tempUrl)

        let fileItemTemplate = Item(
            metadata: fileItemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let (createdItemMaybe, error) = await Item.create(
            basedOn: fileItemTemplate,
            contents: tempUrl,
            account: Self.account,
            remoteInterface: remoteInterface,
            forcedChunkSize: chunkSize,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let createdItem = try XCTUnwrap(createdItemMaybe)

        XCTAssertNil(error)
        XCTAssertNotNil(createdItem)
        XCTAssertEqual(createdItem.metadata.fileName, fileItemMetadata.fileName)
        XCTAssertEqual(createdItem.metadata.directory, fileItemMetadata.directory)

        let remoteItem = try XCTUnwrap(
            rootItem.children.first { $0.identifier == createdItem.itemIdentifier.rawValue }
        )
        XCTAssertEqual(remoteItem.name, fileItemMetadata.fileName)
        XCTAssertEqual(remoteItem.directory, fileItemMetadata.directory)
        XCTAssertEqual(remoteItem.data, tempData)
        XCTAssertEqual(rootItem.children.count, 1)
        XCTAssertEqual(remoteInterface.lastChunkedUploadOverwrite, false)

        let dbItem = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: createdItem.itemIdentifier.rawValue)
        )
        XCTAssertEqual(dbItem.fileName, fileItemMetadata.fileName)
        XCTAssertEqual(dbItem.fileNameView, fileItemMetadata.fileNameView)
        XCTAssertEqual(dbItem.directory, fileItemMetadata.directory)
        XCTAssertEqual(dbItem.serverUrl, fileItemMetadata.serverUrl)
        XCTAssertEqual(dbItem.ocId, createdItem.itemIdentifier.rawValue)
        XCTAssertTrue(dbItem.downloaded)
        XCTAssertTrue(dbItem.uploaded)
    }

    func testCreateFileChunkedResumed() async throws {
        let chunkSize = 2
        let expectedChunkUploadIdBase = UUID().uuidString
        let illegalChunkUploadId = expectedChunkUploadIdBase + "/" // Check that path separators are encoded safely.

        let tempUrl = FileManager.default.temporaryDirectory.appendingPathComponent("file")
        let tempData = Data(repeating: 1, count: chunkSize * 3)
        try tempData.write(to: tempUrl)

        // Seed a prior interrupted attempt for the same item, contents and destination.
        let modificationDate = Date(timeIntervalSince1970: 1_700_000_000)
        let log = FileProviderLogMock()
        let checksum = try CreateUploadChecksum.header(forFileAt: tempUrl.path, cancellation: NetworkOperationCancellation(log: log))
        let remotePath = Self.account.davFilesUrl + "/file"
        let chunkUploadId = chunkUploadIdentifier(
            forItemWithIdentifier: illegalChunkUploadId,
            fileSize: Int64(tempData.count),
            modificationDate: modificationDate,
            version: (remotePath, checksum)
        )
        XCTAssertTrue(
            chunkUploadId.hasPrefix(
                chunkUploadIdentifierPrefix(forItemWithIdentifier: illegalChunkUploadId)
            )
        )
        XCTAssertFalse(chunkUploadId.contains("/"))

        let previousUploadedChunkNum = 1
        let preexistingChunk = RemoteFileChunk(
            fileName: String(previousUploadedChunkNum),
            size: Int64(chunkSize),
            remoteChunkStoreFolderName: chunkUploadId
        )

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

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.currentChunks = [chunkUploadId: [preexistingChunk]]
        var destinationReads = 0
        remoteInterface.enumerateCallHandler = { path, depth, _, _, _, _, _, _ in
            if path == remotePath, depth == .target {
                destinationReads += 1
            }
        }

        var fileItemMetadata = SendableItemMetadata(
            ocId: illegalChunkUploadId, fileName: "file", account: Self.account
        )
        fileItemMetadata.classFile = NKTypeClassFile.document.rawValue
        fileItemMetadata.date = modificationDate

        let fileItemTemplate = Item(
            metadata: fileItemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let (createdItemMaybe, error) = await Item.create(
            basedOn: fileItemTemplate,
            contents: tempUrl,
            account: Self.account,
            remoteInterface: remoteInterface,
            forcedChunkSize: chunkSize,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: log
        )

        let createdItem = try XCTUnwrap(createdItemMaybe)

        XCTAssertNil(error)
        XCTAssertNotNil(createdItem)
        XCTAssertEqual(createdItem.metadata.fileName, fileItemMetadata.fileName)
        XCTAssertEqual(createdItem.metadata.directory, fileItemMetadata.directory)

        let remoteItem = try XCTUnwrap(
            rootItem.children.first { $0.identifier == createdItem.itemIdentifier.rawValue }
        )
        XCTAssertEqual(remoteItem.name, fileItemMetadata.fileName)
        XCTAssertEqual(remoteItem.directory, fileItemMetadata.directory)
        XCTAssertEqual(remoteItem.data, tempData)
        XCTAssertEqual(
            remoteInterface.completedChunkTransferSize[chunkUploadId],
            Int64(tempData.count) - preexistingChunk.size
        )
        XCTAssertEqual(destinationReads, 0)

        let dbItem = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: createdItem.itemIdentifier.rawValue)
        )
        XCTAssertEqual(dbItem.fileName, fileItemMetadata.fileName)
        XCTAssertEqual(dbItem.fileNameView, fileItemMetadata.fileNameView)
        XCTAssertEqual(dbItem.directory, fileItemMetadata.directory)
        XCTAssertEqual(dbItem.serverUrl, fileItemMetadata.serverUrl)
        XCTAssertEqual(dbItem.ocId, createdItem.itemIdentifier.rawValue)
        XCTAssertNil(dbItem.chunkUploadId)
        XCTAssertTrue(dbItem.downloaded)
        XCTAssertTrue(dbItem.uploaded)
    }

    func testCreateDoesNotPropagateIgnoredFile() async {
        let ignoredMatcher = IgnoredFilesMatcher(ignoreList: ["*.tmp", "/build/"], log: FileProviderLogMock())
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        // We'll create a file that matches the ignored pattern
        let parentIdentifier = NSFileProviderItemIdentifier.rootContainer
        let metadata = SendableItemMetadata(
            ocId: "ignored-file-id", fileName: "foo.tmp", account: Self.account
        )
        let itemTemplate = Item(
            metadata: metadata,
            parentItemIdentifier: parentIdentifier,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let (createdItem, error) = await Item.create(
            basedOn: itemTemplate,
            contents: nil,
            account: Self.account,
            remoteInterface: remoteInterface,
            ignoredFiles: ignoredMatcher,
            progress: .init(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        // Assert
        XCTAssertEqual(error as? NSFileProviderError, NSFileProviderError(.excludedFromSync))
        XCTAssertNotNil(createdItem)
        XCTAssertEqual(createdItem?.isUploaded, false)
        XCTAssertEqual(createdItem?.isDownloaded, true)
        XCTAssertTrue(rootItem.children.isEmpty)
    }

    func testCreateUsesParentFromNormalizedDAVRoot() async throws {
        let account = Account(user: "user", id: "userId", serverUrl: "https://bücher.de/instance/", password: "password")
        let root = MockRemoteItem.rootItem(account: account)
        root.remotePath = "https://xn--bcher-kva.de/instance" + Account.webDavFilesUrlSuffix + account.id
        let folder = MockRemoteItem(
            identifier: "parent-id",
            name: "folder",
            remotePath: root.remotePath + "/folder",
            directory: true,
            account: account.ncKitAccount,
            username: account.username,
            userId: account.id,
            serverUrl: account.serverUrl
        )
        folder.parent = root
        root.children = [folder]

        let log = FileProviderLogMock()
        let databaseDirectory = makeDatabaseDirectory()
        defer { try? FileManager.default.removeItem(at: databaseDirectory) }
        let dbManager = try FilesDatabaseManager(
            account: account,
            databaseDirectory: databaseDirectory,
            fileProviderDomainIdentifier: NSFileProviderDomainIdentifier(UUID().uuidString),
            log: log
        )
        dbManager.addItemMetadata(folder.toItemMetadata(account: account))

        let remoteInterface = MockRemoteInterface(account: account, rootItem: root)
        let ignoredFiles = IgnoredFilesMatcher(ignoreList: ["/folder/ignored.tmp"], log: log)
        let contents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Self.attemptedContents.write(to: contents)
        defer { try? FileManager.default.removeItem(at: contents) }

        func create(_ name: String) async -> (Item?, Error?) {
            let metadata = SendableItemMetadata(ocId: "local-\(name)", fileName: name, account: account)
            let template = Item(
                metadata: metadata,
                parentItemIdentifier: NSFileProviderItemIdentifier(folder.identifier),
                account: account,
                remoteInterface: remoteInterface,
                dbManager: dbManager
            )
            return await Item.create(
                basedOn: template,
                contents: contents,
                account: account,
                remoteInterface: remoteInterface,
                ignoredFiles: ignoredFiles,
                progress: Progress(),
                dbManager: dbManager,
                log: log
            )
        }

        let (ignored, ignoredError) = await create("ignored.tmp")
        XCTAssertEqual((ignoredError as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertEqual(ignored?.isUploaded, false)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 0)

        let name = "document.txt"
        let destination = folder.remotePath + "/" + name
        let committedIdentifier = "committed-id"
        remoteInterface.targetChecksumsByPath[destination] = Self.attemptedChecksum
        remoteInterface.uploadError = NKError(error: URLError(.networkConnectionLost))
        remoteInterface.uploadHandler = { [weak remoteInterface] in
            guard let parent = remoteInterface?.rootItem?.children.first else { return }
            let file = MockRemoteItem(
                identifier: committedIdentifier,
                name: name,
                remotePath: destination,
                data: Self.attemptedContents,
                account: account.ncKitAccount,
                username: account.username,
                userId: account.id,
                serverUrl: account.serverUrl
            )
            file.parent = parent
            parent.children = [file]
        }

        let (firstItem, firstError) = await create(name)
        XCTAssertNil(firstItem)
        XCTAssertEqual((firstError as? NSFileProviderError)?.code, .serverUnreachable)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 1)
        remoteInterface.uploadError = nil
        remoteInterface.uploadHandler = nil

        let (created, error) = await create(name)
        XCTAssertNil(error)
        XCTAssertEqual(created?.itemIdentifier.rawValue, committedIdentifier)
        XCTAssertEqual(created?.parentItemIdentifier.rawValue, folder.identifier)
        XCTAssertEqual(dbManager.itemMetadata(ocId: committedIdentifier)?.remotePath(), destination)
        XCTAssertEqual(folder.children.map(\.name), [name])
        XCTAssertEqual(remoteInterface.uploadOperationCount, 1)
    }

    func testCreateLockFileTriggersRemoteLockInsteadOfUpload() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.lockUnlockResult = NKLock(
            owner: Self.account.id,
            ownerEditor: "",
            ownerType: .token,
            ownerDisplayName: Self.account.username,
            time: nil,
            timeOut: nil,
            token: "files_lock/test-token",
            etag: "etag-after-lock"
        )

        // Setup remote folder and file
        let folderRemote = MockRemoteItem(
            identifier: "folder",
            versionIdentifier: "1",
            name: "folder",
            remotePath: Self.account.davFilesUrl + "/folder",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )

        let targetFileName = "MyDoc.odt"
        let targetRemote = MockRemoteItem(
            identifier: "folder/\(targetFileName)",
            versionIdentifier: "1",
            name: targetFileName,
            remotePath: folderRemote.remotePath + "/" + targetFileName,
            data: Data("test data".utf8),
            locked: false,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )

        targetRemote.parent = folderRemote
        folderRemote.children = [targetRemote]
        folderRemote.parent = rootItem
        rootItem.children = [folderRemote]

        // Insert folder and target file into DB
        var folderMetadata = SendableItemMetadata(
            ocId: folderRemote.identifier, fileName: "folder", account: Self.account
        )
        folderMetadata.directory = true
        Self.dbManager.addItemMetadata(folderMetadata)

        var targetMetadata = SendableItemMetadata(
            ocId: targetRemote.identifier, fileName: targetFileName, account: Self.account
        )
        targetMetadata.serverUrl += "/folder"
        targetMetadata.etag = "etag-before-lock"
        targetMetadata.downloaded = true
        targetMetadata.syncTime = Date(timeIntervalSince1970: 1)
        Self.dbManager.addItemMetadata(targetMetadata)

        // Construct the lock file metadata
        let lockFileName = ".~lock.\(targetFileName)#"
        var lockFileMetadata = SendableItemMetadata(
            ocId: "lock-id", fileName: lockFileName, account: Self.account
        )
        lockFileMetadata.serverUrl += "/folder"

        let lockItemTemplate = Item(
            metadata: lockFileMetadata,
            parentItemIdentifier: .init(folderMetadata.ocId),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (createdItem, error) = await Item.create(
            basedOn: lockItemTemplate,
            contents: nil,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        XCTAssertNotNil(createdItem)
        XCTAssertEqual(createdItem?.isUploaded, false)
        XCTAssertEqual(createdItem?.isDownloaded, true)
        XCTAssertNil(error)
        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: lockFileMetadata.ocId))
        XCTAssertTrue(targetRemote.locked)
        let lockedMetadata = Self.dbManager.itemMetadata(ocId: targetRemote.identifier)
        XCTAssertEqual(lockedMetadata?.etag, "etag-after-lock")
        XCTAssertEqual(lockedMetadata?.lockToken, "files_lock/test-token")
        XCTAssertEqual(
            lockedMetadata?.fileProviderContentVersion,
            "etag-before-lock",
            "A lock-only etag transition must preserve File Provider's content version."
        )
        XCTAssertTrue(
            try XCTUnwrap(Self.dbManager.pendingWorkingSetChanges(since: Date(timeIntervalSince1970: 2))?.updated
                .contains(where: { $0.ocId == targetRemote.identifier })),
            "Recovering the lock token must queue the target item for a File Provider metadata refresh."
        )

        if let lockedMetadata {
            let lockedItem = Item(
                metadata: lockedMetadata,
                parentItemIdentifier: .init(folderMetadata.ocId),
                account: Self.account,
                remoteInterface: remoteInterface,
                dbManager: Self.dbManager
            )
            XCTAssertEqual(lockedItem.itemVersion.contentVersion, Data("etag-before-lock".utf8))
        }

        let targetRead = await Enumerator.readServerUrl(
            targetRemote.remotePath,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            depth: .target,
            log: FileProviderLogMock()
        )
        XCTAssertEqual(
            targetRead.metadatas?.first?.fileProviderContentVersion,
            "etag-before-lock",
            "Refreshing the locked target must keep the content version from before the lock."
        )

        let laterRead = await Enumerator.readServerUrl(
            folderRemote.remotePath,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            depth: .targetAndDirectChildren,
            log: FileProviderLogMock()
        )
        XCTAssertFalse(
            laterRead.changes?.createdAndUpdated.contains(where: { $0.ocId == targetRemote.identifier }) ?? true,
            "A later enumeration must not report the owner's lock etag as a content update."
        )
    }

    func testCreateLockFileUnactionableWithoutCapabilities() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        XCTAssert(remoteInterface.capabilities.contains(##""locking": "1.0","##))
        remoteInterface.capabilities =
            remoteInterface.capabilities.replacingOccurrences(of: ##""locking": "1.0","##, with: "")

        // Setup remote folder and file
        let folderRemote = MockRemoteItem(
            identifier: "folder",
            versionIdentifier: "1",
            name: "folder",
            remotePath: Self.account.davFilesUrl + "/folder",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )

        let targetFileName = "MyDoc.odt"
        let targetRemote = MockRemoteItem(
            identifier: "folder/\(targetFileName)",
            versionIdentifier: "1",
            name: targetFileName,
            remotePath: folderRemote.remotePath + "/" + targetFileName,
            data: Data("test data".utf8),
            locked: false,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )

        folderRemote.children = [targetRemote]
        folderRemote.parent = rootItem
        rootItem.children = [folderRemote]

        // Insert folder and target file into DB
        var folderMetadata = SendableItemMetadata(
            ocId: folderRemote.identifier, fileName: "folder", account: Self.account
        )
        folderMetadata.directory = true
        Self.dbManager.addItemMetadata(folderMetadata)

        var targetMetadata = SendableItemMetadata(
            ocId: targetRemote.identifier, fileName: targetFileName, account: Self.account
        )
        targetMetadata.serverUrl += "/folder"
        Self.dbManager.addItemMetadata(targetMetadata)

        // Construct the lock file metadata
        let lockFileName = ".~lock.\(targetFileName)#"
        var lockFileMetadata = SendableItemMetadata(
            ocId: "lock-id", fileName: lockFileName, account: Self.account
        )
        lockFileMetadata.serverUrl += "/folder"

        let lockItemTemplate = Item(
            metadata: lockFileMetadata,
            parentItemIdentifier: .init(folderMetadata.ocId),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (createdItem, error) = await Item.create(
            basedOn: lockItemTemplate,
            contents: nil,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        XCTAssertNil(createdItem)
        let unwrappedError = try XCTUnwrap(error) as? NSFileProviderError
        XCTAssertEqual(unwrappedError, NSFileProviderError(.excludedFromSync))
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: lockFileMetadata.ocId))
        XCTAssertFalse(targetRemote.locked)
    }

    /// An Adobe lock file name does not encode the guarded document's extension, so the document
    /// is resolved by matching a sibling file. Once resolved it is locked on the server just like
    /// for Office lock files, while the lock file itself stays local and is never uploaded.
    func testCreateAdobeInDesignLockFileLocksDocument() async {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        let folderRemote = MockRemoteItem(
            identifier: "folder",
            versionIdentifier: "1",
            name: "folder",
            remotePath: Self.account.davFilesUrl + "/folder",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )

        let targetFileName = "MyDoc.indd"
        let targetRemote = MockRemoteItem(
            identifier: "folder/\(targetFileName)",
            versionIdentifier: "1",
            name: targetFileName,
            remotePath: folderRemote.remotePath + "/" + targetFileName,
            data: Data("test data".utf8),
            locked: false,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )

        folderRemote.children = [targetRemote]
        folderRemote.parent = rootItem
        rootItem.children = [folderRemote]

        var folderMetadata = SendableItemMetadata(
            ocId: folderRemote.identifier, fileName: "folder", account: Self.account
        )
        folderMetadata.directory = true
        Self.dbManager.addItemMetadata(folderMetadata)

        var targetMetadata = SendableItemMetadata(
            ocId: targetRemote.identifier, fileName: targetFileName, account: Self.account
        )
        targetMetadata.serverUrl += "/folder"
        Self.dbManager.addItemMetadata(targetMetadata)

        // InDesign lock file: `~{base name}~{random token}(.idlk`.
        let lockFileName = "~MyDoc~0kjyv(.idlk"
        var lockFileMetadata = SendableItemMetadata(
            ocId: "lock-id", fileName: lockFileName, account: Self.account
        )
        lockFileMetadata.serverUrl += "/folder"

        let lockItemTemplate = Item(
            metadata: lockFileMetadata,
            parentItemIdentifier: .init(folderMetadata.ocId),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (createdItem, error) = await Item.create(
            basedOn: lockItemTemplate,
            contents: nil,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        XCTAssertNotNil(createdItem)
        XCTAssertEqual(createdItem?.isUploaded, false)
        XCTAssertEqual(createdItem?.isDownloaded, true)
        XCTAssertNil(error)

        let lockMetadata = Self.dbManager.itemMetadata(ocId: lockFileMetadata.ocId)
        XCTAssertNotNil(lockMetadata)
        XCTAssertEqual(lockMetadata?.classFile, "lock")
        XCTAssertEqual(lockMetadata?.isLockFileOfLocalOrigin, true)

        // The lock file itself is never uploaded to the server.
        XCTAssertFalse(folderRemote.children.contains { $0.name == lockFileName })
        // The guarded document is locked on the server.
        XCTAssertTrue(targetRemote.locked)
    }

    /// Premiere Pro lock files are named `{base name}.prlock` and guard a `.prproj` project.
    func testCreateAdobePremiereLockFileLocksDocument() async {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        let folderRemote = MockRemoteItem(
            identifier: "folder",
            versionIdentifier: "1",
            name: "folder",
            remotePath: Self.account.davFilesUrl + "/folder",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )

        let targetFileName = "MyDoc.prproj"
        let targetRemote = MockRemoteItem(
            identifier: "folder/\(targetFileName)",
            versionIdentifier: "1",
            name: targetFileName,
            remotePath: folderRemote.remotePath + "/" + targetFileName,
            data: Data("test data".utf8),
            locked: false,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )

        folderRemote.children = [targetRemote]
        folderRemote.parent = rootItem
        rootItem.children = [folderRemote]

        var folderMetadata = SendableItemMetadata(
            ocId: folderRemote.identifier, fileName: "folder", account: Self.account
        )
        folderMetadata.directory = true
        Self.dbManager.addItemMetadata(folderMetadata)

        var targetMetadata = SendableItemMetadata(
            ocId: targetRemote.identifier, fileName: targetFileName, account: Self.account
        )
        targetMetadata.serverUrl += "/folder"
        Self.dbManager.addItemMetadata(targetMetadata)

        let lockFileName = "MyDoc.prlock"
        var lockFileMetadata = SendableItemMetadata(
            ocId: "lock-id", fileName: lockFileName, account: Self.account
        )
        lockFileMetadata.serverUrl += "/folder"

        let lockItemTemplate = Item(
            metadata: lockFileMetadata,
            parentItemIdentifier: .init(folderMetadata.ocId),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (createdItem, error) = await Item.create(
            basedOn: lockItemTemplate,
            contents: nil,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        XCTAssertNotNil(createdItem)
        XCTAssertEqual(createdItem?.isUploaded, false)
        XCTAssertNil(error)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: lockFileMetadata.ocId)?.isLockFileOfLocalOrigin, true)
        XCTAssertFalse(folderRemote.children.contains { $0.name == lockFileName })
        XCTAssertTrue(targetRemote.locked)
    }

    /// When the guarded document cannot be found (e.g. a stale lock file, or the document is not
    /// in the database), the Adobe lock file is excluded from sync, matching Office behaviour.
    func testCreateAdobeLockFileWithoutDocumentIsExcluded() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        let folderRemote = MockRemoteItem(
            identifier: "folder",
            versionIdentifier: "1",
            name: "folder",
            remotePath: Self.account.davFilesUrl + "/folder",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        folderRemote.parent = rootItem
        rootItem.children = [folderRemote]

        var folderMetadata = SendableItemMetadata(
            ocId: folderRemote.identifier, fileName: "folder", account: Self.account
        )
        folderMetadata.directory = true
        Self.dbManager.addItemMetadata(folderMetadata)

        // No `MyDoc.indd` sibling exists in the database.
        let lockFileName = "~MyDoc~0kjyv(.idlk"
        var lockFileMetadata = SendableItemMetadata(
            ocId: "lock-id", fileName: lockFileName, account: Self.account
        )
        lockFileMetadata.serverUrl += "/folder"

        let lockItemTemplate = Item(
            metadata: lockFileMetadata,
            parentItemIdentifier: .init(folderMetadata.ocId),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (createdItem, error) = await Item.create(
            basedOn: lockItemTemplate,
            contents: nil,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        XCTAssertNil(createdItem)
        let unwrappedError = try XCTUnwrap(error) as? NSFileProviderError
        XCTAssertEqual(unwrappedError, NSFileProviderError(.excludedFromSync))
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: lockFileMetadata.ocId))
    }

    ///
    /// A new file created in a folder the user marked "Always keep downloaded"
    /// must inherit that flag so the Finder overlay decoration matches its
    /// siblings; see nextcloud/desktop #10018.
    ///
    func testCreateFileInheritsKeepDownloadedFromPinnedParentFolder() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        var folderItemMetadata = SendableItemMetadata(
            ocId: "pinned-folder-id", fileName: "pinned-folder", account: Self.account
        )
        folderItemMetadata.directory = true
        folderItemMetadata.classFile = NKTypeClassFile.directory.rawValue
        folderItemMetadata.serverUrl = Self.account.davFilesUrl

        let folderItemTemplate = Item(
            metadata: folderItemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let (createdFolderItemMaybe, folderError) = await Item.create(
            basedOn: folderItemTemplate,
            contents: nil,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        XCTAssertNil(folderError)
        let createdFolderItem = try XCTUnwrap(createdFolderItemMaybe)

        // Mimic the user toggling "Always keep downloaded" on the parent folder.
        _ = try Self.dbManager.set(keepDownloaded: true, for: createdFolderItem.metadata)

        var fileItemMetadata = SendableItemMetadata(
            ocId: "child-file-id", fileName: "child.md", account: Self.account
        )
        fileItemMetadata.classFile = NKTypeClassFile.document.rawValue
        fileItemMetadata.serverUrl = Self.account.davFilesUrl + "/pinned-folder"

        let fileItemTemplate = Item(
            metadata: fileItemMetadata,
            parentItemIdentifier: createdFolderItem.itemIdentifier,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let tempUrl = FileManager.default.temporaryDirectory.appendingPathComponent("child.md")
        try Data("Hello world".utf8).write(to: tempUrl)

        let (createdFileItemMaybe, fileError) = await Item.create(
            basedOn: fileItemTemplate,
            contents: tempUrl,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        XCTAssertNil(fileError)
        let createdFileItem = try XCTUnwrap(createdFileItemMaybe)

        XCTAssertTrue(createdFileItem.metadata.keepDownloaded)
        XCTAssertEqual(createdFileItem.contentPolicy, .downloadEagerlyAndKeepDownloaded)
        let decoration = try XCTUnwrap(createdFileItem.decorations?.first)
        XCTAssertTrue(decoration.rawValue.hasSuffix(".keep-downloaded"))

        let dbItem = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: createdFileItem.itemIdentifier.rawValue)
        )
        XCTAssertTrue(dbItem.keepDownloaded)
    }

    ///
    /// Control case for ``testCreateFileInheritsKeepDownloadedFromPinnedParentFolder``:
    /// when the parent is not pinned, the new file must not be pinned either.
    ///
    func testCreateFileDoesNotInheritKeepDownloadedWhenParentNotPinned() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        var folderItemMetadata = SendableItemMetadata(
            ocId: "unpinned-folder-id", fileName: "unpinned-folder", account: Self.account
        )
        folderItemMetadata.directory = true
        folderItemMetadata.classFile = NKTypeClassFile.directory.rawValue
        folderItemMetadata.serverUrl = Self.account.davFilesUrl

        let folderItemTemplate = Item(
            metadata: folderItemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let (createdFolderItemMaybe, folderError) = await Item.create(
            basedOn: folderItemTemplate,
            contents: nil,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        XCTAssertNil(folderError)
        let createdFolderItem = try XCTUnwrap(createdFolderItemMaybe)
        XCTAssertFalse(createdFolderItem.metadata.keepDownloaded)

        var fileItemMetadata = SendableItemMetadata(
            ocId: "unpinned-child-file-id", fileName: "child.md", account: Self.account
        )
        fileItemMetadata.classFile = NKTypeClassFile.document.rawValue
        fileItemMetadata.serverUrl = Self.account.davFilesUrl + "/unpinned-folder"

        let fileItemTemplate = Item(
            metadata: fileItemMetadata,
            parentItemIdentifier: createdFolderItem.itemIdentifier,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let tempUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent("child-unpinned.md")
        try Data("Hello world".utf8).write(to: tempUrl)

        let (createdFileItemMaybe, fileError) = await Item.create(
            basedOn: fileItemTemplate,
            contents: tempUrl,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        XCTAssertNil(fileError)
        let createdFileItem = try XCTUnwrap(createdFileItemMaybe)

        XCTAssertFalse(createdFileItem.metadata.keepDownloaded)
        XCTAssertEqual(createdFileItem.contentPolicy, .inherited)
        XCTAssertNil(createdFileItem.decorations)
    }

    ///
    /// The same inheritance rule applies when the newly-created item is itself
    /// a folder — its descendants will derive their flag from it once the user
    /// drops files inside.
    ///
    func testCreateFolderInheritsKeepDownloadedFromPinnedParentFolder() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        var parentMetadata = SendableItemMetadata(
            ocId: "pinned-parent-id", fileName: "pinned-parent", account: Self.account
        )
        parentMetadata.directory = true
        parentMetadata.classFile = NKTypeClassFile.directory.rawValue
        parentMetadata.serverUrl = Self.account.davFilesUrl

        let parentTemplate = Item(
            metadata: parentMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let (createdParentMaybe, parentError) = await Item.create(
            basedOn: parentTemplate,
            contents: nil,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        XCTAssertNil(parentError)
        let createdParent = try XCTUnwrap(createdParentMaybe)

        _ = try Self.dbManager.set(keepDownloaded: true, for: createdParent.metadata)

        var childFolderMetadata = SendableItemMetadata(
            ocId: "child-folder-id", fileName: "child-folder", account: Self.account
        )
        childFolderMetadata.directory = true
        childFolderMetadata.classFile = NKTypeClassFile.directory.rawValue
        childFolderMetadata.serverUrl = Self.account.davFilesUrl + "/pinned-parent"

        let childFolderTemplate = Item(
            metadata: childFolderMetadata,
            parentItemIdentifier: createdParent.itemIdentifier,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let (createdChildFolderMaybe, childFolderError) = await Item.create(
            basedOn: childFolderTemplate,
            contents: nil,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        XCTAssertNil(childFolderError)
        let createdChildFolder = try XCTUnwrap(createdChildFolderMaybe)

        XCTAssertTrue(createdChildFolder.metadata.keepDownloaded)
        XCTAssertEqual(createdChildFolder.contentPolicy, .downloadEagerlyAndKeepDownloaded)
        let decoration = try XCTUnwrap(createdChildFolder.decorations?.first)
        XCTAssertTrue(decoration.rawValue.hasSuffix(".keep-downloaded"))

        let dbItem = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: createdChildFolder.itemIdentifier.rawValue)
        )
        XCTAssertTrue(dbItem.keepDownloaded)
    }

    ///
    /// If the root container itself has been pinned (the user marked "Always
    /// keep downloaded" on the domain's root), top-level new items must also
    /// inherit the flag — this exercises the rootContainer branch of the
    /// parent-resolution code path.
    ///
    func testCreateFileInheritsKeepDownloadedFromPinnedRootContainer() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        // Seed the root-container row with `keepDownloaded = true`. The
        // ``Item.create`` parent-resolution looks this up via
        // ``FilesDatabaseManager.itemMetadata(ocId:)`` keyed on
        // ``NSFileProviderItemIdentifier.rootContainer``.
        var rootContainerMetadata = SendableItemMetadata(
            ocId: NSFileProviderItemIdentifier.rootContainer.rawValue,
            fileName: "/",
            account: Self.account
        )
        rootContainerMetadata.directory = true
        rootContainerMetadata.classFile = NKTypeClassFile.directory.rawValue
        rootContainerMetadata.serverUrl = Self.account.davFilesUrl
        rootContainerMetadata.keepDownloaded = true
        Self.dbManager.addItemMetadata(rootContainerMetadata)

        var fileItemMetadata = SendableItemMetadata(
            ocId: "top-level-file-id", fileName: "top-level.md", account: Self.account
        )
        fileItemMetadata.classFile = NKTypeClassFile.document.rawValue
        fileItemMetadata.serverUrl = Self.account.davFilesUrl

        let fileItemTemplate = Item(
            metadata: fileItemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let tempUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent("top-level.md")
        try Data("Hello world".utf8).write(to: tempUrl)

        let (createdFileItemMaybe, fileError) = await Item.create(
            basedOn: fileItemTemplate,
            contents: tempUrl,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        XCTAssertNil(fileError)
        let createdFileItem = try XCTUnwrap(createdFileItemMaybe)

        XCTAssertTrue(createdFileItem.metadata.keepDownloaded)
        XCTAssertEqual(createdFileItem.contentPolicy, .downloadEagerlyAndKeepDownloaded)
        let decoration = try XCTUnwrap(createdFileItem.decorations?.first)
        XCTAssertTrue(decoration.rawValue.hasSuffix(".keep-downloaded"))
    }
}
