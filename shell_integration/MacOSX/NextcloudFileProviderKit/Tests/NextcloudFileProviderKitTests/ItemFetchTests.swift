//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
@preconcurrency import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import os
@testable import TestInterface
import UniformTypeIdentifiers
import XCTest

final class ItemFetchTests: NextcloudFileProviderKitTestCase {
    private func waitForDownloadPublicationLock() async throws {
        let deadline = ContinuousClock.now + asyncTestTimeout
        while FilesDatabaseManager.downloadOperations.withLockIfAvailable({ _ in true }) != nil {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    private func removeDownloadedContents(remoteInterface: MockRemoteInterface) {
        guard let localPath = remoteInterface.downloadDestinationURL else { return }
        try? FileManager.default.removeItem(at: localPath)
    }

    private func directoryDownloadDestination(remoteInterface: MockRemoteInterface) -> URL? {
        let temporaryDirectory = FileManager.default.temporaryDirectory
        guard let destination = remoteInterface.downloadDestinationURL,
              destination.path.hasPrefix(temporaryDirectory.path)
        else { return nil }
        let relativePath = destination.path.dropFirst(temporaryDirectory.path.count)
        guard let directoryName = relativePath.split(separator: "/").first else { return nil }
        return temporaryDirectory.appendingPathComponent(String(directoryName), isDirectory: true)
    }

    private func removeDownloadedDirectory(remoteInterface: MockRemoteInterface) {
        guard let directory = directoryDownloadDestination(remoteInterface: remoteInterface) else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeFetchItem(directory: Bool = false, preview: Bool = false, directorySuffix: String = "") -> (Item, MockRemoteInterface, MockRemoteItem) {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.injectMock(Self.account)
        let identifier = UUID().uuidString
        let name = directory ? identifier + directorySuffix : identifier + ".txt"
        let remoteItem = MockRemoteItem(
            identifier: identifier,
            versionIdentifier: "0",
            name: name,
            remotePath: Self.account.davFilesUrl + "/" + name,
            directory: directory,
            data: directory ? nil : Data("Downloaded contents".utf8),
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        rootItem.children.append(remoteItem)
        remoteItem.parent = rootItem
        if directory {
            for name in ["first.txt", "second.txt", "third.txt"] {
                let child = MockRemoteItem(
                    identifier: UUID().uuidString,
                    name: name,
                    remotePath: remoteItem.remotePath + "/" + name,
                    data: Data(name.utf8),
                    account: Self.account.ncKitAccount,
                    username: Self.account.username,
                    userId: Self.account.id,
                    serverUrl: Self.account.serverUrl
                )
                child.parent = remoteItem
                remoteItem.children.append(child)
            }
        }
        var metadata = remoteItem.toItemMetadata(account: Self.account)
        metadata.downloaded = false
        metadata.hasPreview = preview
        Self.dbManager.addItemMetadata(metadata)
        let item = Item(
            metadata: metadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        return (item, remoteInterface, remoteItem)
    }

    func testDirectFetchCanRetryBeforeMaterializationAfterAnAbandonedUpload() async throws {
        try await assertFetchCanRetryBeforeMaterializationAfterAnAbandonedUpload(directory: false)
    }

    func testRecursiveFetchCanRetryBeforeMaterializationAfterAnAbandonedUpload() async throws {
        try await assertFetchCanRetryBeforeMaterializationAfterAnAbandonedUpload(directory: true)
    }

    private func assertFetchCanRetryBeforeMaterializationAfterAnAbandonedUpload(directory: Bool) async throws {
        let databaseURL = try XCTUnwrap(Self.dbManager.databaseURL)
        func reopenDatabase() throws -> FilesDatabaseManager {
            try FilesDatabaseManager(
                account: Self.account,
                databaseDirectory: databaseURL.deletingLastPathComponent(),
                fileProviderDomainIdentifier: .init(databaseURL.deletingPathExtension().lastPathComponent),
                log: FileProviderLogMock()
            )
        }

        for status in [Status.uploading, .uploadError] {
            let (item, remote, remoteItem) = makeFetchItem(directory: directory)
            defer { removeDownloadedContents(remoteInterface: remote) }
            let file = try XCTUnwrap(directory ? remoteItem.children.first : remoteItem)
            var abandoned = file.toItemMetadata(account: Self.account)
            abandoned.status = status.rawValue
            abandoned.uploaded = false
            abandoned.downloaded = false
            abandoned.session = UUID().uuidString
            abandoned.chunkUploadId = "pending-upload-chunks"
            Self.dbManager.addItemMetadata(abandoned)

            func fetch(in manager: FilesDatabaseManager) async throws -> (URL?, Item?, Error?) {
                if directory {
                    // The test runtime does not load the system UTI hierarchy.
                    var folder = try XCTUnwrap(manager.itemMetadata(ocId: item.itemIdentifier.rawValue))
                    folder.contentType = UTType.directory.identifier
                    manager.addItemMetadata(folder)
                }
                return await item.fetchContents(dbManager: manager)
            }

            func fetchWithoutConfirming(in manager: FilesDatabaseManager) async throws {
                let (url, fetched, error) = try await fetch(in: manager)
                XCTAssertNil(error)
                let fetchedURL = try XCTUnwrap(url)
                defer { try? FileManager.default.removeItem(at: fetchedURL) }
                XCTAssertEqual(fetched?.itemIdentifier, item.itemIdentifier)
                let fileURL = directory ? fetchedURL.appendingPathComponent(file.name) : fetchedURL
                XCTAssertEqual(try Data(contentsOf: fileURL), file.data)
                if !directory {
                    XCTAssertEqual(remote.lastDownloadIfMatchHeader, "\"\(abandoned.etag)\"")
                }
                XCTAssertEqual(manager.itemMetadata(ocId: abandoned.ocId), abandoned)
            }

            try await fetchWithoutConfirming(in: reopenDatabase())
            let reopened = try reopenDatabase()
            try await fetchWithoutConfirming(in: reopened)

            let materializationObserver = MaterializedEnumerationObserver(
                account: Self.account,
                dbManager: reopened,
                log: FileProviderLogMock(),
                completionHandler: { _, _ in }
            )
            let fileId = NSFileProviderItemIdentifier(abandoned.ocId)
            materializationObserver.handleEnumeratedItems(
                Set([item.itemIdentifier, fileId]),
                account: Self.account,
                dbManager: reopened,
                completionHandler: { materialized, evicted in
                    XCTAssertTrue(materialized.contains(fileId))
                    XCTAssertFalse(evicted.contains(fileId))
                }
            )
            abandoned.downloaded = true
            XCTAssertEqual(reopened.itemMetadata(ocId: abandoned.ocId), abandoned)

            let (url, fetched, error) = try await fetch(in: reopened)
            XCTAssertNil(url)
            XCTAssertNil(fetched)
            XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
            XCTAssertEqual(reopened.itemMetadata(ocId: abandoned.ocId), abandoned)
        }
    }

    func testAbandonedUploadRejectsMissingOrChangedServerBytesWithoutChangingRecovery() async {
        for missing in [false, true] {
            let (item, remote, file) = makeFetchItem()
            defer { removeDownloadedContents(remoteInterface: remote) }
            var abandoned = item.metadata
            abandoned.status = Status.uploading.rawValue
            abandoned.uploaded = false
            abandoned.session = UUID().uuidString
            abandoned.chunkUploadId = "pending-upload-chunks"
            Self.dbManager.addItemMetadata(abandoned)
            if missing {
                remote.downloadError = NKError(statusCode: 404, fallbackDescription: "File not found")
            } else {
                let path = file.remotePath
                let account = Self.account.ncKitAccount
                remote.downloadHandler = { [weak remote] in
                    remote?.item(remotePath: path, account: account)?.versionIdentifier = "newer-server-version"
                }
            }

            let (url, fetched, error) = await item.fetchContents(dbManager: Self.dbManager)

            XCTAssertNil(url)
            XCTAssertNil(fetched)
            XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
            XCTAssertEqual(remote.lastDownloadIfMatchHeader, "\"\(abandoned.etag)\"")
            XCTAssertEqual(Self.dbManager.itemMetadata(ocId: abandoned.ocId), abandoned)
        }
    }

    func testAbandonedUploadFetchRejectsADifferentItemWithTheSameETag() async throws {
        let (item, remote, file) = makeFetchItem()
        defer { removeDownloadedContents(remoteInterface: remote) }
        let uploading = try XCTUnwrap(Self.dbManager.setStatusForItemMetadata(item.metadata, status: .uploading))
        let abandoned = try XCTUnwrap(Self.dbManager.recordUploadFailure(
            uploading,
            errorDescription: "The server reply was lost.",
            staleLockToken: nil
        ))
        file.identifier = "replacement"
        XCTAssertEqual(file.versionIdentifier, abandoned.etag)

        let (url, fetched, error) = await item.fetchContents(dbManager: Self.dbManager)

        XCTAssertNil(url)
        XCTAssertNil(fetched)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
        XCTAssertEqual(remote.downloadOperationCount, 0)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: abandoned.ocId), abandoned)
    }

    private func makePackageFetchItem(contentType: UTType = .bundle) -> (Item, MockRemoteInterface, MockRemoteItem) {
        let (_, remoteInterface, directory) = makeFetchItem(directory: true)
        directory.name += ".bundle"
        directory.remotePath += ".bundle"
        for child in directory.children {
            child.remotePath = directory.remotePath + "/" + child.name
        }
        var metadata = directory.toItemMetadata(account: Self.account)
        metadata.contentType = contentType.identifier
        Self.dbManager.addItemMetadata(metadata)
        let item = Item(
            metadata: metadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        XCTAssertTrue(item.isBundleOrPackage)
        return (item, remoteInterface, directory)
    }

    private func makeDirectoryChild(of parent: MockRemoteItem) -> MockRemoteItem {
        let identifier = UUID().uuidString
        let directory = MockRemoteItem(
            identifier: identifier,
            name: identifier,
            remotePath: parent.remotePath + "/" + identifier,
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        directory.parent = parent
        parent.children.append(directory)
        let child = MockRemoteItem(
            identifier: UUID().uuidString,
            name: "nested.txt",
            remotePath: directory.remotePath + "/nested.txt",
            data: Data("Nested contents".utf8),
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        child.parent = directory
        directory.children.append(child)
        return directory
    }

    private func makeOverlappingFetchItems() throws -> (Item, MockRemoteInterface, Item, MockRemoteInterface, MockRemoteItem) {
        let (firstItem, firstRemoteInterface, remoteItem) = makeFetchItem()
        let secondRemoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        secondRemoteInterface.injectMock(Self.account)
        let databaseURL = try XCTUnwrap(Self.dbManager.databaseURL)
        let secondDBManager = try FilesDatabaseManager(
            account: Self.account,
            databaseDirectory: databaseURL.deletingLastPathComponent(),
            fileProviderDomainIdentifier: NSFileProviderDomainIdentifier(databaseURL.deletingPathExtension().lastPathComponent),
            log: FileProviderLogMock()
        )
        let secondItem = Item(
            metadata: remoteItem.toItemMetadata(account: Self.account),
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: secondRemoteInterface,
            dbManager: secondDBManager
        )
        return (firstItem, firstRemoteInterface, secondItem, secondRemoteInterface, remoteItem)
    }

    private func startFetchWaitingForCancellation(
        item: Item,
        remoteInterface: MockRemoteInterface
    ) async throws -> (Task<(URL?, Item?, Error?), Never>, Progress) {
        await RetrievedCapabilitiesActor.shared.reset()
        let progress = Progress()
        let (started, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        remoteInterface.downloadCompletionHandler = {
            XCTAssertEqual(remoteInterface.downloadDestinationURL.map { FileManager.default.fileExists(atPath: $0.path) }, true)
            continuation.yield(())
            let cancelled = await waitForCancellation()
            XCTAssertTrue(cancelled, "Cancellation did not reach the operation.")
        }
        let dbManager = Self.dbManager
        let task = Task { await item.fetchContents(progress: progress, dbManager: dbManager) }
        do {
            guard try await nextTestValue(from: started) != nil else {
                throw URLError(.badServerResponse)
            }
            return (task, progress)
        } catch {
            progress.cancel()
            task.cancel()
            throw error
        }
    }

    private func startSuspendedFetch(
        item: Item,
        remoteInterface: MockRemoteInterface,
        afterDownload: Bool = false
    ) async throws -> (Task<(URL?, Item?, Error?), Never>, AsyncStream<Void>.Continuation) {
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        defer { startedContinuation.finish() }
        let suspendDownload: @Sendable () async -> Void = {
            startedContinuation.yield(())
            // Keep the transfer suspended after supersession until the test releases it.
            let gate = Task.detached { try await nextTestValue(from: release) }
            do {
                _ = try await gate.value
            } catch {
                XCTFail("Suspended download was not released: \(error)")
            }
        }
        if afterDownload {
            remoteInterface.downloadCompletionHandler = suspendDownload
        } else {
            remoteInterface.downloadHandler = suspendDownload
        }
        let dbManager = item.dbManager
        let task = Task { await item.fetchContents(dbManager: dbManager) }
        do {
            guard try await nextTestValue(from: started) != nil else {
                throw URLError(.badServerResponse)
            }
            if afterDownload {
                let destination = try XCTUnwrap(remoteInterface.downloadDestinationURL)
                XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
            }
            return (task, releaseContinuation)
        } catch {
            releaseContinuation.finish()
            task.cancel()
            throw error
        }
    }

    private func makeNestedFetchItem() -> (Item, MockRemoteInterface, MockRemoteItem) {
        let (_, remoteInterface, directory) = makeFetchItem(directory: true)
        let child = directory.children[0]
        var metadata = child.toItemMetadata(account: Self.account)
        metadata.hasPreview = true
        Self.dbManager.addItemMetadata(metadata)
        Self.dbManager.removeItemMetadata(ocId: directory.identifier)
        let item = Item(
            metadata: metadata,
            parentItemIdentifier: NSFileProviderItemIdentifier(directory.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        return (item, remoteInterface, directory)
    }

    private func makeThumbnailBatch(
        identifiers: [NSFileProviderItemIdentifier],
        remoteInterface: MockRemoteInterface
    ) -> (
        progress: Progress,
        thumbnails: AsyncStream<(identifier: NSFileProviderItemIdentifier, data: Data?, error: Error?)>,
        completion: AsyncStream<Error?>
    ) {
        let (thumbnails, thumbnailContinuation) = AsyncStream<(identifier: NSFileProviderItemIdentifier, data: Data?, error: Error?)>.makeStream()
        let (completion, completionContinuation) = AsyncStream<Error?>.makeStream()
        let progress = NextcloudFileProviderKit.fetchThumbnails(
            for: identifiers,
            requestedSize: CGSize(width: 32, height: 32),
            account: Self.account,
            usingRemoteInterface: remoteInterface,
            andDatabase: Self.dbManager,
            perThumbnailCompletionHandler: { identifier, data, error in
                thumbnailContinuation.yield((identifier, data, error))
            },
            log: FileProviderLogMock(),
            completionHandler: { error in
                completionContinuation.yield(error)
                completionContinuation.finish()
                thumbnailContinuation.finish()
            }
        )
        return (progress, thumbnails, completion)
    }

    static let account = Account(
        user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd"
    )

    lazy var rootItem = MockRemoteItem.rootItem(account: Self.account)
    static let dbManager = try! FilesDatabaseManager(account: account, databaseDirectory: makeDatabaseDirectory(), fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"), log: FileProviderLogMock())

    override func setUp() {
        super.setUp()
        setUpDatabase(Self.dbManager)
    }

    override func tearDown() {
        rootItem.children = []
        super.tearDown()
    }

    func testCancelledProgressDoesNotStartDownload() async throws {
        let (item, remoteInterface, _) = makeFetchItem()
        let progress = Progress()
        progress.cancel()

        let (url, fetchedItem, error) = await item.fetchContents(progress: progress, dbManager: Self.dbManager)

        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
        XCTAssertEqual(remoteInterface.downloadOperationCount, 0)
        XCTAssertFalse(try XCTUnwrap(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue)).downloaded)
    }

    func testCancelledDownloadAllowsLaterServerChanges() async throws {
        for directory in [false, true] {
            for cancelProgress in [false, true] {
                let (item, remoteInterface, remoteItem) = makeFetchItem(directory: directory)
                let progress = Progress()
                defer {
                    removeDownloadedContents(remoteInterface: remoteInterface)
                    if directory {
                        removeDownloadedDirectory(remoteInterface: remoteInterface)
                    }
                }
                if cancelProgress {
                    remoteInterface.downloadHandler = { progress.cancel() }
                } else {
                    remoteInterface.downloadError = NKError(errorCode: NSURLErrorCancelled, errorDescription: "Download cancelled")
                }
                let (url, fetchedItem, error) = await item.fetchContents(progress: progress, dbManager: Self.dbManager)
                XCTAssertNil(url)
                XCTAssertNil(fetchedItem)
                XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
                let cancelledMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: remoteItem.identifier))

                let oldPath = remoteItem.remotePath
                remoteItem.name = "renamed-" + remoteItem.name
                remoteItem.remotePath = Self.account.davFilesUrl + "/" + remoteItem.name
                for child in remoteItem.children {
                    child.remotePath = child.remotePath.replacingOccurrences(of: oldPath, with: remoteItem.remotePath)
                }
                let rename = await Enumerator.readServerUrl(Self.account.davFilesUrl, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())
                XCTAssertNil(rename.error)
                XCTAssertTrue(try XCTUnwrap(rename.changes).updated.contains { $0.ocId == remoteItem.identifier })
                XCTAssertEqual(Self.dbManager.itemMetadata(ocId: remoteItem.identifier)?.fileName, remoteItem.name)

                remoteItem.versionIdentifier = "updated-content"
                remoteItem.data = directory ? nil : Data("New server contents".utf8)
                let contents = await Enumerator.readServerUrl(directory ? remoteItem.remotePath : Self.account.davFilesUrl, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())
                XCTAssertNil(contents.error)
                XCTAssertTrue(try XCTUnwrap(contents.changes).updated.contains { $0.ocId == remoteItem.identifier })
                let updatedMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: remoteItem.identifier))
                XCTAssertEqual(updatedMetadata.etag, remoteItem.versionIdentifier)
                XCTAssertFalse(updatedMetadata.downloaded)
                XCTAssertEqual(updatedMetadata.status, Status.normal.rawValue)

                XCTAssertEqual(cancelledMetadata.status, Status.normal.rawValue)
                XCTAssertFalse(cancelledMetadata.downloaded)
                XCTAssertEqual(cancelledMetadata.sessionError, "")
                let cancelledItem = Item(metadata: cancelledMetadata, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager)
                XCTAssertNil(cancelledItem.downloadingError)
            }
        }
    }

    func testCancellingDownloadCancelsNetworkHandlesAndAllowsRetry() async throws {
        let (item, remoteInterface, remoteItem) = makeFetchItem()
        let progress = Progress()
        let session = Session(startRequestsImmediately: false)
        let request = session.download("https://example.invalid/resource")
        let urlSession = URLSession(configuration: .ephemeral)
        defer { urlSession.invalidateAndCancel() }
        let (networkTask, networkCompletion) = try observedNetworkTask(
            in: urlSession,
            url: XCTUnwrap(URL(string: "https://example.invalid/resource"))
        )
        remoteInterface.downloadRequest = request
        remoteInterface.downloadTask = networkTask
        remoteInterface.downloadHandler = {
            progress.cancel()
            let cancelled = await waitForCancellation()
            XCTAssertTrue(cancelled, "Cancellation did not reach the operation.")
        }

        let (url, fetchedItem, error) = await item.fetchContents(progress: progress, dbManager: Self.dbManager)

        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
        let networkError = try await nextTestValue(from: networkCompletion)
        XCTAssertEqual(networkError, NSURLErrorCancelled)
        XCTAssertTrue(request.isCancelled)
        let metadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue))
        XCTAssertFalse(metadata.downloaded)
        XCTAssertEqual(metadata.status, Status.normal.rawValue)
        XCTAssertEqual(metadata.sessionError, "")
        XCTAssertNil(progress.cancellationHandler)
        XCTAssertNil(progress.pausingHandler)
        XCTAssertNil(progress.resumingHandler)

        remoteInterface.downloadRequest = nil
        remoteInterface.downloadTask = nil
        remoteInterface.downloadHandler = nil
        let (retryUrl, retryItem, retryError) = await item.fetchContents(dbManager: Self.dbManager)
        XCTAssertNil(retryError)
        let downloadedUrl = try XCTUnwrap(retryUrl)
        defer { try? FileManager.default.removeItem(at: downloadedUrl) }
        XCTAssertEqual(try Data(contentsOf: downloadedUrl), remoteItem.data)
        XCTAssertTrue(try XCTUnwrap(retryItem).isDownloaded)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue)?.status, Status.normal.rawValue)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue)?.sessionError, "")
    }

    func testParentCancellationReachesDownload() async throws {
        let (item, remoteInterface, _) = makeFetchItem()
        let dbManager = Self.dbManager
        let (started, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        remoteInterface.downloadHandler = {
            continuation.yield(())
            let cancelled = await waitForCancellation()
            XCTAssertTrue(cancelled, "Cancellation did not reach the operation.")
        }
        let task = Task { await item.fetchContents(dbManager: dbManager) }
        defer { task.cancel() }
        guard let _ = try await nextTestValue(from: started) else {
            throw URLError(.badServerResponse)
        }
        task.cancel()

        let (url, fetchedItem, error) = try await testTaskValue(of: task)
        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue)?.status, Status.normal.rawValue)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue)?.sessionError, "")
    }

    func testCancelledSuccessfulResponseDoesNotMarkContentsDownloaded() async throws {
        let (item, remoteInterface, _) = makeFetchItem()
        let progress = Progress()
        defer { removeDownloadedContents(remoteInterface: remoteInterface) }
        remoteInterface.downloadCompletionHandler = {
            XCTAssertEqual(remoteInterface.downloadDestinationURL.map { FileManager.default.fileExists(atPath: $0.path) }, true)
            progress.cancel()
        }

        let (url, fetchedItem, error) = await item.fetchContents(progress: progress, dbManager: Self.dbManager)

        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
        let metadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue))
        XCTAssertFalse(metadata.downloaded)
        XCTAssertEqual(metadata.status, Status.normal.rawValue)
        XCTAssertEqual(metadata.sessionError, "")
        XCTAssertEqual(remoteInterface.downloadDestinationURL.map { FileManager.default.fileExists(atPath: $0.path) }, false)
    }

    func testSupersededFetchPreservesNewerReturnedContents() async throws {
        let (firstItem, firstRemoteInterface, secondItem, secondRemoteInterface, remoteItem) = try makeOverlappingFetchItems()
        let dbManager = Self.dbManager
        let secondDBManager = secondItem.dbManager
        defer {
            removeDownloadedContents(remoteInterface: firstRemoteInterface)
            removeDownloadedContents(remoteInterface: secondRemoteInterface)
        }
        let (firstTask, releaseFirst) = try await startSuspendedFetch(
            item: firstItem,
            remoteInterface: firstRemoteInterface,
            afterDownload: true
        )
        defer {
            releaseFirst.finish()
            firstTask.cancel()
        }

        let (secondURL, secondFetchedItem, secondError) = await secondItem.fetchContents(dbManager: secondDBManager)
        XCTAssertNil(secondError)
        XCTAssertTrue(try XCTUnwrap(secondFetchedItem).isDownloaded)
        let returnedURL = try XCTUnwrap(secondURL)
        XCTAssertEqual(try Data(contentsOf: returnedURL), remoteItem.data)
        var metadata = try XCTUnwrap(dbManager.itemMetadata(ocId: remoteItem.identifier))
        XCTAssertTrue(metadata.downloaded)
        XCTAssertEqual(metadata.status, Status.normal.rawValue)
        XCTAssertEqual(metadata.sessionError, "")
        metadata.favorite = true
        dbManager.addItemMetadata(metadata)

        releaseFirst.finish()
        let (firstURL, firstFetchedItem, firstError) = try await testTaskValue(of: firstTask)

        XCTAssertNil(firstURL)
        XCTAssertNil(firstFetchedItem)
        XCTAssertEqual((firstError as? NSFileProviderError)?.code, .cannotSynchronize)
        XCTAssertTrue(FileManager.default.fileExists(atPath: returnedURL.path))
        XCTAssertEqual(try Data(contentsOf: returnedURL), remoteItem.data)
        XCTAssertEqual(firstRemoteInterface.downloadDestinationURL.map { FileManager.default.fileExists(atPath: $0.path) }, false)
        let remainingMetadata = try XCTUnwrap(dbManager.itemMetadata(ocId: remoteItem.identifier))
        XCTAssertTrue(remainingMetadata.downloaded)
        XCTAssertEqual(remainingMetadata.status, Status.normal.rawValue)
        XCTAssertEqual(remainingMetadata.sessionError, "")
        XCTAssertTrue(remainingMetadata.favorite)
    }

    func testSupersededFetchPreservesNewerDownloadInProgress() async throws {
        let (firstItem, firstRemoteInterface, secondItem, secondRemoteInterface, remoteItem) = try makeOverlappingFetchItems()
        let dbManager = Self.dbManager
        let secondDBManager = secondItem.dbManager
        defer {
            removeDownloadedContents(remoteInterface: firstRemoteInterface)
            removeDownloadedContents(remoteInterface: secondRemoteInterface)
        }
        let (firstTask, firstProgress) = try await startFetchWaitingForCancellation(item: firstItem, remoteInterface: firstRemoteInterface)
        defer { firstProgress.cancel() }
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        defer {
            startedContinuation.finish()
            releaseContinuation.finish()
        }
        secondRemoteInterface.downloadHandler = {
            startedContinuation.yield(())
            do {
                _ = try await nextTestValue(from: release)
            } catch {
                XCTFail("Suspended download was not released: \(error)")
            }
        }
        let secondTask = Task { await secondItem.fetchContents(dbManager: secondDBManager) }
        defer { secondTask.cancel() }
        guard let _ = try await nextTestValue(from: started) else {
            throw URLError(.badServerResponse)
        }
        let downloadingMetadata = try XCTUnwrap(dbManager.itemMetadata(ocId: remoteItem.identifier))
        XCTAssertFalse(downloadingMetadata.downloaded)
        XCTAssertEqual(downloadingMetadata.status, Status.downloading.rawValue)

        let (firstURL, firstFetchedItem, firstError) = try await testTaskValue(of: firstTask)

        XCTAssertNil(firstURL)
        XCTAssertNil(firstFetchedItem)
        XCTAssertEqual((firstError as? NSFileProviderError)?.code, .cannotSynchronize)
        let remainingMetadata = try XCTUnwrap(dbManager.itemMetadata(ocId: remoteItem.identifier))
        XCTAssertFalse(remainingMetadata.downloaded)
        XCTAssertEqual(remainingMetadata.status, Status.downloading.rawValue)
        XCTAssertEqual(remainingMetadata.sessionError, downloadingMetadata.sessionError)
        releaseContinuation.yield(())
        let (secondURL, secondFetchedItem, secondError) = try await testTaskValue(of: secondTask)
        XCTAssertNil(secondError)
        XCTAssertTrue(try XCTUnwrap(secondFetchedItem).isDownloaded)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(secondURL)), remoteItem.data)
        XCTAssertEqual(dbManager.itemMetadata(ocId: remoteItem.identifier)?.status, Status.normal.rawValue)
    }

    func testSupersededFetchPreservesNewerDownloadError() async throws {
        let (firstItem, firstRemoteInterface, secondItem, secondRemoteInterface, remoteItem) = try makeOverlappingFetchItems()
        let dbManager = Self.dbManager
        let secondDBManager = secondItem.dbManager
        defer {
            removeDownloadedContents(remoteInterface: firstRemoteInterface)
            removeDownloadedContents(remoteInterface: secondRemoteInterface)
        }
        let (firstTask, releaseFirst) = try await startSuspendedFetch(
            item: firstItem,
            remoteInterface: firstRemoteInterface,
            afterDownload: true
        )
        defer {
            releaseFirst.finish()
            firstTask.cancel()
        }
        let downloadError = NKError(errorCode: 503, errorDescription: "Newer download failed")
        secondRemoteInterface.downloadError = downloadError
        let (secondURL, secondFetchedItem, secondError) = await secondItem.fetchContents(dbManager: secondDBManager)
        XCTAssertNil(secondURL)
        XCTAssertNil(secondFetchedItem)
        XCTAssertEqual((secondError as? NSFileProviderError)?.code, .serverUnreachable)
        let failedMetadata = try XCTUnwrap(dbManager.itemMetadata(ocId: remoteItem.identifier))
        XCTAssertFalse(failedMetadata.downloaded)
        XCTAssertEqual(failedMetadata.status, Status.downloadError.rawValue)
        XCTAssertEqual(failedMetadata.sessionError, downloadError.errorDescription)

        releaseFirst.finish()
        let (firstURL, firstFetchedItem, firstError) = try await testTaskValue(of: firstTask)

        XCTAssertNil(firstURL)
        XCTAssertNil(firstFetchedItem)
        XCTAssertEqual((firstError as? NSFileProviderError)?.code, .cannotSynchronize)
        let remainingMetadata = try XCTUnwrap(dbManager.itemMetadata(ocId: remoteItem.identifier))
        XCTAssertFalse(remainingMetadata.downloaded)
        XCTAssertEqual(remainingMetadata.status, Status.downloadError.rawValue)
        XCTAssertEqual(remainingMetadata.sessionError, downloadError.errorDescription)
    }

    func testCancellingFetchDoesNotRestoreRemovedMetadata() async throws {
        let (item, remoteInterface, remoteItem) = makeFetchItem()
        let dbManager = Self.dbManager
        defer { removeDownloadedContents(remoteInterface: remoteInterface) }
        let (task, progress) = try await startFetchWaitingForCancellation(item: item, remoteInterface: remoteInterface)
        defer { progress.cancel() }
        dbManager.removeItemMetadata(ocId: remoteItem.identifier)
        XCTAssertNil(dbManager.itemMetadata(ocId: remoteItem.identifier))

        progress.cancel()
        let (url, fetchedItem, error) = try await testTaskValue(of: task)

        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
        XCTAssertNil(dbManager.itemMetadata(ocId: remoteItem.identifier))
        XCTAssertEqual(remoteInterface.downloadDestinationURL.map { FileManager.default.fileExists(atPath: $0.path) }, false)
    }

    func testNewerFetchCancelsSupersededTransferBeforeCompletion() async throws {
        let (firstItem, firstRemote, secondItem, secondRemote, remoteItem) = try makeOverlappingFetchItems()
        let session = Session(startRequestsImmediately: false)
        let firstRequest = session.download("https://example.invalid/first")
        let secondRequest = session.download("https://example.invalid/second")
        let urlSession = URLSession(configuration: .ephemeral)
        defer { urlSession.invalidateAndCancel() }
        let (networkTask, networkCompletion) = try observedNetworkTask(
            in: urlSession,
            url: XCTUnwrap(URL(string: "https://example.invalid/first"))
        )
        firstRemote.downloadRequest = firstRequest
        firstRemote.downloadTask = networkTask
        secondRemote.downloadRequest = secondRequest
        let progress = Progress()
        let (started, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        firstRemote.downloadHandler = {
            continuation.yield(())
            let cancelled = await waitForCancellation()
            XCTAssertTrue(cancelled, "Superseding must cancel the active transfer")
        }
        let dbManager = firstItem.dbManager
        let firstTask = Task { await firstItem.fetchContents(progress: progress, dbManager: dbManager) }
        defer {
            progress.cancel()
            firstTask.cancel()
            removeDownloadedContents(remoteInterface: firstRemote)
            removeDownloadedContents(remoteInterface: secondRemote)
        }
        let startedValue: Void? = try await nextTestValue(from: started)
        _ = try XCTUnwrap(startedValue)
        let (secondTask, releaseSecond) = try await startSuspendedFetch(item: secondItem, remoteInterface: secondRemote)
        defer {
            releaseSecond.finish()
            secondTask.cancel()
        }

        let (url, fetchedItem, error) = try await testTaskValue(of: firstTask)
        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
        XCTAssertFalse(progress.isCancelled)
        let networkError = try await nextTestValue(from: networkCompletion)
        XCTAssertEqual(networkError, NSURLErrorCancelled)
        XCTAssertTrue(firstRequest.isCancelled)
        XCTAssertFalse(secondRequest.isCancelled)
        XCTAssertFalse(secondTask.isCancelled)
        XCTAssertEqual(firstRemote.downloadDestinationURL.map { FileManager.default.fileExists(atPath: $0.path) }, false)
        XCTAssertEqual(dbManager.itemMetadata(ocId: remoteItem.identifier)?.status, Status.downloading.rawValue)
        XCTAssertNil(progress.cancellationHandler)

        releaseSecond.finish()
        let (secondURL, secondFetchedItem, secondError) = try await testTaskValue(of: secondTask)
        XCTAssertNil(secondError)
        XCTAssertTrue(try XCTUnwrap(secondFetchedItem).isDownloaded)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(secondURL)), remoteItem.data)
    }

    func testSupersededDownloadCannotFinalizeMetadata() throws {
        for newerFails in [false, true] {
            let (_, _, remoteItem) = makeFetchItem()
            let log = FileProviderLogMock()
            let first = DownloadOperation(ocId: remoteItem.identifier, cancellation: NetworkOperationCancellation(log: log), log: log)
            let second = DownloadOperation(ocId: remoteItem.identifier, cancellation: NetworkOperationCancellation(log: log), log: log)
            let dbManager = Self.dbManager
            _ = try XCTUnwrap(dbManager.beginDownload(first))
            _ = try XCTUnwrap(dbManager.beginDownload(second))

            XCTAssertThrowsError(try dbManager.finishDownload(first, status: .normal, downloaded: true)) {
                XCTAssertEqual(($0 as? NSFileProviderError)?.code, .cannotSynchronize)
            }
            let inProgress = try XCTUnwrap(dbManager.itemMetadata(ocId: remoteItem.identifier))
            XCTAssertEqual(inProgress.status, Status.downloading.rawValue)
            XCTAssertFalse(inProgress.downloaded)

            try dbManager.finishDownload(
                second,
                status: newerFails ? .downloadError : .normal, downloaded: !newerFails,
                error: newerFails ? "Newer download failed" : nil
            )
            let newerMetadata = try XCTUnwrap(dbManager.itemMetadata(ocId: remoteItem.identifier))
            XCTAssertThrowsError(try dbManager.finishDownload(first, status: .normal, downloaded: true)) {
                XCTAssertEqual(($0 as? NSFileProviderError)?.code, .cannotSynchronize)
            }
            let remainingMetadata = try XCTUnwrap(dbManager.itemMetadata(ocId: remoteItem.identifier))
            XCTAssertEqual(remainingMetadata.status, newerMetadata.status)
            XCTAssertEqual(remainingMetadata.downloaded, newerMetadata.downloaded)
            XCTAssertEqual(remainingMetadata.sessionError, newerMetadata.sessionError)
        }
    }

    func testFetchingAnotherItemPreservesActiveTransfer() async throws {
        let (firstItem, firstRemote, firstRemoteItem) = makeFetchItem()
        let (secondItem, secondRemote, secondRemoteItem) = makeFetchItem()
        let session = Session(startRequestsImmediately: false)
        let request = session.download("https://example.invalid/first")
        firstRemote.downloadRequest = request
        let (firstTask, releaseFirst) = try await startSuspendedFetch(item: firstItem, remoteInterface: firstRemote)
        defer {
            firstTask.cancel()
            releaseFirst.finish()
            removeDownloadedContents(remoteInterface: firstRemote)
            removeDownloadedContents(remoteInterface: secondRemote)
        }

        let (secondURL, secondFetchedItem, secondError) = await secondItem.fetchContents(dbManager: Self.dbManager)
        XCTAssertNil(secondError)
        XCTAssertTrue(try XCTUnwrap(secondFetchedItem).isDownloaded)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(secondURL)), secondRemoteItem.data)
        XCTAssertFalse(request.isCancelled)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: firstRemoteItem.identifier)?.status, Status.downloading.rawValue)

        releaseFirst.finish()
        let (firstURL, firstFetchedItem, firstError) = try await testTaskValue(of: firstTask)
        XCTAssertNil(firstError)
        XCTAssertTrue(try XCTUnwrap(firstFetchedItem).isDownloaded)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(firstURL)), firstRemoteItem.data)
    }

    func testExplicitCancellationBeforeSupersessionRemainsCancelled() async throws {
        let (firstItem, firstRemote, secondItem, secondRemote, _) = try makeOverlappingFetchItems()
        let progress = Progress()
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let (cancelled, cancelledContinuation) = AsyncStream<Void>.makeStream()
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        // Hold the response independently so the newer fetch can start after cancellation.
        let gate = Task.detached { try? await nextTestValue(from: release) }
        defer {
            startedContinuation.finish()
            cancelledContinuation.finish()
            releaseContinuation.finish()
            gate.cancel()
            removeDownloadedContents(remoteInterface: firstRemote)
            removeDownloadedContents(remoteInterface: secondRemote)
        }
        firstRemote.downloadCompletionHandler = {
            startedContinuation.yield(())
            let reachedOperation = await waitForCancellation()
            XCTAssertTrue(reachedOperation)
            cancelledContinuation.yield(())
            _ = await gate.value
        }
        let dbManager = firstItem.dbManager
        let firstTask = Task { await firstItem.fetchContents(progress: progress, dbManager: dbManager) }
        defer {
            progress.cancel()
            firstTask.cancel()
        }
        let startedValue: Void? = try await nextTestValue(from: started)
        _ = try XCTUnwrap(startedValue)
        progress.cancel()
        let cancelledValue: Void? = try await nextTestValue(from: cancelled)
        _ = try XCTUnwrap(cancelledValue)

        let (_, secondFetchedItem, secondError) = await secondItem.fetchContents(dbManager: secondItem.dbManager)
        XCTAssertNil(secondError)
        XCTAssertTrue(try XCTUnwrap(secondFetchedItem).isDownloaded)
        releaseContinuation.finish()
        let (url, fetchedItem, error) = try await testTaskValue(of: firstTask)
        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
    }

    func testRejectedFetchDoesNotCancelActiveTransfer() async throws {
        for removeRow in [false, true] {
            let (firstItem, firstRemote, secondItem, secondRemote, remoteItem) = try makeOverlappingFetchItems()
            let session = Session(startRequestsImmediately: false)
            let request = session.download("https://example.invalid/first")
            firstRemote.downloadRequest = request
            let (firstTask, releaseFirst) = try await startSuspendedFetch(item: firstItem, remoteInterface: firstRemote)
            defer {
                firstTask.cancel()
                releaseFirst.finish()
                removeDownloadedContents(remoteInterface: firstRemote)
                removeDownloadedContents(remoteInterface: secondRemote)
            }
            if removeRow {
                Self.dbManager.removeItemMetadata(ocId: remoteItem.identifier)
            } else {
                var metadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: remoteItem.identifier))
                metadata.deleted = true
                Self.dbManager.addItemMetadata(metadata)
            }

            let (url, fetchedItem, error) = await secondItem.fetchContents(dbManager: secondItem.dbManager)
            XCTAssertNil(url)
            XCTAssertNil(fetchedItem)
            XCTAssertEqual((error as? NSFileProviderError)?.code, .noSuchItem)
            XCTAssertFalse(request.isCancelled)
            XCTAssertFalse(firstTask.isCancelled)

            releaseFirst.finish()
            let (firstURL, firstFetchedItem, firstError) = try await testTaskValue(of: firstTask)
            XCTAssertNil(firstURL)
            XCTAssertNil(firstFetchedItem)
            XCTAssertEqual((firstError as? NSFileProviderError)?.code, .noSuchItem)
        }
    }

    func testSupersededTransferPreservesNewerCompletedFetch() async throws {
        let errorCodes: [Int?] = [nil, 503, NSURLErrorCancelled]
        for errorCode in errorCodes {
            let (firstItem, firstRemoteInterface, secondItem, secondRemoteInterface, remoteItem) = try makeOverlappingFetchItems()
            let dbManager = Self.dbManager
            let (firstTask, releaseFirst) = try await startSuspendedFetch(item: firstItem, remoteInterface: firstRemoteInterface)
            defer {
                firstTask.cancel()
                releaseFirst.finish()
                removeDownloadedContents(remoteInterface: firstRemoteInterface)
                removeDownloadedContents(remoteInterface: secondRemoteInterface)
            }
            let secondProgress = Progress()
            if errorCode == NSURLErrorCancelled {
                secondRemoteInterface.downloadHandler = {
                    secondProgress.cancel()
                    let cancelled = await waitForCancellation()
                    XCTAssertTrue(cancelled, "Cancellation did not reach the operation.")
                }
            } else if let errorCode {
                secondRemoteInterface.downloadError = NKError(errorCode: errorCode, errorDescription: "Newer download failed")
            }
            let (secondURL, secondFetchedItem, secondError) = await secondItem.fetchContents(progress: secondProgress, dbManager: secondItem.dbManager)
            if let errorCode {
                XCTAssertNil(secondURL)
                XCTAssertNil(secondFetchedItem)
                if errorCode == NSURLErrorCancelled {
                    XCTAssertEqual((secondError as? CocoaError)?.code, .userCancelled)
                } else {
                    XCTAssertEqual((secondError as? NSFileProviderError)?.code, .serverUnreachable)
                }
            } else {
                XCTAssertNil(secondError)
                XCTAssertTrue(try XCTUnwrap(secondFetchedItem).isDownloaded)
                XCTAssertEqual(try Data(contentsOf: XCTUnwrap(secondURL)), remoteItem.data)
            }
            var newerMetadata = try XCTUnwrap(dbManager.itemMetadata(ocId: remoteItem.identifier))
            newerMetadata.favorite = true
            dbManager.addItemMetadata(newerMetadata)

            releaseFirst.finish()
            let (firstURL, firstFetchedItem, firstError) = try await testTaskValue(of: firstTask)

            XCTAssertNil(firstURL)
            XCTAssertNil(firstFetchedItem)
            XCTAssertEqual((firstError as? NSFileProviderError)?.code, .cannotSynchronize)
            XCTAssertEqual(firstRemoteInterface.downloadDestinationURL.map { FileManager.default.fileExists(atPath: $0.path) }, false)
            let remainingMetadata = try XCTUnwrap(dbManager.itemMetadata(ocId: remoteItem.identifier))
            XCTAssertEqual(remainingMetadata.downloaded, newerMetadata.downloaded)
            XCTAssertEqual(remainingMetadata.status, newerMetadata.status)
            XCTAssertEqual(remainingMetadata.sessionError, newerMetadata.sessionError)
            XCTAssertTrue(remainingMetadata.favorite)
            if let secondURL {
                XCTAssertEqual(try Data(contentsOf: secondURL), remoteItem.data)
            }
        }
    }

    func testSupersededTransferPreservesNewerDownloadInProgress() async throws {
        let (firstItem, firstRemoteInterface, secondItem, secondRemoteInterface, remoteItem) = try makeOverlappingFetchItems()
        let dbManager = Self.dbManager
        let (firstTask, releaseFirst) = try await startSuspendedFetch(item: firstItem, remoteInterface: firstRemoteInterface)
        let (secondTask, releaseSecond) = try await startSuspendedFetch(item: secondItem, remoteInterface: secondRemoteInterface)
        defer {
            firstTask.cancel()
            secondTask.cancel()
            releaseFirst.finish()
            releaseSecond.finish()
            removeDownloadedContents(remoteInterface: firstRemoteInterface)
            removeDownloadedContents(remoteInterface: secondRemoteInterface)
        }
        let newerMetadata = try XCTUnwrap(dbManager.itemMetadata(ocId: remoteItem.identifier))
        XCTAssertFalse(newerMetadata.downloaded)
        XCTAssertEqual(newerMetadata.status, Status.downloading.rawValue)

        releaseFirst.finish()
        let (firstURL, firstFetchedItem, firstError) = try await testTaskValue(of: firstTask)

        XCTAssertNil(firstURL)
        XCTAssertNil(firstFetchedItem)
        XCTAssertEqual((firstError as? NSFileProviderError)?.code, .cannotSynchronize)
        XCTAssertEqual(firstRemoteInterface.downloadDestinationURL.map { FileManager.default.fileExists(atPath: $0.path) }, false)
        let remainingMetadata = try XCTUnwrap(dbManager.itemMetadata(ocId: remoteItem.identifier))
        XCTAssertFalse(remainingMetadata.downloaded)
        XCTAssertEqual(remainingMetadata.status, Status.downloading.rawValue)
        XCTAssertEqual(remainingMetadata.sessionError, newerMetadata.sessionError)
        releaseSecond.finish()
        let (secondURL, secondFetchedItem, secondError) = try await testTaskValue(of: secondTask)
        XCTAssertNil(secondError)
        XCTAssertTrue(try XCTUnwrap(secondFetchedItem).isDownloaded)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(secondURL)), remoteItem.data)
        XCTAssertEqual(dbManager.itemMetadata(ocId: remoteItem.identifier)?.status, Status.normal.rawValue)
    }

    func testFolderRetryDoesNotReturnDeletedContentsFromPreviousAttempt() async throws {
        for cancelProgress in [false, true] {
            let (item, remoteInterface, directory) = makeFetchItem(directory: true)
            let progress = Progress()
            remoteInterface.downloadHandler = {
                guard remoteInterface.downloadOperationCount == 2 else { return }
                if cancelProgress {
                    progress.cancel()
                } else {
                    remoteInterface.downloadError = NKError(errorCode: 503, errorDescription: "Second child failed")
                }
            }
            defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }

            let (firstURL, firstItem, firstError) = await item.fetchContents(progress: progress, dbManager: Self.dbManager)

            XCTAssertNil(firstURL)
            XCTAssertNil(firstItem)
            if cancelProgress {
                XCTAssertEqual((firstError as? CocoaError)?.code, .userCancelled)
            } else {
                XCTAssertEqual((firstError as? NSFileProviderError)?.code, .serverUnreachable)
            }
            let firstDirectory = try XCTUnwrap(directoryDownloadDestination(remoteInterface: remoteInterface))
            defer { try? FileManager.default.removeItem(at: firstDirectory) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: firstDirectory.path))
            let skippedChild = directory.children[0]
            let skippedMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: skippedChild.identifier))
            XCTAssertFalse(skippedMetadata.downloaded)
            directory.children.removeAll { $0.identifier == skippedChild.identifier }
            remoteInterface.downloadHandler = nil
            remoteInterface.downloadError = nil

            let (retryURL, retriedItem, retryError) = await item.fetchContents(dbManager: Self.dbManager)

            XCTAssertNil(retryError)
            XCTAssertTrue(try XCTUnwrap(retriedItem).isDownloaded)
            let retryDirectory = try XCTUnwrap(retryURL)
            XCTAssertNotEqual(firstDirectory.path, retryDirectory.path)
            XCTAssertFalse(FileManager.default.fileExists(atPath: retryDirectory.appendingPathComponent(skippedChild.name).path))
            for child in directory.children {
                XCTAssertEqual(try Data(contentsOf: retryDirectory.appendingPathComponent(child.name)), child.data)
            }
            XCTAssertTrue(try XCTUnwrap(Self.dbManager.itemMetadata(ocId: skippedChild.identifier)).deleted)
            XCTAssertEqual(remoteInterface.downloadOperationCount, 2 + directory.children.count)
        }
    }

    func testFolderFetchAttemptsPreservePreviouslyReturnedContents() async throws {
        let (item, remoteInterface, directory) = makeFetchItem(directory: true)
        let firstChild = directory.children[0]
        let originalData = firstChild.data
        let (firstURL, _, firstError) = await item.fetchContents(dbManager: Self.dbManager)
        XCTAssertNil(firstError)
        let firstDirectory = try XCTUnwrap(firstURL)
        defer { try? FileManager.default.removeItem(at: firstDirectory) }
        firstChild.data = Data("Second attempt contents".utf8)
        firstChild.versionIdentifier = "second-attempt"

        let (secondURL, _, secondError) = await item.fetchContents(dbManager: Self.dbManager)

        XCTAssertNil(secondError)
        let secondDirectory = try XCTUnwrap(secondURL)
        defer { try? FileManager.default.removeItem(at: secondDirectory) }
        XCTAssertNotEqual(firstDirectory.path, secondDirectory.path)
        XCTAssertEqual(try Data(contentsOf: firstDirectory.appendingPathComponent(firstChild.name)), originalData)
        XCTAssertEqual(try Data(contentsOf: secondDirectory.appendingPathComponent(firstChild.name)), firstChild.data)
        let secondData = firstChild.data
        firstChild.data = Data("Failed attempt contents".utf8)
        firstChild.versionIdentifier = "failed-attempt"
        let failAtOperation = remoteInterface.downloadOperationCount + 2
        remoteInterface.downloadHandler = {
            if remoteInterface.downloadOperationCount == failAtOperation {
                remoteInterface.downloadError = NKError(errorCode: 503, errorDescription: "Later attempt failed")
            }
        }
        defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }

        let (failedURL, _, failedError) = await item.fetchContents(dbManager: Self.dbManager)

        XCTAssertNil(failedURL)
        XCTAssertEqual((failedError as? NSFileProviderError)?.code, .serverUnreachable)
        let failedDirectory = try XCTUnwrap(directoryDownloadDestination(remoteInterface: remoteInterface))
        XCTAssertNotEqual(failedDirectory.path, firstDirectory.path)
        XCTAssertNotEqual(failedDirectory.path, secondDirectory.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: failedDirectory.path))
        XCTAssertEqual(try Data(contentsOf: firstDirectory.appendingPathComponent(firstChild.name)), originalData)
        XCTAssertEqual(try Data(contentsOf: secondDirectory.appendingPathComponent(firstChild.name)), secondData)
    }

    func testDirectoryFetchPreservesDeletedChild() async throws {
        for downloadFails in [false, true] {
            let (item, remoteInterface, directory) = makeFetchItem(directory: true)
            XCTAssertFalse(item.isBundleOrPackage)
            let child = directory.children[0]
            var metadata = child.toNKFile().toItemMetadata()
            metadata.deleted = true
            metadata.keepDownloaded = true
            metadata.lockToken = "local-lock"
            metadata.fileProviderContentVersion = "previous-content-version"
            metadata.sessionError = "previous-error"
            Self.dbManager.addItemMetadata(metadata)
            let before = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: child.identifier))
            defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }
            if downloadFails {
                remoteInterface.downloadError = NKError(errorCode: 503, errorDescription: "Child download failed")
            }

            let (url, fetchedItem, error) = await item.fetchContents(dbManager: Self.dbManager)
            let localDirectory = try XCTUnwrap(url ?? directoryDownloadDestination(remoteInterface: remoteInterface))

            if downloadFails {
                XCTAssertNil(url)
                XCTAssertNil(fetchedItem)
                XCTAssertEqual((error as? NSFileProviderError)?.code, .serverUnreachable)
                XCTAssertEqual(remoteInterface.downloadOperationCount, 1)
                XCTAssertEqual(remoteInterface.downloadDestinationURL?.lastPathComponent, directory.children[1].name)
            } else {
                XCTAssertNil(error)
                XCTAssertEqual(try XCTUnwrap(fetchedItem).itemIdentifier, item.itemIdentifier)
                let localPath = try XCTUnwrap(url)
                XCTAssertEqual(remoteInterface.downloadOperationCount, directory.children.count - 1)
                for liveChild in directory.children.dropFirst() {
                    XCTAssertEqual(try Data(contentsOf: localPath.appendingPathComponent(liveChild.name)), liveChild.data)
                    XCTAssertTrue(try XCTUnwrap(Self.dbManager.itemMetadata(ocId: liveChild.identifier)).downloaded)
                }
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: localDirectory.appendingPathComponent(child.name).path))
            XCTAssertEqual(Self.dbManager.itemMetadata(ocId: child.identifier), before)
        }
    }

    func testDirectoryFetchSkipsDeletedDirectoryAndItsDescendants() async throws {
        let (item, remoteInterface, directory) = makeFetchItem(directory: true)
        XCTAssertFalse(item.isBundleOrPackage)
        let deletedDirectory = makeDirectoryChild(of: directory)
        let descendant = deletedDirectory.children[0]
        var metadata = deletedDirectory.toNKFile().toItemMetadata()
        metadata.deleted = true
        metadata.keepDownloaded = true
        metadata.fileProviderContentVersion = "previous-directory-version"
        Self.dbManager.addItemMetadata(metadata)
        Self.dbManager.addItemMetadata(descendant.toNKFile().toItemMetadata())
        let before = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: deletedDirectory.identifier))
        let descendantBefore = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: descendant.identifier))
        remoteInterface.enumerateErrorBySuffix[deletedDirectory.name] = NKError(errorCode: 503, errorDescription: "Deleted directory must not be enumerated")
        defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }

        let (url, fetchedItem, error) = await item.fetchContents(dbManager: Self.dbManager)

        XCTAssertNil(error)
        XCTAssertTrue(try XCTUnwrap(fetchedItem).isDownloaded)
        let localPath = try XCTUnwrap(url)
        XCTAssertEqual(remoteInterface.downloadOperationCount, directory.children.count - 1)
        for liveChild in directory.children where liveChild.identifier != deletedDirectory.identifier {
            XCTAssertEqual(try Data(contentsOf: localPath.appendingPathComponent(liveChild.name)), liveChild.data)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: localPath.appendingPathComponent(deletedDirectory.name).path))
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: deletedDirectory.identifier), before)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: descendant.identifier), descendantBefore)
    }

    func testDirectoryFetchWithOnlyDeletedChildrenReturnsEmptyFolder() async throws {
        let (item, remoteInterface, directory) = makeFetchItem(directory: true)
        XCTAssertFalse(item.isBundleOrPackage)
        var deletedMetadatas: [SendableItemMetadata] = []
        for child in directory.children {
            var metadata = child.toNKFile().toItemMetadata()
            metadata.deleted = true
            metadata.keepDownloaded = true
            Self.dbManager.addItemMetadata(metadata)
            try deletedMetadatas.append(XCTUnwrap(Self.dbManager.itemMetadata(ocId: child.identifier)))
        }
        remoteInterface.downloadError = NKError(errorCode: 503, errorDescription: "Deleted children must not be downloaded")

        let (url, fetchedItem, error) = await item.fetchContents(dbManager: Self.dbManager)

        XCTAssertNil(error)
        XCTAssertTrue(try XCTUnwrap(fetchedItem).isDownloaded)
        let localPath = try XCTUnwrap(url)
        defer { try? FileManager.default.removeItem(at: localPath) }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: localPath.path).isEmpty)
        XCTAssertEqual(remoteInterface.downloadOperationCount, 0)
        for metadata in deletedMetadatas {
            XCTAssertEqual(Self.dbManager.itemMetadata(ocId: metadata.ocId), metadata)
        }
    }

    func testDirectoryFetchRestoresNestedPackageMembersButPreservesOtherTombstones() async throws {
        let (item, remoteInterface, directory) = makeFetchItem(directory: true)
        let packageDirectory = makeDirectoryChild(of: directory)
        packageDirectory.name += ".app"
        packageDirectory.remotePath += ".app"
        let packageMember = packageDirectory.children[0]
        packageMember.remotePath = packageDirectory.remotePath + "/" + packageMember.name
        Self.dbManager.addItemMetadata(packageDirectory.toNKFile().toItemMetadata())
        var packageMemberMetadata = packageMember.toNKFile().toItemMetadata()
        packageMemberMetadata.deleted = true
        Self.dbManager.addItemMetadata(packageMemberMetadata)
        let ordinaryChild = directory.children[0]
        var ordinaryMetadata = ordinaryChild.toNKFile().toItemMetadata()
        ordinaryMetadata.deleted = true
        ordinaryMetadata.keepDownloaded = true
        Self.dbManager.addItemMetadata(ordinaryMetadata)
        let before = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: ordinaryChild.identifier))
        let deletedPackage = makeDirectoryChild(of: directory)
        deletedPackage.name += ".app"
        deletedPackage.remotePath += ".app"
        let deletedMember = deletedPackage.children[0]
        deletedMember.remotePath = deletedPackage.remotePath + "/" + deletedMember.name
        var deletedPackageMetadata = deletedPackage.toNKFile().toItemMetadata()
        deletedPackageMetadata.deleted = true
        Self.dbManager.addItemMetadata(deletedPackageMetadata)
        var deletedMemberMetadata = deletedMember.toNKFile().toItemMetadata()
        deletedMemberMetadata.deleted = true
        Self.dbManager.addItemMetadata(deletedMemberMetadata)
        remoteInterface.enumerateErrorBySuffix[deletedPackage.name] = NKError(errorCode: 503, errorDescription: "Excluded package must not be enumerated")
        defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }

        let (url, fetchedItem, error) = await item.fetchContents(dbManager: Self.dbManager)

        XCTAssertNil(error)
        XCTAssertTrue(try XCTUnwrap(fetchedItem).isDownloaded)
        let localPath = try XCTUnwrap(url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: localPath.appendingPathComponent(ordinaryChild.name).path))
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: ordinaryChild.identifier), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: localPath.appendingPathComponent(deletedPackage.name).path))
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: deletedPackage.identifier), deletedPackageMetadata)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: deletedMember.identifier), deletedMemberMetadata)
        XCTAssertEqual(try Data(contentsOf: localPath.appendingPathComponent(packageDirectory.name).appendingPathComponent(packageMember.name)), packageMember.data)
        XCTAssertFalse(try XCTUnwrap(Self.dbManager.itemMetadata(ocId: packageMember.identifier)).deleted)
        XCTAssertTrue(try XCTUnwrap(Self.dbManager.itemMetadata(ocId: packageMember.identifier)).downloaded)
    }

    func testPackageFetchRestoresDeletedChildAndPreservesLocalState() async throws {
        let errorCodes: [Int?] = [nil, 503, NSURLErrorCancelled]
        for contentType in [UTType.bundle, .package] {
            for errorCode in errorCodes {
                let (item, remoteInterface, directory) = makePackageFetchItem(contentType: contentType)
                let child = directory.children[0]
                let childIdentifier = child.identifier
                var metadata = child.toNKFile().toItemMetadata()
                metadata.deleted = true
                metadata.keepDownloaded = true
                metadata.lockToken = "local-lock"
                metadata.fileProviderContentVersion = "previous-content-version"
                metadata.sessionError = "previous-error"
                Self.dbManager.addItemMetadata(metadata)
                let progress = Progress()
                remoteInterface.downloadHandler = {
                    XCTAssertEqual(Self.dbManager.itemMetadata(ocId: childIdentifier)?.deleted, true)
                    if errorCode == NSURLErrorCancelled {
                        progress.cancel()
                    } else if let errorCode {
                        remoteInterface.downloadError = NKError(errorCode: errorCode, errorDescription: "Child download failed")
                    }
                }
                defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }

                let (url, fetchedItem, error) = await item.fetchContents(progress: progress, dbManager: Self.dbManager)

                if let errorCode {
                    XCTAssertNil(url)
                    XCTAssertNil(fetchedItem)
                    if errorCode == NSURLErrorCancelled {
                        XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
                    } else {
                        XCTAssertEqual((error as? NSFileProviderError)?.code, .serverUnreachable)
                    }
                    XCTAssertEqual(remoteInterface.downloadOperationCount, 1)
                    XCTAssertEqual(remoteInterface.downloadDestinationURL?.lastPathComponent, child.name)
                    let localDirectory = try XCTUnwrap(directoryDownloadDestination(remoteInterface: remoteInterface))
                    XCTAssertFalse(FileManager.default.fileExists(atPath: localDirectory.path))
                } else {
                    XCTAssertNil(error)
                    XCTAssertEqual(try XCTUnwrap(fetchedItem).itemIdentifier, item.itemIdentifier)
                    let localPath = try XCTUnwrap(url)
                    XCTAssertEqual(remoteInterface.downloadOperationCount, directory.children.count)
                    for child in directory.children {
                        XCTAssertEqual(try Data(contentsOf: localPath.appendingPathComponent(child.name)), child.data)
                        XCTAssertTrue(try XCTUnwrap(Self.dbManager.itemMetadata(ocId: child.identifier)).downloaded)
                    }
                }
                let restored = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: child.identifier))
                XCTAssertEqual(restored.deleted, errorCode != nil)
                XCTAssertTrue(restored.keepDownloaded)
                XCTAssertEqual(restored.lockToken, "local-lock")
                XCTAssertEqual(restored.fileProviderContentVersion, "previous-content-version")
                XCTAssertEqual(restored.status, Status.normal.rawValue)
                XCTAssertEqual(restored.downloaded, errorCode == nil)
                XCTAssertEqual(restored.sessionError, errorCode == nil ? "" : "previous-error")
            }
        }
    }

    /// A completely downloaded package records every entry with the etag of the listing it came from, as the base of its next modification.
    func testPackageFetchRecordsBundleBase() async throws {
        let (item, remoteInterface, directory) = makePackageFetchItem()
        let nested = makeDirectoryChild(of: directory)
        for child in directory.children {
            child.versionIdentifier = "etag-" + child.name
        }
        defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }

        let (_, _, error) = await item.fetchContents(dbManager: Self.dbManager)

        XCTAssertNil(error)
        let base = try XCTUnwrap(Self.dbManager.bundleSyncBase(ocId: item.itemIdentifier.rawValue))
        XCTAssertEqual(Set(base.keys), ["", "first.txt", "second.txt", "third.txt", nested.name, nested.name + "/nested.txt"])
        XCTAssertEqual(base["first.txt"]?.etag, "etag-first.txt")
        XCTAssertEqual(base["first.txt"]?.size, Int64("first.txt".utf8.count))
        XCTAssertEqual(base[nested.name]?.directory, true)
        XCTAssertFalse(base[""]?.etag.isEmpty ?? true)
        XCTAssertEqual(base[""]?.size, FilesDatabaseManager.bundleBaseTrusted)
    }

    /// After an ordinary download, a change that rewrites every file of the package is uploaded without a conflict.
    func testPackageFetchThenRewriteOfEveryFileIsUploaded() async throws {
        let (item, remoteInterface, directory) = makePackageFetchItem()
        defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }

        let (url, fetchedItem, error) = await item.fetchContents(dbManager: Self.dbManager)

        XCTAssertNil(error)
        let localUrl = try XCTUnwrap(url)
        for child in directory.children {
            try Data("rewritten".utf8).write(to: localUrl.appendingPathComponent(child.name))
        }
        let packageItem = try XCTUnwrap(fetchedItem)

        let (_, modifyError) = await packageItem.modify(itemTarget: packageItem, changedFields: [.contents], contents: localUrl, dbManager: Self.dbManager)

        XCTAssertNil(modifyError)
        XCTAssertEqual(remoteInterface.uploadOperationCount, directory.children.count)
        XCTAssertFalse(rootItem.children.contains { $0.name.contains("conflicted copy") })
    }

    /// A download requested after a second conflict on an unconfirmed download is trusted, which ends a chain of conflicts.
    func testPackageFetchAfterRepeatedConflictIsTrusted() async {
        let (item, remoteInterface, _) = makePackageFetchItem()
        defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }
        Self.dbManager.setBundleSyncBaseEntry(ocId: item.itemIdentifier.rawValue, path: "", entry: ("earlier-version", true, FilesDatabaseManager.bundleBaseAwaitingDownloadAfterRepeatedConflict, 0))

        let (_, _, error) = await item.fetchContents(dbManager: Self.dbManager)

        XCTAssertNil(error)
        XCTAssertEqual(Self.dbManager.bundleSyncBase(ocId: item.itemIdentifier.rawValue)?[""]?.size, FilesDatabaseManager.bundleBaseTrusted)
    }

    /// A download requested after a conflict stays unconfirmed, so a local bundle which does not hold it is a conflict.
    func testPackageFetchAfterConflictIsUnconfirmed() async throws {
        let (item, remoteInterface, directory) = makePackageFetchItem()
        defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }
        Self.dbManager.setBundleSyncBaseEntry(ocId: item.itemIdentifier.rawValue, path: "", entry: ("earlier-version", true, FilesDatabaseManager.bundleBaseAwaitingDownloadAfterConflict, 0))

        let (url, fetchedItem, error) = await item.fetchContents(dbManager: Self.dbManager)

        XCTAssertNil(error)
        XCTAssertEqual(Self.dbManager.bundleSyncBase(ocId: item.itemIdentifier.rawValue)?[""]?.size, FilesDatabaseManager.bundleBaseUnconfirmedDownload)
        let localUrl = try XCTUnwrap(url)
        for child in directory.children {
            try Data("older".utf8).write(to: localUrl.appendingPathComponent(child.name))
        }
        let packageItem = try XCTUnwrap(fetchedItem)

        let (_, modifyError) = await packageItem.modify(itemTarget: packageItem, changedFields: [.contents], contents: localUrl, dbManager: Self.dbManager)

        XCTAssertNil(modifyError)
        XCTAssertTrue(rootItem.children.contains { $0.name.contains("conflicted copy") })
        XCTAssertEqual(directory.children.first?.data, Data(directory.children.first?.name.utf8 ?? "".utf8))
    }

    /// After a package download, changing one member uploads only that member.
    func testPackageFetchThenSingleChangeUploadsOnlyThatFile() async throws {
        let (item, remoteInterface, directory) = makePackageFetchItem()
        defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }

        let (url, fetchedItem, error) = await item.fetchContents(dbManager: Self.dbManager)

        XCTAssertNil(error)
        let localUrl = try XCTUnwrap(url)
        try Data("changed".utf8).write(to: localUrl.appendingPathComponent("first.txt"))
        let packageItem = try XCTUnwrap(fetchedItem)

        let (_, modifyError) = await packageItem.modify(itemTarget: packageItem, changedFields: [.contents], contents: localUrl, dbManager: Self.dbManager)

        XCTAssertNil(modifyError)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 1)
        XCTAssertEqual(directory.children.first { $0.name == "first.txt" }?.data, Data("changed".utf8))
    }

    /// A package which changes on the server during its download records no entries, so its next modification keeps both versions, but its own row, so it still counts as one unit.
    func testPackageChangedDuringFetchRecordsNoEntries() async {
        let (item, remoteInterface, directory) = makePackageFetchItem()
        defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }
        let packageName = directory.name
        remoteInterface.downloadCompletionHandler = {
            remoteInterface.rootItem?.children.first { $0.name == packageName }?.versionIdentifier = "changed-during-download"
        }

        let (_, _, error) = await item.fetchContents(dbManager: Self.dbManager)

        XCTAssertNil(error)
        XCTAssertEqual(Self.dbManager.bundleSyncBase(ocId: item.itemIdentifier.rawValue)?.keys.sorted(), [""])
    }

    /// A check of the package which races a newer write of its row is read again instead of being taken for a change of the package.
    func testPackageFetchRecordsEntriesWhenItsCheckRacesANewerWrite() async {
        let (item, remoteInterface, directory) = makePackageFetchItem()
        defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }
        let dbManager = Self.dbManager
        let packageIdentifier = directory.identifier
        let packagePath = directory.remotePath
        let downloaded = OSAllocatedUnfairLock(initialState: false)
        let checkInFlight = OSAllocatedUnfairLock(initialState: false)
        let racedReads = OSAllocatedUnfairLock(initialState: 0)
        remoteInterface.downloadCompletionHandler = {
            downloaded.withLock { $0 = true }
        }
        remoteInterface.enumerateCallHandler = { remotePath, depth, _, _, _, _, _, _ in
            let readsPackageAlone = depth == .target && remotePath == packagePath
            checkInFlight.withLock { $0 = readsPackageAlone && downloaded.withLock { $0 } }
        }
        remoteInterface.enumerateHandler = {
            // Another write stores the package's row while the check after the download is in flight.
            guard checkInFlight.withLock({ $0 }), racedReads.withLock({ $0 }) == 0, var stored = dbManager.itemMetadata(ocId: packageIdentifier) else {
                return
            }

            racedReads.withLock { $0 += 1 }
            stored.syncTime = Date()
            dbManager.addItemMetadata(stored)
        }

        let (_, _, error) = await item.fetchContents(dbManager: dbManager)

        XCTAssertNil(error)
        XCTAssertEqual(racedReads.withLock { $0 }, 1)
        XCTAssertGreaterThan(dbManager.bundleSyncBase(ocId: item.itemIdentifier.rawValue)?.count ?? 0, 1, "The package's entries are recorded.")
    }

    /// A plain folder download records no bundle base.
    func testFolderFetchRecordsNoBundleBase() async {
        let (item, remoteInterface, _) = makeFetchItem(directory: true)
        defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }

        let (_, _, error) = await item.fetchContents(dbManager: Self.dbManager)

        XCTAssertNil(error)
        XCTAssertEqual(Self.dbManager.bundleSyncBase(ocId: item.itemIdentifier.rawValue)?.isEmpty, true)
    }

    func testPackageFetchRestoresDeletedDirectoryAndItsDescendants() async throws {
        let (item, remoteInterface, directory) = makePackageFetchItem()
        let deletedDirectory = makeDirectoryChild(of: directory)
        let descendant = deletedDirectory.children[0]
        var metadata = deletedDirectory.toNKFile().toItemMetadata()
        metadata.deleted = true
        metadata.keepDownloaded = true
        metadata.fileProviderContentVersion = "previous-directory-version"
        Self.dbManager.addItemMetadata(metadata)
        var descendantMetadata = descendant.toNKFile().toItemMetadata()
        descendantMetadata.deleted = true
        descendantMetadata.status = Status.downloadError.rawValue
        Self.dbManager.addItemMetadata(descendantMetadata)
        let listedVersion = "updated-directory-version"
        remoteInterface.enumerateCallHandler = { path, _, _, _, _, _, _, _ in
            if path == deletedDirectory.remotePath {
                deletedDirectory.versionIdentifier = listedVersion
            }
        }
        defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }

        let (url, fetchedItem, error) = await item.fetchContents(dbManager: Self.dbManager)

        XCTAssertNil(error)
        XCTAssertTrue(try XCTUnwrap(fetchedItem).isDownloaded)
        let localPath = try XCTUnwrap(url)
        XCTAssertEqual(remoteInterface.downloadOperationCount, directory.children.count)
        for child in directory.children where !child.directory {
            XCTAssertEqual(try Data(contentsOf: localPath.appendingPathComponent(child.name)), child.data)
        }
        XCTAssertEqual(try Data(contentsOf: localPath.appendingPathComponent(deletedDirectory.name).appendingPathComponent(descendant.name)), descendant.data)
        let restoredDirectory = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: deletedDirectory.identifier))
        XCTAssertFalse(restoredDirectory.deleted)
        XCTAssertTrue(restoredDirectory.downloaded)
        XCTAssertTrue(restoredDirectory.keepDownloaded)
        XCTAssertEqual(restoredDirectory.etag, listedVersion)
        XCTAssertNil(restoredDirectory.fileProviderContentVersion)
        let restoredDescendant = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: descendant.identifier))
        XCTAssertFalse(restoredDescendant.deleted)
        XCTAssertTrue(restoredDescendant.downloaded)
        XCTAssertEqual(restoredDescendant.status, Status.normal.rawValue)
    }

    func testReappearingExcludedPackageDownloadsAllMembers() async throws {
        let (_, remoteInterface, directory) = makeFetchItem(directory: true)
        directory.name += ".app"
        directory.remotePath += ".app"
        for child in directory.children {
            child.remotePath = directory.remotePath + "/" + child.name
        }
        var packageMetadata = directory.toItemMetadata(account: Self.account)
        packageMetadata.contentType = UTType.bundle.identifier
        Self.dbManager.addItemMetadata(packageMetadata)
        for child in directory.children {
            Self.dbManager.addItemMetadata(child.toNKFile().toItemMetadata())
        }
        let package = Item(
            metadata: packageMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        let (modified, modificationError) = try await package.modify(
            itemTarget: package,
            changedFields: [.contents],
            contents: LocalBundleFixture.make(named: directory.name, withSymbolicLink: true),
            dbManager: Self.dbManager
        )
        XCTAssertNotNil(modified)
        XCTAssertEqual((modificationError as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertTrue(Self.dbManager.isItemExcludedFromSync(ocId: directory.identifier))

        let deletionError = await package.delete(dbManager: Self.dbManager)

        XCTAssertNil(deletionError)
        XCTAssertFalse(Self.dbManager.isItemExcludedFromSync(ocId: directory.identifier))
        XCTAssertTrue(try XCTUnwrap(Self.dbManager.itemMetadata(ocId: directory.identifier)).deleted)
        for child in directory.children {
            XCTAssertTrue(try XCTUnwrap(Self.dbManager.itemMetadata(ocId: child.identifier)).deleted)
        }
        XCTAssertTrue(rootItem.children.contains { $0.identifier == directory.identifier })
        directory.versionIdentifier = "changed-after-exclusion"
        let read = await Enumerator.readServerUrl(rootItem.remotePath, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())
        XCTAssertNil(read.error)
        let restoredMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: directory.identifier))
        XCTAssertFalse(restoredMetadata.deleted)
        for child in directory.children {
            XCTAssertTrue(try XCTUnwrap(Self.dbManager.itemMetadata(ocId: child.identifier)).deleted)
        }
        let restoredPackage = Item(
            metadata: restoredMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )
        XCTAssertTrue(restoredPackage.isBundleOrPackage)
        defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }

        let (url, fetchedItem, error) = await restoredPackage.fetchContents(dbManager: Self.dbManager)

        XCTAssertNil(error)
        XCTAssertTrue(try XCTUnwrap(fetchedItem).isDownloaded)
        let localPath = try XCTUnwrap(url)
        defer { try? FileManager.default.removeItem(at: localPath) }
        XCTAssertEqual(remoteInterface.downloadOperationCount, directory.children.count)
        for child in directory.children {
            XCTAssertEqual(try Data(contentsOf: localPath.appendingPathComponent(child.name)), child.data)
            let restored = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: child.identifier))
            XCTAssertFalse(restored.deleted)
            XCTAssertTrue(restored.downloaded)
        }
    }

    func testFetchUsesCurrentPathWhenItemSnapshotPredatesRename() async throws {
        for directory in [false, true] {
            let (item, remoteInterface, remoteItem) = makeFetchItem(directory: directory)
            remoteItem.name = "renamed-" + remoteItem.name
            remoteItem.remotePath = Self.account.davFilesUrl + "/" + remoteItem.name
            for child in remoteItem.children {
                child.remotePath = remoteItem.remotePath + "/" + child.name
            }
            Self.dbManager.addItemMetadata(remoteItem.toItemMetadata(account: Self.account))
            defer {
                if directory {
                    removeDownloadedDirectory(remoteInterface: remoteInterface)
                } else {
                    removeDownloadedContents(remoteInterface: remoteInterface)
                }
            }

            let (url, fetchedItem, error) = await item.fetchContents(dbManager: Self.dbManager)

            XCTAssertNil(error)
            XCTAssertEqual(try XCTUnwrap(fetchedItem).filename, remoteItem.name)
            let destination = try XCTUnwrap(url)
            if directory {
                for child in remoteItem.children {
                    XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(child.name)), child.data)
                }
            } else {
                XCTAssertEqual(try Data(contentsOf: destination), remoteItem.data)
            }
        }
    }

    func testFetchUsesCurrentPackageClassificationWhenItemSnapshotPredatesRename() async throws {
        for startsAsPackage in [true, false] {
            let (item, remoteInterface, directory) = makeFetchItem(directory: true, directorySuffix: startsAsPackage ? ".app" : "")
            XCTAssertEqual(item.isBundleOrPackage, startsAsPackage)

            let child = directory.children[0]
            var tombstone = child.toNKFile().toItemMetadata()
            tombstone.deleted = true
            Self.dbManager.addItemMetadata(tombstone)
            defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }

            directory.name = startsAsPackage ? directory.identifier : directory.identifier + ".app"
            directory.remotePath = Self.account.davFilesUrl + "/" + directory.name
            for child in directory.children {
                child.remotePath = directory.remotePath + "/" + child.name
            }
            let rename = await Enumerator.readServerUrl(
                Self.account.davFilesUrl,
                account: Self.account,
                remoteInterface: remoteInterface,
                dbManager: Self.dbManager,
                log: FileProviderLogMock()
            )
            XCTAssertNil(rename.error)
            XCTAssertEqual(Self.dbManager.itemMetadata(ocId: directory.identifier)?.fileName, directory.name)
            XCTAssertEqual(Self.dbManager.itemMetadata(ocId: child.identifier)?.serverUrl, directory.remotePath)
            XCTAssertEqual(Self.dbManager.itemMetadata(ocId: child.identifier)?.deleted, true)

            let (url, fetchedItem, error) = await item.fetchContents(dbManager: Self.dbManager)

            XCTAssertNil(error)
            XCTAssertEqual(fetchedItem?.filename, directory.name)
            XCTAssertEqual(fetchedItem?.isBundleOrPackage, !startsAsPackage)
            let destination = try XCTUnwrap(url).appendingPathComponent(child.name)
            let childMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: child.identifier))
            XCTAssertEqual(childMetadata.deleted, startsAsPackage)
            XCTAssertEqual(childMetadata.downloaded, !startsAsPackage)
            if startsAsPackage {
                XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
            } else {
                XCTAssertEqual(try Data(contentsOf: destination), child.data)
            }
        }
    }

    func testPackageRenameDuringFetchKeepsDeletedMemberDeleted() async throws {
        for renameDuringListing in [true, false] {
            let (item, remoteInterface, directory) = makeFetchItem(directory: true, directorySuffix: ".app")
            let child = try XCTUnwrap(directory.children.first)
            directory.children = [child]
            var tombstone = child.toNKFile().toItemMetadata()
            tombstone.deleted = true
            Self.dbManager.addItemMetadata(tombstone)
            defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }

            let directoryId = directory.identifier
            let parentPath = Self.account.davFilesUrl
            let ordinaryFolderName = directoryId
            if renameDuringListing {
                remoteInterface.enumerateHandler = {
                    do {
                        // Move the package after the old listing is saved, before staging its members.
                        try await Self.dbManager.renameDirectoryAfterNextTransactionForTesting(
                            ocId: directoryId,
                            newServerUrl: parentPath,
                            newFileName: ordinaryFolderName
                        )
                    } catch {
                        XCTFail("Could not schedule the directory rename. \(error)")
                    }
                }
            } else {
                remoteInterface.downloadHandler = {
                    XCTAssertNotNil(Self.dbManager.renameDirectoryAndPropagateToChildren(
                        ocId: directoryId,
                        newServerUrl: parentPath,
                        newFileName: ordinaryFolderName
                    ))
                }
            }

            let (url, fetchedItem, error) = await item.fetchContents(dbManager: Self.dbManager)

            XCTAssertNil(url)
            XCTAssertNil(fetchedItem)
            XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
            XCTAssertEqual(remoteInterface.downloadOperationCount, renameDuringListing ? 0 : 1)
            let stored = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: child.identifier))
            XCTAssertEqual(stored.serverUrl, parentPath + "/" + ordinaryFolderName)
            XCTAssertTrue(stored.deleted)
        }
    }

    func testDirectoryAndPackageFetchRetryRenamedMemberUsingServerListing() async throws {
        for (package, versionChanged) in [(false, false), (false, true), (true, false), (true, true)] {
            let (item, remoteInterface, directory) = package ? makePackageFetchItem() : makeFetchItem(directory: true)
            XCTAssertEqual(item.isBundleOrPackage, package)
            let child = directory.children[0]
            let originalName = child.name
            remoteInterface.downloadError = NKError(errorCode: 503, errorDescription: "First attempt failed")
            defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }
            let (failedURL, _, failure) = await item.fetchContents(dbManager: Self.dbManager)
            XCTAssertNil(failedURL)
            XCTAssertEqual((failure as? NSFileProviderError)?.code, .serverUnreachable)
            let failedMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: child.identifier))
            XCTAssertEqual(failedMetadata.status, Status.downloadError.rawValue)
            XCTAssertEqual(failedMetadata.fileName, originalName)
            var localMetadata = failedMetadata
            localMetadata.keepDownloaded = true
            localMetadata.visitedDirectory = true
            localMetadata.lockToken = "local-token"
            localMetadata.fileProviderContentVersion = "previous-local-version"
            Self.dbManager.addItemMetadata(localMetadata)
            child.name = "renamed.txt"
            child.remotePath = directory.remotePath + "/" + child.name
            if versionChanged {
                child.versionIdentifier = "renamed-version"
                child.data = Data("New remote contents".utf8)
                child.modificationDate = Date(timeIntervalSince1970: 1_750_000_000)
            }
            directory.versionIdentifier = "retried-directory-version"
            let childIdentifier = child.identifier
            let renamedName = child.name
            remoteInterface.downloadError = nil
            remoteInterface.downloadHandler = {
                if remoteInterface.downloadOperationCount == 2 {
                    XCTAssertEqual(Self.dbManager.itemMetadata(ocId: childIdentifier)?.fileName, originalName)
                    XCTAssertEqual(remoteInterface.downloadDestinationURL?.lastPathComponent, renamedName)
                }
            }

            let (url, fetchedItem, error) = await item.fetchContents(dbManager: Self.dbManager)

            XCTAssertNil(error)
            XCTAssertTrue(try XCTUnwrap(fetchedItem).isDownloaded)
            let localPath = try XCTUnwrap(url)
            XCTAssertFalse(FileManager.default.fileExists(atPath: localPath.appendingPathComponent(originalName).path))
            XCTAssertEqual(remoteInterface.downloadOperationCount, 1 + directory.children.count)
            let completedChild = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: child.identifier))
            XCTAssertEqual(completedChild.etag, child.versionIdentifier)
            XCTAssertEqual(completedChild.size, child.size)
            XCTAssertEqual(completedChild.date, child.modificationDate)
            XCTAssertEqual(completedChild.fileName, child.name)
            XCTAssertEqual(completedChild.fileNameView, child.name)
            XCTAssertEqual(completedChild.serverUrl, directory.remotePath)
            XCTAssertTrue(completedChild.keepDownloaded)
            XCTAssertTrue(completedChild.visitedDirectory)
            XCTAssertEqual(completedChild.lockToken, localMetadata.lockToken)
            XCTAssertEqual(completedChild.fileProviderContentVersion, versionChanged ? nil : localMetadata.fileProviderContentVersion)
            XCTAssertEqual(Self.dbManager.itemMetadata(account: Self.account.ncKitAccount, locatedAtRemoteUrl: child.remotePath)?.ocId, child.identifier)
            let completedDirectory = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: directory.identifier))
            XCTAssertEqual(completedDirectory.etag, directory.versionIdentifier)
            XCTAssertEqual(try XCTUnwrap(fetchedItem).itemVersion.contentVersion, Data(directory.versionIdentifier.utf8))
            XCTAssertEqual(try XCTUnwrap(fetchedItem).isBundleOrPackage, package)
            for child in directory.children {
                XCTAssertEqual(try Data(contentsOf: localPath.appendingPathComponent(child.name)), child.data)
            }
        }
    }

    func testFileAndDirectoryFetchWaitForActiveChildModification() async throws {
        for isDirectory in [false, true] {
            let (item, remoteInterface, remoteItem) = makeFetchItem(directory: isDirectory)
            let child = try XCTUnwrap(isDirectory ? remoteItem.children.first : remoteItem)
            let original = child.toNKFile().toItemMetadata()
            let itemId = child.identifier
            let dbManager = Self.dbManager
            dbManager.addItemMetadata(original)
            defer {
                if isDirectory {
                    removeDownloadedDirectory(remoteInterface: remoteInterface)
                } else {
                    removeDownloadedContents(remoteInterface: remoteInterface)
                }
            }

            do {
                XCTAssertTrue(dbManager.beginItemModification(ocId: itemId))
                defer { dbManager.endItemModification(ocId: itemId) }
                let activeUpload = try XCTUnwrap(dbManager.setStatusForItemMetadata(original, status: .uploading))

                let (url, _, error) = await item.fetchContents(dbManager: dbManager)

                XCTAssertNil(url)
                XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
                XCTAssertEqual(dbManager.itemMetadata(ocId: itemId), activeUpload)
            }

            let abandonedUpload = try XCTUnwrap(dbManager.itemMetadata(ocId: itemId))
            let childName = child.name
            remoteInterface.downloadHandler = { [weak remoteInterface] in
                if isDirectory, remoteInterface?.downloadDestinationURL?.lastPathComponent != childName {
                    return
                }
                let started = dbManager.beginItemModification(ocId: itemId)
                XCTAssertFalse(started)
                if started {
                    dbManager.endItemModification(ocId: itemId)
                }
            }
            let (url, _, error) = await item.fetchContents(dbManager: dbManager)

            XCTAssertNotNil(url)
            XCTAssertNil(error)
            XCTAssertEqual(dbManager.itemMetadata(ocId: itemId), abandonedUpload)
        }
    }

    func testEditCanRetryAfterParentFetchReleasesChild() async throws {
        let (parent, downloadRemote, directory) = makeFetchItem(directory: true)
        let child = try XCTUnwrap(directory.children.first)
        let dbManager = Self.dbManager
        let original = child.toNKFile().toItemMetadata()
        dbManager.addItemMetadata(original)
        defer { removeDownloadedDirectory(remoteInterface: downloadRemote) }

        let editRemote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let item = Item(
            metadata: original,
            parentItemIdentifier: parent.itemIdentifier,
            account: Self.account,
            remoteInterface: editRemote,
            dbManager: dbManager
        )
        let newName = "renamed.txt"
        var renamed = original
        renamed.apply(fileName: newName)
        let target = Item(
            metadata: renamed,
            parentItemIdentifier: parent.itemIdentifier,
            account: Self.account,
            remoteInterface: editRemote,
            dbManager: dbManager
        )

        let attempted = expectation(description: "Edit attempted during child download")
        let childName = child.name
        downloadRemote.downloadHandler = { [weak downloadRemote] in
            guard downloadRemote?.downloadDestinationURL?.lastPathComponent == childName else { return }
            let (modified, error) = await item.modify(
                itemTarget: target,
                changedFields: [.filename],
                contents: nil,
                dbManager: dbManager
            )
            XCTAssertNil(modified)
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteUnknown)
            XCTAssertNil(editRemote.lastMoveRemotePathSource)
            attempted.fulfill()
        }

        let (url, _, fetchError) = await parent.fetchContents(dbManager: dbManager)
        XCTAssertNotNil(url)
        XCTAssertNil(fetchError)
        await fulfillment(of: [attempted], timeout: TimeInterval(asyncTestTimeout.components.seconds))

        let (modified, retryError) = await item.modify(
            itemTarget: target,
            changedFields: [.filename],
            contents: nil,
            dbManager: dbManager
        )
        XCTAssertNil(retryError)
        XCTAssertEqual(modified?.filename, newName)
        XCTAssertEqual(child.name, newName)
    }

    func testDirectoryFetchRetriesAListingOvertakenByAnUpload() async throws {
        try await assertDirectoryFetchRetriesListingAfterUpload(directoryMoves: false)
    }

    func testDirectoryFetchDoesNotReportDeletionIfFolderMovesBeforeListingRetry() async throws {
        try await assertDirectoryFetchRetriesListingAfterUpload(directoryMoves: true)
    }

    private func assertDirectoryFetchRetriesListingAfterUpload(directoryMoves: Bool) async throws {
        let (item, remoteInterface, directory) = makeFetchItem(directory: true)
        let child = try XCTUnwrap(directory.children.first)
        let original = child.toNKFile().toItemMetadata()
        let dbManager = Self.dbManager
        dbManager.addItemMetadata(original)
        let attempt = try XCTUnwrap(dbManager.setStatusForItemMetadata(original, status: .uploading))
        let newBytes = Data("Newer contents".utf8)
        let newETag = "newer-etag"
        let originalDirectoryPath = directory.remotePath
        let directoryIdentifier = directory.identifier
        remoteInterface.enumerateHandler = { [weak remoteInterface] in
            guard let remoteInterface else { return }
            if remoteInterface.readOperationCount == 1 {
                let completed = dbManager.recordSuccessfulUpload(
                    attempt,
                    remotePath: original.remotePath(),
                    uploadedOcId: original.ocId,
                    etag: newETag,
                    modificationDate: Date(),
                    size: Int64(newBytes.count)
                )
                XCTAssertEqual(completed?.etag, newETag)
            } else if directoryMoves {
                let (_, _, moveError) = await remoteInterface.move(
                    remotePathSource: originalDirectoryPath,
                    remotePathDestination: originalDirectoryPath + "-moved",
                    account: Self.account
                )
                XCTAssertEqual(moveError, .success)
            } else {
                guard let listedDirectory = remoteInterface.rootItem?.children.first(where: { $0.identifier == directoryIdentifier }),
                      let listedChild = listedDirectory.children.first(where: { $0.identifier == original.ocId })
                else {
                    XCTFail("Could not find the uploaded child in the refreshed listing")
                    return
                }
                listedChild.versionIdentifier = newETag
                listedChild.data = newBytes
            }
        }
        defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }

        let (url, _, error) = await item.fetchContents(dbManager: dbManager)

        XCTAssertEqual(remoteInterface.readOperationCount, 2)
        XCTAssertEqual(dbManager.itemMetadata(ocId: child.identifier)?.etag, newETag)
        if directoryMoves {
            XCTAssertNil(url)
            XCTAssertEqual((error as? CocoaError)?.code, .fileReadUnknown)
            XCTAssertEqual(remoteInterface.downloadOperationCount, 0)
        } else {
            XCTAssertNil(error)
            let contents = try XCTUnwrap(url).appendingPathComponent(child.name)
            XCTAssertEqual(try Data(contentsOf: contents), newBytes)
        }
    }

    func testDirectoryFetchRefreshesAliasTypeWhenChildVersionChanges() async throws {
        let (item, remoteInterface, directory) = makeFetchItem(directory: true)
        let changed = directory.children[0]
        let unchanged = directory.children[1]
        let updatedAlias = directory.children[2]
        let aliasContents = Data("book".utf8)
        for child in [changed, unchanged, updatedAlias] {
            child.data = aliasContents
            var metadata = child.toNKFile().toItemMetadata()
            XCTAssertTrue(metadata.contentType.isEmpty)
            metadata.contentType = UTType.aliasFile.identifier
            metadata.status = Status.downloadError.rawValue
            Self.dbManager.addItemMetadata(metadata)
        }
        changed.versionIdentifier = "ordinary-file-version"
        changed.data = Data("Ordinary file contents".utf8)
        updatedAlias.versionIdentifier = "updated-alias-version"
        let updatedAliasContents = aliasContents + Data("New bookmark data".utf8)
        updatedAlias.data = updatedAliasContents
        defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }

        let (url, _, error) = await item.fetchContents(dbManager: Self.dbManager)

        XCTAssertNil(error)
        let destination = try XCTUnwrap(url)
        let changedPath = destination.appendingPathComponent(changed.name)
        XCTAssertEqual(try Data(contentsOf: changedPath), changed.data)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(unchanged.name)), aliasContents)
        let changedMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: changed.identifier))
        XCTAssertTrue(changedMetadata.downloaded)
        XCTAssertEqual(changedMetadata.etag, changed.versionIdentifier)
        XCTAssertEqual(Item.contentType(for: changedMetadata), try XCTUnwrap(UTType(filenameExtension: changedPath.pathExtension)))
        let unchangedMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: unchanged.identifier))
        XCTAssertTrue(unchangedMetadata.downloaded)
        XCTAssertEqual(unchangedMetadata.etag, unchanged.versionIdentifier)
        XCTAssertEqual(Item.contentType(for: unchangedMetadata), UTType.aliasFile)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(updatedAlias.name)), updatedAliasContents)
        let updatedAliasMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: updatedAlias.identifier))
        XCTAssertTrue(updatedAliasMetadata.downloaded)
        XCTAssertEqual(updatedAliasMetadata.etag, updatedAlias.versionIdentifier)
        XCTAssertEqual(Item.contentType(for: updatedAliasMetadata), UTType.aliasFile)
    }

    func testDirectoryFetchFinishesNestedDirectoryState() async throws {
        let errorCodes: [Int?] = [nil, 503, NSURLErrorCancelled]
        for errorCode in errorCodes {
            let (item, remoteInterface, directory) = makeFetchItem(directory: true)
            let nestedDirectory = makeDirectoryChild(of: directory)
            let descendant = nestedDirectory.children[0]
            let nestedDirectoryIdentifier = nestedDirectory.identifier
            let descendantName = descendant.name
            var metadata = nestedDirectory.toNKFile().toItemMetadata()
            metadata.keepDownloaded = true
            metadata.lockToken = "local-directory-lock"
            metadata.fileProviderContentVersion = "previous-directory-version"
            Self.dbManager.addItemMetadata(metadata)
            let progress = Progress()
            let dbManager = Self.dbManager
            remoteInterface.downloadHandler = {
                guard remoteInterface.downloadDestinationURL?.lastPathComponent == descendantName else { return }
                XCTAssertEqual(dbManager.itemMetadata(ocId: nestedDirectoryIdentifier)?.status, Status.downloading.rawValue)
                XCTAssertEqual(dbManager.itemMetadata(ocId: nestedDirectoryIdentifier)?.downloaded, false)
                if errorCode == NSURLErrorCancelled {
                    progress.cancel()
                } else if let errorCode {
                    remoteInterface.downloadError = NKError(errorCode: errorCode, errorDescription: "Nested download failed")
                }
            }
            defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }

            let (url, fetchedItem, error) = await item.fetchContents(progress: progress, dbManager: dbManager)

            if errorCode == NSURLErrorCancelled {
                XCTAssertNil(url)
                XCTAssertNil(fetchedItem)
                XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
            } else if errorCode != nil {
                XCTAssertNil(url)
                XCTAssertNil(fetchedItem)
                XCTAssertEqual((error as? NSFileProviderError)?.code, .serverUnreachable)
            } else {
                XCTAssertNil(error)
                XCTAssertTrue(try XCTUnwrap(fetchedItem).isDownloaded)
                let nestedPath = try XCTUnwrap(url).appendingPathComponent(nestedDirectory.name)
                XCTAssertEqual(try Data(contentsOf: nestedPath.appendingPathComponent(descendant.name)), descendant.data)
            }
            XCTAssertEqual(remoteInterface.downloadOperationCount, directory.children.count)
            let finished = try XCTUnwrap(dbManager.itemMetadata(ocId: nestedDirectory.identifier))
            XCTAssertFalse(finished.deleted)
            XCTAssertEqual(finished.status, Status.normal.rawValue)
            XCTAssertEqual(finished.downloaded, errorCode == nil)
            XCTAssertTrue(finished.keepDownloaded)
            XCTAssertEqual(finished.lockToken, "local-directory-lock")
            XCTAssertEqual(finished.fileProviderContentVersion, "previous-directory-version")
            XCTAssertEqual(finished.sessionError, "")
            for child in directory.children where !child.directory {
                let childMetadata = try XCTUnwrap(dbManager.itemMetadata(ocId: child.identifier))
                XCTAssertEqual(childMetadata.downloaded, errorCode == nil)
                XCTAssertEqual(childMetadata.status, Status.normal.rawValue)
            }
        }
    }

    func testDirectoryFetchPreservesNestedDirectoryDeletedDuringFetch() async throws {
        for deleteDuringEnumeration in [false, true] {
            let (item, remoteInterface, directory) = makeFetchItem(directory: true)
            let nestedDirectory = makeDirectoryChild(of: directory)
            directory.children.swapAt(0, directory.children.count - 1)
            let descendant = nestedDirectory.children[0]
            let nestedDirectoryIdentifier = nestedDirectory.identifier
            let dbManager = Self.dbManager
            let deleteDirectory: @Sendable () -> Void = {
                guard var metadata = dbManager.itemMetadata(ocId: nestedDirectoryIdentifier) else {
                    XCTFail("The nested directory must be registered before deletion")
                    return
                }
                XCTAssertEqual(metadata.status, Status.downloading.rawValue)
                metadata.deleted = true
                dbManager.addItemMetadata(metadata)
            }
            remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
                guard remotePath == nestedDirectory.remotePath else { return }
                XCTAssertTrue(deleteDuringEnumeration, "A queued deleted directory must not be enumerated")
                if deleteDuringEnumeration {
                    deleteDirectory()
                    nestedDirectory.versionIdentifier = "changed-after-deletion"
                }
            }
            if !deleteDuringEnumeration {
                remoteInterface.downloadCompletionHandler = {
                    guard remoteInterface.downloadOperationCount == 1 else { return }
                    deleteDirectory()
                }
            }
            defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }

            let (url, fetchedItem, error) = await item.fetchContents(dbManager: dbManager)
            let localDirectory = try XCTUnwrap(url ?? directoryDownloadDestination(remoteInterface: remoteInterface))

            XCTAssertNil(url)
            XCTAssertNil(fetchedItem)
            XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
            XCTAssertEqual(remoteInterface.downloadOperationCount, directory.children.count - 1)
            let deleted = try XCTUnwrap(dbManager.itemMetadata(ocId: nestedDirectory.identifier))
            XCTAssertTrue(deleted.deleted)
            XCTAssertFalse(deleted.downloaded)
            XCTAssertEqual(deleted.etag, "0")
            let descendantPath = localDirectory.appendingPathComponent(nestedDirectory.name).appendingPathComponent(descendant.name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: descendantPath.path))
        }
    }

    func testDirectoryFetchRejectsChildRemovedAfterEnumeration() async throws {
        for childIsDirectory in [false, true] {
            for removeRow in [false, true] {
                let (item, remoteInterface, directory) = makeFetchItem(directory: true)
                if childIsDirectory {
                    _ = makeDirectoryChild(of: directory)
                    directory.children.swapAt(1, directory.children.count - 1)
                }
                let childIdentifier = directory.children[1].identifier
                defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }
                remoteInterface.downloadCompletionHandler = {
                    guard remoteInterface.downloadOperationCount == 1 else { return }
                    if removeRow {
                        Self.dbManager.removeItemMetadata(ocId: childIdentifier)
                    } else {
                        guard var metadata = Self.dbManager.itemMetadata(ocId: childIdentifier) else {
                            XCTFail("Enumeration must have stored the second child")
                            return
                        }
                        metadata.deleted = true
                        metadata.keepDownloaded = true
                        Self.dbManager.addItemMetadata(metadata)
                    }
                }

                let (url, fetchedItem, error) = await item.fetchContents(dbManager: Self.dbManager)

                XCTAssertNil(url)
                XCTAssertNil(fetchedItem)
                XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
                XCTAssertEqual(remoteInterface.downloadOperationCount, 1)
                if removeRow {
                    XCTAssertNil(Self.dbManager.itemMetadata(ocId: childIdentifier))
                } else {
                    let metadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: childIdentifier))
                    XCTAssertTrue(metadata.deleted)
                    XCTAssertTrue(metadata.keepDownloaded)
                    XCTAssertFalse(metadata.downloaded)
                }
            }
        }
    }

    func testDirectoryFetchRejectsChildDeletedByConcurrentEnumeration() async throws {
        for childIsDirectory in [false, true] {
            let (item, remoteInterface, directory) = makeFetchItem(directory: true)
            let removedChild = childIsDirectory ? makeDirectoryChild(of: directory) : directory.children[0]
            let transferChild = childIsDirectory ? removedChild.children[0] : removedChild
            let transferName = transferChild.name
            let dbManager = Self.dbManager
            let (transferred, transferredContinuation) = AsyncStream<Void>.makeStream()
            let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
            remoteInterface.downloadCompletionHandler = {
                guard remoteInterface.downloadDestinationURL?.lastPathComponent == transferName else { return }
                transferredContinuation.yield(())
                do {
                    _ = try await nextTestValue(from: release)
                } catch {
                    XCTFail("Completed child download was not released: \(error)")
                }
            }
            let task = Task { await item.fetchContents(dbManager: dbManager) }
            defer {
                releaseContinuation.finish()
                transferredContinuation.finish()
                task.cancel()
                removeDownloadedDirectory(remoteInterface: remoteInterface)
            }
            let transferredValue: Void? = try await nextTestValue(from: transferred)
            _ = try XCTUnwrap(transferredValue)
            let localDirectory = try XCTUnwrap(directoryDownloadDestination(remoteInterface: remoteInterface))
            let transferDestination = try XCTUnwrap(remoteInterface.downloadDestinationURL)
            XCTAssertEqual(try Data(contentsOf: transferDestination), transferChild.data)
            XCTAssertEqual(dbManager.itemMetadata(ocId: removedChild.identifier)?.status, Status.downloading.rawValue)
            XCTAssertEqual(dbManager.itemMetadata(ocId: removedChild.identifier)?.deleted, false)
            let completedTransferCount = remoteInterface.downloadOperationCount

            directory.children.removeAll { $0.identifier == removedChild.identifier }
            let read = await Enumerator.readServerUrl(
                directory.remotePath,
                account: Self.account,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                log: FileProviderLogMock()
            )

            XCTAssertNil(read.error)
            XCTAssertTrue(try XCTUnwrap(read.changes).deleted.contains { $0.ocId == removedChild.identifier })
            XCTAssertTrue(try XCTUnwrap(dbManager.itemMetadata(ocId: removedChild.identifier)).deleted)
            XCTAssertFalse(try XCTUnwrap(dbManager.itemMetadata(ocId: directory.identifier)).deleted)
            XCTAssertTrue(rootItem.children.contains { $0.identifier == directory.identifier })
            releaseContinuation.finish()
            let (url, fetchedItem, error) = try await testTaskValue(of: task)

            XCTAssertNil(url)
            XCTAssertNil(fetchedItem)
            XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
            XCTAssertEqual(remoteInterface.downloadOperationCount, completedTransferCount)
            let deleted = try XCTUnwrap(dbManager.itemMetadata(ocId: removedChild.identifier))
            XCTAssertTrue(deleted.deleted)
            XCTAssertFalse(deleted.downloaded)
            XCTAssertFalse(try XCTUnwrap(dbManager.itemMetadata(ocId: directory.identifier)).deleted)
            XCTAssertFalse(FileManager.default.fileExists(atPath: localDirectory.path))
        }
    }

    func testDirectoryFetchPreservesChildMovedDuringTransfer() async throws {
        let (item, remoteInterface, directory) = makeFetchItem(directory: true)
        let destination = makeDirectoryChild(of: rootItem)
        let dbManager = Self.dbManager
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        remoteInterface.downloadHandler = {
            guard remoteInterface.downloadOperationCount == 2 else { return }
            startedContinuation.yield(())
            do {
                _ = try await nextTestValue(from: release)
            } catch is CancellationError {
                // The test can stop the suspended fetch while unwinding.
            } catch {
                XCTFail("Suspended download was not released: \(error)")
            }
        }
        let task = Task { await item.fetchContents(dbManager: dbManager) }
        defer {
            startedContinuation.finish()
            releaseContinuation.finish()
            task.cancel()
            remoteInterface.downloadHandler = nil
            removeDownloadedDirectory(remoteInterface: remoteInterface)
        }
        guard try await nextTestValue(from: started) != nil else {
            throw URLError(.badServerResponse)
        }
        let localDirectory = try XCTUnwrap(directoryDownloadDestination(remoteInterface: remoteInterface))
        // Only the first transfer has written its bytes. Find that child without assuming listing order.
        let movedChild = try XCTUnwrap(directory.children.first {
            FileManager.default.fileExists(atPath: localDirectory.appendingPathComponent($0.name).path)
        })
        let original = try XCTUnwrap(dbManager.itemMetadata(ocId: movedChild.identifier))
        XCTAssertEqual(original.status, Status.downloading.rawValue)
        XCTAssertEqual(original.serverUrl, directory.remotePath)
        XCTAssertFalse(original.downloaded)

        directory.children.removeAll { $0.identifier == movedChild.identifier }
        destination.children.append(movedChild)
        movedChild.parent = destination
        movedChild.name = "moved-" + movedChild.name
        movedChild.remotePath = destination.remotePath + "/" + movedChild.name
        let listing = await Enumerator.readServerUrl(
            destination.remotePath,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            log: FileProviderLogMock()
        )
        XCTAssertNil(listing.error)
        // The child is stored elsewhere, so the listing reports it as moved rather than new.
        XCTAssertTrue(try XCTUnwrap(listing.changes).updated.contains { $0.ocId == movedChild.identifier })
        let moved = try XCTUnwrap(dbManager.itemMetadata(ocId: movedChild.identifier))
        XCTAssertEqual(moved.remotePath(), movedChild.remotePath)
        XCTAssertEqual(moved.etag, movedChild.versionIdentifier)
        XCTAssertFalse(moved.downloaded)

        releaseContinuation.finish()
        let (url, fetchedItem, error) = try await testTaskValue(of: task)

        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
        let stored = try XCTUnwrap(dbManager.itemMetadata(ocId: movedChild.identifier))
        XCTAssertEqual(stored.remotePath(), moved.remotePath())
        XCTAssertEqual(stored.etag, moved.etag)
        XCTAssertEqual(stored.status, Status.normal.rawValue)
        XCTAssertFalse(stored.downloaded)
        XCTAssertEqual(dbManager.itemMetadata(ocId: directory.identifier)?.downloaded, false)
        for child in directory.children {
            XCTAssertEqual(dbManager.itemMetadata(ocId: child.identifier)?.downloaded, false)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: localDirectory.path))
    }

    func testDirectoryFetchReportsMissingRequestedFolder() async {
        let (item, remoteInterface, directory) = makeFetchItem(directory: true)
        rootItem.children.removeAll { $0.identifier == directory.identifier }

        let (url, fetchedItem, error) = await item.fetchContents(dbManager: Self.dbManager)

        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .noSuchItem)
        XCTAssertEqual(remoteInterface.downloadOperationCount, 0)
    }

    func testSupersededDirectoryChildStopsFetchingContents() async throws {
        let (directoryItem, directoryRemoteInterface, directory) = makeFetchItem(directory: true)
        let dbManager = Self.dbManager
        let session = Session(startRequestsImmediately: false)
        let request = session.download("https://example.invalid/child")
        directoryRemoteInterface.downloadRequest = request
        let (directoryTask, releaseDirectory) = try await startSuspendedFetch(item: directoryItem, remoteInterface: directoryRemoteInterface)
        let child = directory.children[0]
        let childRemoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        childRemoteInterface.injectMock(Self.account)
        let localDirectory = try XCTUnwrap(directoryDownloadDestination(remoteInterface: directoryRemoteInterface))
        defer {
            directoryTask.cancel()
            releaseDirectory.finish()
            try? FileManager.default.removeItem(at: localDirectory)
            removeDownloadedContents(remoteInterface: childRemoteInterface)
        }
        let childItem = try Item(
            metadata: XCTUnwrap(dbManager.itemMetadata(ocId: child.identifier)),
            parentItemIdentifier: NSFileProviderItemIdentifier(directory.identifier),
            account: Self.account,
            remoteInterface: childRemoteInterface,
            dbManager: dbManager
        )
        XCTAssertEqual(directoryRemoteInterface.downloadDestinationURL?.lastPathComponent, child.name)
        let (childURL, fetchedChild, childError) = await childItem.fetchContents(dbManager: dbManager)
        XCTAssertNil(childError)
        XCTAssertTrue(try XCTUnwrap(fetchedChild).isDownloaded)
        var childMetadata = try XCTUnwrap(dbManager.itemMetadata(ocId: child.identifier))
        childMetadata.favorite = true
        dbManager.addItemMetadata(childMetadata)

        releaseDirectory.finish()
        let (directoryURL, fetchedDirectory, directoryError) = try await testTaskValue(of: directoryTask)

        XCTAssertNil(directoryURL)
        XCTAssertNil(fetchedDirectory)
        XCTAssertEqual((directoryError as? NSFileProviderError)?.code, .cannotSynchronize)
        XCTAssertTrue(request.isCancelled)
        XCTAssertEqual(directoryRemoteInterface.downloadOperationCount, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(childURL)), child.data)
        let remainingMetadata = try XCTUnwrap(dbManager.itemMetadata(ocId: child.identifier))
        XCTAssertTrue(remainingMetadata.downloaded)
        XCTAssertEqual(remainingMetadata.status, Status.normal.rawValue)
        XCTAssertEqual(remainingMetadata.sessionError, "")
        XCTAssertTrue(remainingMetadata.favorite)
        for unrequestedChild in directory.children.dropFirst() {
            XCTAssertEqual(dbManager.itemMetadata(ocId: unrequestedChild.identifier)?.downloaded, false)
            XCTAssertFalse(FileManager.default.fileExists(atPath: localDirectory.appendingPathComponent(unrequestedChild.name).path))
        }
    }

    func testSuccessfulFetchRejectsRemovedOrDeletedMetadata() async throws {
        for removeRow in [true, false] {
            let (item, remoteInterface, remoteItem) = makeFetchItem()
            let dbManager = Self.dbManager
            let (task, release) = try await startSuspendedFetch(item: item, remoteInterface: remoteInterface)
            defer {
                task.cancel()
                release.finish()
                removeDownloadedContents(remoteInterface: remoteInterface)
            }
            if removeRow {
                dbManager.removeItemMetadata(ocId: remoteItem.identifier)
            } else {
                var metadata = try XCTUnwrap(dbManager.itemMetadata(ocId: remoteItem.identifier))
                metadata.deleted = true
                dbManager.addItemMetadata(metadata)
            }

            release.finish()
            let (url, fetchedItem, error) = try await testTaskValue(of: task)

            XCTAssertNil(url)
            XCTAssertNil(fetchedItem)
            XCTAssertEqual((error as? NSFileProviderError)?.code, .noSuchItem)
            XCTAssertEqual(remoteInterface.downloadDestinationURL.map { FileManager.default.fileExists(atPath: $0.path) }, false)
            if removeRow {
                XCTAssertNil(dbManager.itemMetadata(ocId: remoteItem.identifier))
            } else {
                XCTAssertEqual(dbManager.itemMetadata(ocId: remoteItem.identifier)?.deleted, true)
                XCTAssertEqual(dbManager.itemMetadata(ocId: remoteItem.identifier)?.downloaded, false)
            }
        }
    }

    func testFetchRejectsOlderBytesAfterPaginatedEnumerationUpdatesVersion() async throws {
        let (item, remoteInterface, remoteItem) = makeFetchItem()
        let dbManager = Self.dbManager
        let oldContents = try XCTUnwrap(remoteItem.data)
        let oldVersion = remoteItem.versionIdentifier
        let newContents = Data("Updated server contents".utf8)
        let newVersion = "new-server-version"
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        remoteInterface.downloadCompletionHandler = {
            startedContinuation.yield(())
            do {
                _ = try await nextTestValue(from: release)
            } catch is CancellationError {
                // The test can stop the suspended fetch while unwinding.
            } catch {
                XCTFail("Suspended download was not released: \(error)")
            }
        }
        let task = Task { await item.fetchContents(dbManager: dbManager) }
        defer {
            startedContinuation.finish()
            releaseContinuation.finish()
            task.cancel()
            remoteInterface.downloadCompletionHandler = nil
            removeDownloadedContents(remoteInterface: remoteInterface)
        }
        guard try await nextTestValue(from: started) != nil else {
            throw URLError(.badServerResponse)
        }
        let oldDestination = try XCTUnwrap(remoteInterface.downloadDestinationURL)
        defer { try? FileManager.default.removeItem(at: oldDestination) }
        XCTAssertEqual(try Data(contentsOf: oldDestination), oldContents)
        XCTAssertEqual(dbManager.itemMetadata(ocId: remoteItem.identifier)?.etag, oldVersion)
        XCTAssertEqual(dbManager.itemMetadata(ocId: remoteItem.identifier)?.status, Status.downloading.rawValue)

        remoteItem.data = newContents
        remoteItem.versionIdentifier = newVersion
        remoteInterface.pagination = true
        let listing = await Enumerator.readServerUrl(
            Self.account.davFilesUrl,
            pageSettings: (page: nil, index: 0, size: 5),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            log: FileProviderLogMock()
        )
        XCTAssertNil(listing.error)
        XCTAssertEqual(listing.metadatas?.first { $0.ocId == remoteItem.identifier }?.etag, newVersion)
        XCTAssertEqual(dbManager.itemMetadata(ocId: remoteItem.identifier)?.etag, newVersion)

        releaseContinuation.finish()
        let (url, fetchedItem, error) = try await testTaskValue(of: task)

        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldDestination.path))
        let rejectedMetadata = try XCTUnwrap(dbManager.itemMetadata(ocId: remoteItem.identifier))
        XCTAssertEqual(rejectedMetadata.etag, newVersion)
        XCTAssertFalse(rejectedMetadata.downloaded)
        XCTAssertEqual(rejectedMetadata.status, Status.downloadError.rawValue)

        remoteInterface.downloadCompletionHandler = nil
        let (retryURL, retryItem, retryError) = await item.fetchContents(dbManager: dbManager)

        XCTAssertNil(retryError)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(retryURL)), newContents)
        XCTAssertEqual(try XCTUnwrap(retryItem).itemVersion.contentVersion, Data(newVersion.utf8))
        XCTAssertEqual(dbManager.itemMetadata(ocId: remoteItem.identifier)?.etag, newVersion)
        XCTAssertEqual(dbManager.itemMetadata(ocId: remoteItem.identifier)?.downloaded, true)
    }

    func testFetchRetriesAfterFileMovesWithoutChangingETag() async throws {
        let (item, remoteInterface, remoteItem) = makeFetchItem()
        let destination = makeDirectoryChild(of: rootItem)
        let dbManager = Self.dbManager
        let ocId = remoteItem.identifier
        let etag = remoteItem.versionIdentifier
        let oldPath = remoteItem.remotePath
        let newName = "moved.txt"
        let parentPath = destination.remotePath
        let newPath = parentPath + "/" + newName
        let contents = try XCTUnwrap(remoteItem.data)

        remoteInterface.downloadCompletionHandler = {
            // Another client moves the file after the GET writes its bytes.
            let move = await remoteInterface.move(
                remotePathSource: oldPath,
                remotePathDestination: newPath,
                account: Self.account
            )
            XCTAssertEqual(move.error, .success)
            let listing = await Enumerator.readServerUrl(
                parentPath,
                account: Self.account,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                log: FileProviderLogMock()
            )
            XCTAssertNil(listing.error)
        }
        defer {
            remoteInterface.downloadCompletionHandler = nil
            removeDownloadedContents(remoteInterface: remoteInterface)
        }

        let (url, fetchedItem, error) = await item.fetchContents(dbManager: dbManager)

        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
        let oldDestination = try XCTUnwrap(remoteInterface.downloadDestinationURL)
        defer { try? FileManager.default.removeItem(at: oldDestination) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldDestination.path))
        let moved = try XCTUnwrap(dbManager.itemMetadata(ocId: ocId))
        XCTAssertEqual(moved.remotePath(), newPath)
        XCTAssertEqual(moved.etag, etag)
        XCTAssertFalse(moved.downloaded)
        XCTAssertFalse(moved.isDownload)

        remoteInterface.downloadCompletionHandler = nil
        let (retryURL, retryItem, retryError) = await item.fetchContents(dbManager: dbManager)

        XCTAssertNil(retryError)
        let completed = try XCTUnwrap(retryItem)
        XCTAssertEqual(completed.itemIdentifier, item.itemIdentifier)
        XCTAssertEqual(completed.parentItemIdentifier.rawValue, destination.identifier)
        XCTAssertEqual(completed.filename, newName)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(retryURL)), contents)
        XCTAssertTrue(completed.isDownloaded)
    }

    func testFetchReturnsRetryableErrorWhenDownloadCompletionWriteFails() async throws {
        let (item, remoteInterface, remoteItem) = makeFetchItem()
        let dbManager = Self.dbManager
        let ocId = remoteItem.identifier
        try dbManager.setDownloadCompletionWriteFailureForTesting(true, ocId: ocId)
        defer {
            try? dbManager.setDownloadCompletionWriteFailureForTesting(false, ocId: ocId)
            removeDownloadedContents(remoteInterface: remoteInterface)
        }

        let (url, fetchedItem, error) = await item.fetchContents(dbManager: dbManager)

        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
        let failedDestination = try XCTUnwrap(remoteInterface.downloadDestinationURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: failedDestination.path))
        let failedMetadata = try XCTUnwrap(dbManager.itemMetadata(ocId: ocId))
        XCTAssertEqual(failedMetadata.status, Status.downloadError.rawValue)
        XCTAssertFalse(failedMetadata.downloaded)
        XCTAssertTrue(dbManager.pendingMaterializations.awaitingConfirmation(among: [item.itemIdentifier]).isEmpty)

        try dbManager.setDownloadCompletionWriteFailureForTesting(false, ocId: ocId)
        let (retryURL, retryItem, retryError) = await item.fetchContents(dbManager: dbManager)

        XCTAssertNil(retryError)
        XCTAssertTrue(try XCTUnwrap(retryItem).isDownloaded)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(retryURL)), remoteItem.data)
        XCTAssertEqual(dbManager.itemMetadata(ocId: ocId)?.status, Status.normal.rawValue)
        XCTAssertEqual(dbManager.itemMetadata(ocId: ocId)?.downloaded, true)
    }

    func testFetchCancelledWhileWaitingForCompletionWrite() async throws {
        let (item, remoteInterface, remoteItem) = makeFetchItem()
        let dbManager = Self.dbManager
        let progress = Progress()
        let releaseWriter = DispatchSemaphore(value: 0)
        let (writerHeld, writerHeldContinuation) = AsyncStream<Void>.makeStream()
        remoteInterface.downloadCompletionHandler = {
            defer { writerHeldContinuation.finish() }
            do {
                try await dbManager.holdWriterForTesting(until: releaseWriter)
                writerHeldContinuation.yield(())
            } catch {
                XCTFail("Could not hold the database writer: \(error)")
            }
        }
        let task = Task { await item.fetchContents(progress: progress, dbManager: dbManager) }
        defer {
            releaseWriter.signal()
            writerHeldContinuation.finish()
            task.cancel()
            remoteInterface.downloadCompletionHandler = nil
            removeDownloadedContents(remoteInterface: remoteInterface)
        }
        guard try await nextTestValue(from: writerHeld) != nil else {
            throw URLError(.badServerResponse)
        }
        // In this single-file fetch the next ownership lock acquisition is completion.
        try await waitForDownloadPublicationLock()
        let destination = try XCTUnwrap(remoteInterface.downloadDestinationURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        progress.cancel()
        releaseWriter.signal()

        let (url, fetchedItem, error) = try await testTaskValue(of: task)

        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        let metadata = try XCTUnwrap(dbManager.itemMetadata(ocId: remoteItem.identifier))
        XCTAssertEqual(metadata.status, Status.normal.rawValue)
        XCTAssertFalse(metadata.downloaded)
        XCTAssertEqual(metadata.sessionError, "")
        XCTAssertTrue(dbManager.pendingMaterializations.awaitingConfirmation(among: [item.itemIdentifier]).isEmpty)
    }

    func testDirectoryFetchRollsBackWhenCancelledDuringCompletionWrite() async throws {
        let (item, remoteInterface, directory) = makeFetchItem(directory: true)
        let dbManager = Self.dbManager
        let progress = Progress()
        remoteInterface.downloadCompletionHandler = {
            // Simulate the Progress state changing before its cancellation handler runs.
            progress.cancellationHandler = nil
        }
        try dbManager.setDownloadCompletionWriteHandlerForTesting { progress.cancel() }
        defer {
            try? dbManager.setDownloadCompletionWriteHandlerForTesting(nil)
            remoteInterface.downloadCompletionHandler = nil
            removeDownloadedDirectory(remoteInterface: remoteInterface)
        }

        let (url, fetchedItem, error) = await item.fetchContents(progress: progress, dbManager: dbManager)

        XCTAssertEqual(remoteInterface.downloadOperationCount, directory.children.count)
        XCTAssertTrue(progress.isCancelled)
        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
        let destination = try XCTUnwrap(directoryDownloadDestination(remoteInterface: remoteInterface))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        let items = [directory] + directory.children
        for remoteItem in items {
            let metadata = try XCTUnwrap(dbManager.itemMetadata(ocId: remoteItem.identifier))
            XCTAssertEqual(metadata.status, Status.normal.rawValue)
            XCTAssertFalse(metadata.downloaded)
            XCTAssertEqual(metadata.sessionError, "")
        }
        let identifiers = Set(items.map { NSFileProviderItemIdentifier($0.identifier) })
        XCTAssertTrue(dbManager.pendingMaterializations.awaitingConfirmation(among: identifiers).isEmpty)
    }

    func testSuccessfulFetchPreservesConcurrentMetadataChanges() async throws {
        for directory in [false, true] {
            let (item, remoteInterface, remoteItem) = makeFetchItem(directory: directory)
            let dbManager = Self.dbManager
            let (task, release) = try await startSuspendedFetch(item: item, remoteInterface: remoteInterface)
            defer {
                task.cancel()
                release.finish()
                if directory {
                    removeDownloadedDirectory(remoteInterface: remoteInterface)
                } else {
                    removeDownloadedContents(remoteInterface: remoteInterface)
                }
            }
            var metadata = try XCTUnwrap(dbManager.itemMetadata(ocId: remoteItem.identifier))
            metadata.favorite = true
            metadata.keepDownloaded = true
            dbManager.addItemMetadata(metadata)

            release.finish()
            let (url, fetchedItem, error) = try await testTaskValue(of: task)

            XCTAssertNil(error)
            let returnedItem = try XCTUnwrap(fetchedItem)
            XCTAssertTrue(returnedItem.isDownloaded)
            XCTAssertTrue(returnedItem.metadata.keepDownloaded)
            XCTAssertTrue(returnedItem.metadata.favorite)
            XCTAssertEqual(returnedItem.contentPolicy, .downloadEagerlyAndKeepDownloaded)
            if !directory {
                XCTAssertEqual(try Data(contentsOf: XCTUnwrap(url)), remoteItem.data)
            } else {
                let directoryURL = try XCTUnwrap(url)
                XCTAssertTrue(FileManager.default.fileExists(atPath: directoryURL.path))
            }
            let remainingMetadata = try XCTUnwrap(dbManager.itemMetadata(ocId: remoteItem.identifier))
            XCTAssertTrue(remainingMetadata.downloaded)
            XCTAssertTrue(remainingMetadata.uploaded)
            XCTAssertEqual(remainingMetadata.status, Status.normal.rawValue)
            XCTAssertEqual(remainingMetadata.sessionError, "")
            XCTAssertTrue(remainingMetadata.favorite)
            XCTAssertTrue(remainingMetadata.keepDownloaded)
        }
    }

    func testCancelledDirectoryEnumerationDoesNotStartChildDownloads() async throws {
        let (item, remoteInterface, directory) = makeFetchItem(directory: true)
        // The test runtime may run without the system UTI hierarchy.
        var metadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: directory.identifier))
        metadata.contentType = UTType.directory.identifier
        Self.dbManager.addItemMetadata(metadata)

        let progress = Progress()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (networkTask, networkCompletion) = try observedNetworkTask(
            in: session,
            url: XCTUnwrap(URL(string: "https://example.invalid/resource"))
        )
        remoteInterface.enumerateCallHandler = { _, _, _, _, _, _, _, taskHandler in
            taskHandler(networkTask)
            progress.cancel()
        }

        let (url, fetchedItem, error) = await item.fetchContents(progress: progress, dbManager: Self.dbManager)

        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
        let networkError = try await nextTestValue(from: networkCompletion)
        XCTAssertEqual(networkError, NSURLErrorCancelled)
        XCTAssertEqual(remoteInterface.readOperationCount, 1)
        XCTAssertEqual(remoteInterface.downloadOperationCount, 0)
        for child in directory.children {
            XCTAssertNil(Self.dbManager.itemMetadata(ocId: child.identifier))
        }
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: directory.identifier)?.visitedDirectory, false)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue)?.status, Status.normal.rawValue)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue)?.sessionError, "")
    }

    func testCancelledDirectoryListingDoesNotPersistBeforeTaskCancellation() async {
        let (item, remoteInterface, directory) = makeFetchItem(directory: true)
        let progress = Progress()
        remoteInterface.enumerateCallHandler = { _, _, _, _, _, _, _, _ in
            progress.cancel()
        }

        // Model a listing that finishes before Progress forwards cancellation to the worker task.
        let (_, _, error) = await item.performFetchContents(
            domain: nil,
            progress: progress,
            dbManager: Self.dbManager,
            cancellation: NetworkOperationCancellation(log: FileProviderLogMock())
        )

        XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
        XCTAssertEqual(remoteInterface.downloadOperationCount, 0)
        for child in directory.children {
            XCTAssertNil(Self.dbManager.itemMetadata(ocId: child.identifier))
        }
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: directory.identifier)?.visitedDirectory, false)
    }

    func testFolderFetchRejectsReplacementDirectoryAtSamePath() async {
        for replaceRoot in [false, true] {
            let (item, remoteInterface, directory) = makeFetchItem(directory: true)
            let replaced = replaceRoot ? directory : makeDirectoryChild(of: directory)
            let originalIdentifier = replaced.identifier
            let replacementIdentifier = UUID().uuidString
            let expectedDownloadCount = replaceRoot ? 0 : directory.children.count - 1
            remoteInterface.enumerateCallHandler = { path, _, _, _, _, _, _, _ in
                if path == replaced.remotePath {
                    replaced.identifier = replacementIdentifier
                }
            }
            defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }

            let (url, fetchedItem, error) = await item.fetchContents(dbManager: Self.dbManager)

            XCTAssertNil(url)
            XCTAssertNil(fetchedItem)
            XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
            XCTAssertEqual(remoteInterface.downloadOperationCount, expectedDownloadCount)
            XCTAssertEqual(Self.dbManager.itemMetadata(ocId: originalIdentifier)?.downloaded, false)
            XCTAssertNil(Self.dbManager.itemMetadata(ocId: replacementIdentifier))
        }
    }

    func testFolderFetchTreatsRemoteChildNotFoundAsRetryable() async throws {
        for missingDirectory in [false, true] {
            let (item, remoteInterface, directory) = makeFetchItem(directory: true)
            let notFound = NKError(errorCode: 404, errorDescription: "Child disappeared on the server")
            if missingDirectory {
                let childDirectory = makeDirectoryChild(of: directory)
                remoteInterface.enumerateErrorBySuffix[childDirectory.remotePath] = notFound
            } else {
                remoteInterface.downloadError = notFound
            }
            defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }

            let (url, fetchedItem, error) = await item.fetchContents(dbManager: Self.dbManager)

            XCTAssertNil(url)
            XCTAssertNil(fetchedItem)
            XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
            let root = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: directory.identifier))
            XCTAssertFalse(root.deleted)
            XCTAssertFalse(root.downloaded)
        }
    }

    func testMissingRemoteFolderReportsNoSuchItemForRequestedRoot() async {
        let (item, remoteInterface, directory) = makeFetchItem(directory: true)
        remoteInterface.enumerateErrorBySuffix[directory.remotePath] = NKError(errorCode: 404, errorDescription: "Requested folder is gone")

        let (url, fetchedItem, error) = await item.fetchContents(dbManager: Self.dbManager)

        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .noSuchItem)
    }

    func testDiscardedFolderDownloadLeavesCompletedChildrenDataless() async throws {
        for cancelProgress in [false, true] {
            let (item, remoteInterface, directory) = makeFetchItem(directory: true)
            let progress = Progress()
            remoteInterface.downloadHandler = {
                guard remoteInterface.downloadOperationCount == 2 else { return }
                if cancelProgress {
                    progress.cancel()
                    let cancelled = await waitForCancellation()
                    XCTAssertTrue(cancelled, "Cancellation did not reach the operation.")
                } else {
                    remoteInterface.downloadError = NKError(errorCode: 503, errorDescription: "Second child failed")
                }
            }

            let (url, fetchedItem, error) = await item.fetchContents(progress: progress, dbManager: Self.dbManager)
            let localDirectory = try XCTUnwrap(directoryDownloadDestination(remoteInterface: remoteInterface))
            defer { try? FileManager.default.removeItem(at: localDirectory) }

            XCTAssertNil(url)
            XCTAssertNil(fetchedItem)
            if cancelProgress {
                XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
            } else {
                XCTAssertEqual((error as? NSFileProviderError)?.code, .serverUnreachable)
            }
            XCTAssertEqual(remoteInterface.downloadOperationCount, 2)
            XCTAssertEqual(remoteInterface.readOperationCount, 1)
            let parent = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: directory.identifier))
            XCTAssertFalse(parent.downloaded)
            XCTAssertEqual(parent.status, cancelProgress ? Status.normal.rawValue : Status.downloadError.rawValue)
            for (index, child) in directory.children.enumerated() {
                let metadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: child.identifier))
                XCTAssertFalse(metadata.downloaded)
                let failed = index == 1 && !cancelProgress
                XCTAssertEqual(metadata.status, failed ? Status.downloadError.rawValue : Status.normal.rawValue)
                XCTAssertEqual(metadata.sessionError ?? "", failed ? "Second child failed" : "")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: localDirectory.path))
        }
    }

    func testCancellingFolderCapabilityLookupDiscardsAllChildState() async throws {
        await RetrievedCapabilitiesActor.shared.reset()
        let (item, remoteInterface, directory) = makeFetchItem(directory: true)
        let childIdentifiers = directory.children.map(\.identifier)
        let progress = Progress()
        let dbManager = Self.dbManager
        remoteInterface.capabilitiesHandler = { _, _ in
            XCTAssertEqual(remoteInterface.downloadOperationCount, childIdentifiers.count)
            for identifier in childIdentifiers {
                let metadata = dbManager.itemMetadata(ocId: identifier)
                XCTAssertEqual(metadata?.downloaded, false)
                XCTAssertEqual(metadata?.status, Status.downloading.rawValue)
            }
            progress.cancel()
        }
        defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }

        let (url, fetchedItem, error) = await item.fetchContents(progress: progress, dbManager: dbManager)

        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
        XCTAssertEqual(remoteInterface.downloadOperationCount, childIdentifiers.count)
        for identifier in childIdentifiers {
            let metadata = try XCTUnwrap(dbManager.itemMetadata(ocId: identifier))
            XCTAssertFalse(metadata.downloaded)
            XCTAssertEqual(metadata.status, Status.normal.rawValue)
            XCTAssertEqual(metadata.sessionError, "")
        }
        let localDirectory = try XCTUnwrap(directoryDownloadDestination(remoteInterface: remoteInterface))
        XCTAssertFalse(FileManager.default.fileExists(atPath: localDirectory.path))
    }

    func testFailedFolderParentLookupDiscardsCompletedChildState() async throws {
        let (_, remoteInterface, parentDirectory) = makeFetchItem(directory: true)
        let directory = makeDirectoryChild(of: parentDirectory)
        let child = directory.children[0]
        let dbManager = Self.dbManager
        let metadata = directory.toNKFile().toItemMetadata()
        dbManager.addItemMetadata(metadata)
        dbManager.removeItemMetadata(ocId: parentDirectory.identifier)
        let item = Item(
            metadata: metadata,
            parentItemIdentifier: NSFileProviderItemIdentifier(parentDirectory.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: dbManager
        )
        let parentPath = parentDirectory.remotePath
        let childIdentifier = child.identifier
        remoteInterface.enumerateErrorBySuffix[parentDirectory.name] = NKError(errorCode: 503, errorDescription: "Parent lookup failed")
        remoteInterface.enumerateCallHandler = { path, _, _, _, _, _, _, _ in
            guard path == parentPath else { return }
            XCTAssertEqual(remoteInterface.downloadOperationCount, 1)
            XCTAssertEqual(dbManager.itemMetadata(ocId: childIdentifier)?.downloaded, false)
            XCTAssertEqual(dbManager.itemMetadata(ocId: childIdentifier)?.status, Status.downloading.rawValue)
        }
        defer { removeDownloadedDirectory(remoteInterface: remoteInterface) }

        let (url, fetchedItem, error) = await item.fetchContents(dbManager: dbManager)

        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertNotNil(error)
        XCTAssertEqual(remoteInterface.downloadOperationCount, 1)
        XCTAssertEqual(remoteInterface.readOperationCount, 2)
        let childMetadata = try XCTUnwrap(dbManager.itemMetadata(ocId: child.identifier))
        XCTAssertFalse(childMetadata.downloaded)
        XCTAssertEqual(childMetadata.status, Status.normal.rawValue)
        XCTAssertEqual(childMetadata.sessionError, "")
        let localDirectory = try XCTUnwrap(directoryDownloadDestination(remoteInterface: remoteInterface))
        XCTAssertFalse(FileManager.default.fileExists(atPath: localDirectory.path))
    }

    func testDiscardedFolderPreservesNewerCompletedChildFetch() async throws {
        let (item, remoteInterface, directory) = makeFetchItem(directory: true)
        let dbManager = Self.dbManager
        let child = directory.children[0]
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        remoteInterface.downloadHandler = {
            guard remoteInterface.downloadOperationCount == 2 else { return }
            startedContinuation.yield(())
            // Keep the folder parked while the newer fetch supersedes its child download.
            let gate = Task.detached { try await nextTestValue(from: release) }
            do {
                _ = try await gate.value
            } catch {
                XCTFail("Folder download was not released: \(error)")
            }
        }
        let task = Task { await item.fetchContents(dbManager: dbManager) }
        defer {
            startedContinuation.finish()
            releaseContinuation.finish()
            task.cancel()
            removeDownloadedDirectory(remoteInterface: remoteInterface)
        }
        let startedValue = try await nextTestValue(from: started)
        _ = try XCTUnwrap(startedValue)
        XCTAssertEqual(remoteInterface.downloadOperationCount, 2)
        XCTAssertEqual(dbManager.itemMetadata(ocId: child.identifier)?.downloaded, false)
        let childRemoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        childRemoteInterface.injectMock(Self.account)
        defer { removeDownloadedContents(remoteInterface: childRemoteInterface) }
        let childItem = try Item(
            metadata: XCTUnwrap(dbManager.itemMetadata(ocId: child.identifier)),
            parentItemIdentifier: NSFileProviderItemIdentifier(directory.identifier),
            account: Self.account,
            remoteInterface: childRemoteInterface,
            dbManager: dbManager
        )

        let (childURL, fetchedChild, childError) = await childItem.fetchContents(dbManager: dbManager)

        XCTAssertNil(childError)
        XCTAssertTrue(try XCTUnwrap(fetchedChild).isDownloaded)
        var newerMetadata = try XCTUnwrap(dbManager.itemMetadata(ocId: child.identifier))
        newerMetadata.favorite = true
        dbManager.addItemMetadata(newerMetadata)
        let expected = try XCTUnwrap(dbManager.itemMetadata(ocId: child.identifier))
        releaseContinuation.finish()
        let (url, fetchedItem, error) = try await testTaskValue(of: task)

        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
        XCTAssertEqual(remoteInterface.downloadOperationCount, 2)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(childURL)), child.data)
        XCTAssertEqual(dbManager.itemMetadata(ocId: child.identifier), expected)
        for child in directory.children.dropFirst() {
            XCTAssertFalse(try XCTUnwrap(dbManager.itemMetadata(ocId: child.identifier)).downloaded)
        }
        let localDirectory = try XCTUnwrap(directoryDownloadDestination(remoteInterface: remoteInterface))
        XCTAssertFalse(FileManager.default.fileExists(atPath: localDirectory.path))
    }

    func testDownloadErrorsPreserveCancellationAndServerErrors() async throws {
        for directory in [false, true] {
            for errorCode in [NSURLErrorCancelled, 404, 503] {
                let (item, remoteInterface, remoteItem) = makeFetchItem(directory: directory)
                defer {
                    if directory {
                        removeDownloadedDirectory(remoteInterface: remoteInterface)
                    }
                }
                remoteInterface.downloadError = NKError(errorCode: errorCode, errorDescription: "Download failed")
                let (url, fetchedItem, error) = await item.fetchContents(dbManager: Self.dbManager)
                XCTAssertNil(url)
                XCTAssertNil(fetchedItem)
                let cancelled = errorCode == NSURLErrorCancelled
                if cancelled {
                    XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
                } else {
                    let expected: NSFileProviderError.Code = if errorCode == 404 {
                        directory ? .cannotSynchronize : .noSuchItem
                    } else {
                        .serverUnreachable
                    }
                    XCTAssertEqual((error as? NSFileProviderError)?.code, expected)
                }
                let metadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue))
                XCTAssertFalse(metadata.downloaded)
                XCTAssertEqual(metadata.status, cancelled ? Status.normal.rawValue : Status.downloadError.rawValue)
                if cancelled {
                    XCTAssertEqual(metadata.sessionError, "")
                } else {
                    XCTAssertFalse(try XCTUnwrap(metadata.sessionError).isEmpty)
                }
                if directory {
                    let child = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: remoteItem.children[0].identifier))
                    XCTAssertFalse(child.downloaded)
                    XCTAssertEqual(child.status, cancelled ? Status.normal.rawValue : Status.downloadError.rawValue)
                    XCTAssertEqual(child.sessionError, cancelled ? "" : "Download failed")
                }
            }
        }
    }

    func testCancellingCapabilityLookupCancelsUnsharedNetworkTask() async throws {
        await RetrievedCapabilitiesActor.shared.reset()
        let (item, remoteInterface, _) = makeFetchItem()
        let progress = Progress()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (networkTask, networkCompletion) = try observedNetworkTask(
            in: session,
            url: XCTUnwrap(URL(string: "https://example.invalid/capabilities"))
        )
        defer { removeDownloadedContents(remoteInterface: remoteInterface) }
        remoteInterface.capabilitiesHandler = { _, taskHandler in
            XCTAssertEqual(remoteInterface.downloadDestinationURL.map { FileManager.default.fileExists(atPath: $0.path) }, true)
            taskHandler(networkTask)
            progress.cancel()
            let cancelled = await waitForCancellation()
            XCTAssertTrue(cancelled, "Cancellation must reach the unshared capabilities fetch")
        }

        let (url, fetchedItem, error) = await item.fetchContents(progress: progress, dbManager: Self.dbManager)

        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
        let networkError = try await nextTestValue(from: networkCompletion)
        XCTAssertEqual(networkError, NSURLErrorCancelled)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue)?.downloaded, false)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue)?.status, Status.normal.rawValue)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue)?.sessionError, "")
        XCTAssertNil(progress.cancellationHandler)
        XCTAssertEqual(remoteInterface.downloadDestinationURL.map { FileManager.default.fileExists(atPath: $0.path) }, false)
    }

    func testParentCancellationAfterDownloadRemovesTemporaryContents() async throws {
        await RetrievedCapabilitiesActor.shared.reset()
        let (item, remoteInterface, _) = makeFetchItem()
        let dbManager = Self.dbManager
        defer { removeDownloadedContents(remoteInterface: remoteInterface) }
        let (started, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        remoteInterface.downloadCompletionHandler = {
            XCTAssertEqual(remoteInterface.downloadDestinationURL.map { FileManager.default.fileExists(atPath: $0.path) }, true)
            continuation.yield(())
            let cancelled = await waitForCancellation()
            XCTAssertTrue(cancelled, "Cancellation did not reach the operation.")
        }
        let task = Task { await item.fetchContents(dbManager: dbManager) }
        defer { task.cancel() }
        guard let _ = try await nextTestValue(from: started) else {
            throw URLError(.badServerResponse)
        }
        task.cancel()

        let (url, fetchedItem, error) = try await testTaskValue(of: task)

        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue)?.downloaded, false)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue)?.status, Status.normal.rawValue)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue)?.sessionError, "")
        XCTAssertEqual(remoteInterface.downloadDestinationURL.map { FileManager.default.fileExists(atPath: $0.path) }, false)
    }

    func testMissingParentLookupSucceedsForContentsAndThumbnails() async throws {
        for thumbnail in [false, true] {
            let (item, remoteInterface, directory) = makeNestedFetchItem()
            remoteInterface.enumerateCallHandler = { path, depth, _, _, _, _, _, _ in
                XCTAssertEqual(path, directory.remotePath)
                XCTAssertEqual(depth, .target)
            }
            if thumbnail {
                let thumbnailData = Data("Thumbnail contents".utf8)
                remoteInterface.thumbnailData = thumbnailData
                let batch = makeThumbnailBatch(identifiers: [item.itemIdentifier], remoteInterface: remoteInterface)
                var thumbnailCount = 0
                while let result = try await nextTestValue(from: batch.thumbnails) {
                    XCTAssertEqual(result.identifier, item.itemIdentifier)
                    XCTAssertEqual(result.data, thumbnailData)
                    XCTAssertNil(result.error)
                    thumbnailCount += 1
                }
                XCTAssertEqual(thumbnailCount, 1)
                let completion = try await nextTestValue(from: batch.completion)
                let error: Error? = try XCTUnwrap(completion)
                XCTAssertNil(error)
            } else {
                let (url, fetchedItem, error) = await item.fetchContents(dbManager: Self.dbManager)
                XCTAssertNil(error)
                let localPath = try XCTUnwrap(url)
                defer { try? FileManager.default.removeItem(at: localPath) }
                XCTAssertEqual(try Data(contentsOf: localPath), directory.children[0].data)
                XCTAssertEqual(fetchedItem?.parentItemIdentifier.rawValue, directory.identifier)
                XCTAssertEqual(fetchedItem?.isDownloaded, true)
            }
            XCTAssertEqual(remoteInterface.readOperationCount, 1)
            XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: directory.identifier))
            Self.dbManager.removeItemMetadata(ocId: directory.identifier)
        }
    }

    func testDownloadedFileWithAnUnresolvedParentCanBeRetried() async {
        let (item, remoteInterface, directory) = makeNestedFetchItem()
        defer { removeDownloadedContents(remoteInterface: remoteInterface) }
        remoteInterface.enumerateErrorBySuffix[directory.remotePath] = NKError(errorCode: 503, errorDescription: "Parent lookup unavailable")

        let (url, fetchedItem, error) = await item.fetchContents(dbManager: Self.dbManager)

        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
        XCTAssertEqual(remoteInterface.downloadOperationCount, 1)
        XCTAssertEqual(remoteInterface.readOperationCount, 1)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue)?.deleted, false)
        XCTAssertEqual(remoteInterface.downloadDestinationURL.map { FileManager.default.fileExists(atPath: $0.path) }, false)
    }

    func testCancellingParentLookupCancelsNetworkTask() async throws {
        let (item, remoteInterface, directory) = makeNestedFetchItem()
        let progress = Progress()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let networkCancelled = DispatchSemaphore(value: 0)
        let networkTask = try session.dataTask(with: XCTUnwrap(URL(string: "https://example.invalid/parent"))) { _, _, error in
            XCTAssertEqual((error as? URLError)?.code, .cancelled)
            networkCancelled.signal()
        }
        defer { removeDownloadedContents(remoteInterface: remoteInterface) }
        remoteInterface.enumerateCallHandler = { path, depth, _, _, _, _, _, taskHandler in
            XCTAssertEqual(path, directory.remotePath)
            XCTAssertEqual(depth, .target)
            XCTAssertEqual(remoteInterface.downloadDestinationURL.map { FileManager.default.fileExists(atPath: $0.path) }, true)
            taskHandler(networkTask)
            progress.cancel()
            // Keep the lookup pending until the registered request observes cancellation.
            XCTAssertEqual(networkCancelled.wait(timeout: .now() + .seconds(Int(asyncTestTimeout.components.seconds))), .success)
        }

        let (url, fetchedItem, error) = await item.fetchContents(progress: progress, dbManager: Self.dbManager)

        XCTAssertNil(url)
        XCTAssertNil(fetchedItem)
        XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
        XCTAssertEqual(remoteInterface.readOperationCount, 1)
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: directory.identifier))
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue)?.downloaded, false)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue)?.status, Status.normal.rawValue)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue)?.sessionError, "")
        XCTAssertNil(progress.cancellationHandler)
        XCTAssertEqual(remoteInterface.downloadDestinationURL.map { FileManager.default.fileExists(atPath: $0.path) }, false)
    }

    func testAlreadyCancelledTaskSkipsParentLookup() async throws {
        let (item, remoteInterface, directory) = makeNestedFetchItem()
        let dbManager = Self.dbManager
        let metadata = item.metadata
        let account = Self.account
        let lookup = Task<Bool, Never> { @Sendable in
            withUnsafeCurrentTask { $0?.cancel() }
            let parent = await dbManager.parentItemIdentifierWithRemoteFallback(
                fromMetadata: metadata,
                remoteInterface: remoteInterface,
                account: account
            )
            return parent == nil
        }

        let parentWasSkipped = try await testTaskValue(of: lookup)

        XCTAssertTrue(parentWasSkipped)
        XCTAssertEqual(remoteInterface.readOperationCount, 0)
        XCTAssertNil(dbManager.itemMetadata(ocId: directory.identifier))
    }

    func testCancelledParentLookupLeavesMetadataUnchanged() async throws {
        for cancelDuringWrite in [false, true] {
            let (item, remoteInterface, directory) = makeNestedFetchItem()
            let dbManager = Self.dbManager
            let progress = Progress()
            let parentId = directory.identifier
            remoteInterface.enumerateCallHandler = { path, depth, _, _, _, _, _, _ in
                XCTAssertEqual(path, directory.remotePath)
                XCTAssertEqual(depth, .target)
                // Model Progress cancellation before its handler reaches the Swift task.
                progress.cancellationHandler = nil
                if !cancelDuringWrite {
                    progress.cancel()
                }
            }
            if cancelDuringWrite {
                try dbManager.setItemMetadataInsertionHandlerForTesting(ocId: parentId) { progress.cancel() }
            }
            defer {
                if cancelDuringWrite {
                    try? dbManager.setItemMetadataInsertionHandlerForTesting(ocId: parentId, nil)
                }
                removeDownloadedContents(remoteInterface: remoteInterface)
            }

            let (url, fetchedItem, error) = await item.fetchContents(progress: progress, dbManager: dbManager)

            XCTAssertTrue(progress.isCancelled)
            XCTAssertEqual(remoteInterface.readOperationCount, 1)
            XCTAssertNil(url)
            XCTAssertNil(fetchedItem)
            XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
            XCTAssertNil(dbManager.itemMetadata(ocId: parentId))
            let temporaryFile = try XCTUnwrap(remoteInterface.downloadDestinationURL)
            XCTAssertFalse(FileManager.default.fileExists(atPath: temporaryFile.path))
        }
    }

    func testCancellingThumbnailPreparationCancelsParentTask() async throws {
        let (item, remoteInterface, directory) = makeNestedFetchItem()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (networkTask, networkCompletion) = try observedNetworkTask(
            in: session,
            url: XCTUnwrap(URL(string: "https://example.invalid/parent"))
        )
        let (started, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        remoteInterface.enumerateCallHandler = { path, depth, _, _, _, _, _, taskHandler in
            XCTAssertEqual(path, directory.remotePath)
            XCTAssertEqual(depth, .target)
            taskHandler(networkTask)
            continuation.yield(())
        }
        remoteInterface.enumerateHandler = {
            let cancelled = await waitForCancellation()
            XCTAssertTrue(cancelled, "Cancellation did not reach the operation.")
        }
        remoteInterface.thumbnailHandler = { _, _ in XCTFail("Cancelled preparation must not start a thumbnail transfer") }
        let batch = makeThumbnailBatch(identifiers: [item.itemIdentifier], remoteInterface: remoteInterface)

        guard let _ = try await nextTestValue(from: started) else {
            throw URLError(.badServerResponse)
        }
        batch.progress.cancel()

        var thumbnailCount = 0
        while let result = try await nextTestValue(from: batch.thumbnails) {
            XCTAssertEqual(result.identifier, item.itemIdentifier)
            XCTAssertNil(result.data)
            XCTAssertEqual((result.error as? CocoaError)?.code, .userCancelled)
            thumbnailCount += 1
        }
        XCTAssertEqual(thumbnailCount, 1)
        let networkError = try await nextTestValue(from: networkCompletion)
        XCTAssertEqual(networkError, NSURLErrorCancelled)
        XCTAssertEqual(remoteInterface.readOperationCount, 1)
        XCTAssertEqual(remoteInterface.downloadOperationCount, 0)
    }

    func testCancellingThumbnailPreparationCancelsUnsharedCapabilityTask() async throws {
        await RetrievedCapabilitiesActor.shared.reset()
        let (item, remoteInterface, _) = makeFetchItem(preview: true)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (networkTask, networkCompletion) = try observedNetworkTask(
            in: session,
            url: XCTUnwrap(URL(string: "https://example.invalid/capabilities"))
        )
        let (started, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        remoteInterface.capabilitiesHandler = { _, taskHandler in
            taskHandler(networkTask)
            continuation.yield(())
            let cancelled = await waitForCancellation()
            XCTAssertTrue(cancelled, "Cancellation must reach the unshared capabilities fetch")
        }
        remoteInterface.thumbnailHandler = { _, _ in XCTFail("Cancelled preparation must not start a thumbnail transfer") }
        let batch = makeThumbnailBatch(identifiers: [item.itemIdentifier], remoteInterface: remoteInterface)
        guard let _ = try await nextTestValue(from: started) else {
            throw URLError(.badServerResponse)
        }
        let sharedFetch = await RetrievedCapabilitiesActor.shared.sharedFetches[Self.account.ncKitAccount]
        let capabilitiesTask = try XCTUnwrap(sharedFetch?.task)
        batch.progress.cancel()

        var thumbnailCount = 0
        while let result = try await nextTestValue(from: batch.thumbnails) {
            XCTAssertEqual(result.identifier, item.itemIdentifier)
            XCTAssertNil(result.data)
            XCTAssertEqual((result.error as? CocoaError)?.code, .userCancelled)
            thumbnailCount += 1
        }
        XCTAssertEqual(thumbnailCount, 1)
        let completion = try await nextTestValue(from: batch.completion)
        XCTAssertEqual((completion.flatMap(\.self) as? CocoaError)?.code, .userCancelled)
        let networkError = try await nextTestValue(from: networkCompletion)
        XCTAssertEqual(networkError, NSURLErrorCancelled)
        XCTAssertEqual(remoteInterface.readOperationCount, 0)
        XCTAssertNil(batch.progress.cancellationHandler)
        _ = try await testTaskValue(of: capabilitiesTask)
        let cached = await RetrievedCapabilitiesActor.shared.getCapabilities(for: Self.account.ncKitAccount)
        XCTAssertNil(cached)
    }

    func testCancellingThumbnailCancelsNetworkTask() async throws {
        let (item, remoteInterface, _) = makeFetchItem(preview: true)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (networkTask, networkCompletion) = try observedNetworkTask(
            in: session,
            url: XCTUnwrap(URL(string: "https://example.invalid/preview"))
        )
        let (started, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        remoteInterface.thumbnailHandler = { _, taskHandler in
            taskHandler(networkTask)
            continuation.yield(())
            let cancelled = await waitForCancellation()
            XCTAssertTrue(cancelled, "Cancellation did not reach the operation.")
        }
        let batch = makeThumbnailBatch(identifiers: [item.itemIdentifier], remoteInterface: remoteInterface)
        defer { batch.progress.cancel() }
        let startedValue = try await nextTestValue(from: started)
        _ = try XCTUnwrap(startedValue)
        batch.progress.cancel()

        let thumbnailValue = try await nextTestValue(from: batch.thumbnails)
        let thumbnail = try XCTUnwrap(thumbnailValue)
        XCTAssertEqual(thumbnail.identifier, item.itemIdentifier)
        XCTAssertNil(thumbnail.data)
        XCTAssertEqual((thumbnail.error as? CocoaError)?.code, .userCancelled)
        let nextThumbnail = try await nextTestValue(from: batch.thumbnails)
        XCTAssertNil(nextThumbnail)
        let completion = try await nextTestValue(from: batch.completion)
        XCTAssertEqual((completion.flatMap(\.self) as? CocoaError)?.code, .userCancelled)
        let networkError = try await nextTestValue(from: networkCompletion)
        XCTAssertEqual(networkError, NSURLErrorCancelled)
        XCTAssertNil(batch.progress.cancellationHandler)
    }

    func testCancelledProgressDoesNotStartThumbnailDownload() async {
        let (item, remoteInterface, _) = makeFetchItem(preview: true)
        let progress = Progress()
        progress.cancel()
        remoteInterface.thumbnailHandler = { _, _ in XCTFail("Cancelled thumbnail must not start a transfer") }

        let (data, error) = await item.performFetchThumbnail(
            size: CGSize(width: 32, height: 32), domain: nil, progress: progress,
            cancellation: NetworkOperationCancellation(log: FileProviderLogMock())
        )

        XCTAssertNil(data)
        XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
    }

    func testCancelledThumbnailDoesNotReturnSuccessfulResponseData() async {
        let (item, remoteInterface, _) = makeFetchItem(preview: true)
        let progress = Progress()
        remoteInterface.thumbnailData = Data("Late thumbnail response".utf8)
        remoteInterface.thumbnailCompletionHandler = { progress.cancel() }

        let (data, error) = await item.performFetchThumbnail(
            size: CGSize(width: 32, height: 32), domain: nil, progress: progress,
            cancellation: NetworkOperationCancellation(log: FileProviderLogMock())
        )

        XCTAssertNil(data)
        XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
    }

    func testCancelledThumbnailBatchCancelsEveryTransfer() async throws {
        let (first, remoteInterface, _) = makeFetchItem(preview: true)
        let (second, _, _) = makeFetchItem(preview: true)
        let identifiers = [first.itemIdentifier, second.itemIdentifier]
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (started, continuation) = AsyncStream<AsyncStream<Int>>.makeStream()
        defer { continuation.finish() }
        remoteInterface.thumbnailHandler = { url, taskHandler in
            let (networkTask, networkCompletion) = observedNetworkTask(in: session, url: url)
            taskHandler(networkTask)
            continuation.yield(networkCompletion)
            let cancelled = await waitForCancellation()
            XCTAssertTrue(cancelled, "Cancellation did not reach the operation.")
        }
        let batch = makeThumbnailBatch(identifiers: identifiers, remoteInterface: remoteInterface)
        var networkCompletions: [AsyncStream<Int>] = []
        for _ in identifiers {
            let startedCompletion = try await nextTestValue(from: started)
            try networkCompletions.append(XCTUnwrap(startedCompletion))
        }
        batch.progress.cancel()

        var reportedIdentifiers: [NSFileProviderItemIdentifier] = []
        while let result = try await nextTestValue(from: batch.thumbnails) {
            reportedIdentifiers.append(result.identifier)
            XCTAssertNil(result.data)
            XCTAssertEqual((result.error as? CocoaError)?.code, .userCancelled)
        }
        let completion = try await nextTestValue(from: batch.completion)
        XCTAssertEqual((completion.flatMap(\.self) as? CocoaError)?.code, .userCancelled)
        XCTAssertEqual(reportedIdentifiers.count, identifiers.count)
        XCTAssertEqual(Set(reportedIdentifiers), Set(identifiers))
        for networkCompletion in networkCompletions {
            let networkError = try await nextTestValue(from: networkCompletion)
            XCTAssertEqual(networkError, NSURLErrorCancelled)
        }
        XCTAssertNil(batch.progress.cancellationHandler)
    }

    func testThumbnailBatchReportsSuccessfulContents() async throws {
        let (first, remoteInterface, _) = makeFetchItem(preview: true)
        let (second, _, _) = makeFetchItem(preview: true)
        let identifiers = [first.itemIdentifier, second.itemIdentifier]
        let thumbnailData = Data("Thumbnail contents".utf8)
        remoteInterface.thumbnailData = thumbnailData
        let batch = makeThumbnailBatch(identifiers: identifiers, remoteInterface: remoteInterface)
        var reportedIdentifiers: [NSFileProviderItemIdentifier] = []
        while let result = try await nextTestValue(from: batch.thumbnails) {
            reportedIdentifiers.append(result.identifier)
            XCTAssertEqual(result.data, thumbnailData)
            XCTAssertNil(result.error)
        }
        let completion = try await nextTestValue(from: batch.completion)
        let error: Error? = try XCTUnwrap(completion)
        XCTAssertNil(error)
        XCTAssertEqual(reportedIdentifiers.count, identifiers.count)
        XCTAssertEqual(Set(reportedIdentifiers), Set(identifiers))
        XCTAssertEqual(batch.progress.completedUnitCount, Int64(identifiers.count))
    }

    func testThumbnailBatchReportsPerItemFailures() async throws {
        let (item, remoteInterface, _) = makeFetchItem(preview: true)
        remoteInterface.thumbnailError = NKError(errorCode: 503, errorDescription: "Server unavailable")
        let missingIdentifier = NSFileProviderItemIdentifier("missing-item")
        let batch = makeThumbnailBatch(identifiers: [item.itemIdentifier, missingIdentifier], remoteInterface: remoteInterface)
        var reportedIdentifiers: [NSFileProviderItemIdentifier] = []
        while let result = try await nextTestValue(from: batch.thumbnails) {
            reportedIdentifiers.append(result.identifier)
            XCTAssertNil(result.data)
            XCTAssertEqual((result.error as? NSFileProviderError)?.code, result.identifier == missingIdentifier ? .noSuchItem : .serverUnreachable)
        }
        let completion = try await nextTestValue(from: batch.completion)
        let error: Error? = try XCTUnwrap(completion)
        XCTAssertNil(error)
        XCTAssertEqual(Set(reportedIdentifiers), [item.itemIdentifier, missingIdentifier])
    }

    func testEmptyThumbnailBatchFinishesImmediately() async {
        let (_, remoteInterface, _) = makeFetchItem()
        let completed = expectation(description: "Empty thumbnail batch finishes")
        let progress = NextcloudFileProviderKit.fetchThumbnails(
            for: [],
            requestedSize: CGSize(width: 32, height: 32),
            account: Self.account,
            usingRemoteInterface: remoteInterface,
            andDatabase: Self.dbManager,
            perThumbnailCompletionHandler: { _, _, _ in XCTFail("No thumbnail was requested") },
            log: FileProviderLogMock(),
            completionHandler: { error in
                XCTAssertNil(error)
                completed.fulfill()
            }
        )
        await fulfillment(of: [completed], timeout: 5)
        XCTAssertEqual(progress.totalUnitCount, 0)
    }

    ///
    /// Run one materialized-set reconciliation in which the system reports nothing as materialized,
    /// as it does until it has caught up with a download.
    ///
    private func reconcileBeforeTheSystemReportsTheDownloads() async {
        let finished = XCTestExpectation(description: "Reconciliation finished")
        let observer = MaterializedEnumerationObserver(
            account: Self.account, dbManager: Self.dbManager, log: FileProviderLogMock()
        ) { _, _ in finished.fulfill() }

        observer.finishEnumerating(upTo: nil)
        await fulfillment(of: [finished], timeout: 1)
    }

    func testFetchFileContents() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.injectMock(Self.account)

        let remoteItem = MockRemoteItem(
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
        rootItem.children = [remoteItem]
        remoteItem.parent = rootItem

        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(itemMetadata)
        XCTAssertNotNil(itemMetadata.ocId)

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (localPathMaybe, fetchedItemMaybe, error) = await item.fetchContents(dbManager: Self.dbManager)
        XCTAssertNil(error)
        let localPath = try XCTUnwrap(localPathMaybe)
        let fetchedItem = try XCTUnwrap(fetchedItemMaybe)
        let contents = try Data(contentsOf: localPath)

        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: itemMetadata.ocId))

        XCTAssertEqual(contents, remoteItem.data)
        XCTAssertTrue(fetchedItem.isDownloaded)
        XCTAssertTrue(fetchedItem.isUploaded)
        XCTAssertEqual(fetchedItem.itemIdentifier, item.itemIdentifier)
        XCTAssertEqual(fetchedItem.filename, item.filename)
        XCTAssertEqual(fetchedItem.creationDate, item.creationDate)

        await reconcileBeforeTheSystemReportsTheDownloads()
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: itemMetadata.ocId)?.downloaded, true, "A reconciliation before the system reports the download must not undo it.")
    }

    func testFetchAliasFileContentsDetectsAliasType() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.injectMock(Self.account)

        // Construct minimal data starting with the Apple Bookmark magic "book" (0x62 0x6F 0x6F 0x6B)
        var aliasData = Data([0x62, 0x6F, 0x6F, 0x6B])
        aliasData.append(contentsOf: [UInt8](repeating: 0, count: 60))

        let remoteItem = MockRemoteItem(
            identifier: "aliasItem",
            versionIdentifier: "0",
            name: "My Alias", // no extension, no MIME type — as the server would present it
            remotePath: Self.account.davFilesUrl + "/My Alias",
            data: aliasData,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        rootItem.children = [remoteItem]
        remoteItem.parent = rootItem

        // contentType is empty — as it arrives from the server with no MIME type
        let itemMetadata = remoteItem.toItemMetadata(account: Self.account)
        XCTAssertTrue(itemMetadata.contentType.isEmpty)
        Self.dbManager.addItemMetadata(itemMetadata)

        let item = Item(
            metadata: itemMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (_, fetchedItemMaybe, error) = await item.fetchContents(dbManager: Self.dbManager)
        XCTAssertNil(error)
        let fetchedItem = try XCTUnwrap(fetchedItemMaybe)

        XCTAssertEqual(fetchedItem.contentType, UTType.aliasFile)

        let storedMetadata = Self.dbManager.itemMetadata(ocId: itemMetadata.ocId)
        XCTAssertEqual(storedMetadata?.contentType, UTType.aliasFile.identifier)
    }

    func testFetchDirectoryContents() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.injectMock(Self.account)

        let remoteDirectory = MockRemoteItem(
            identifier: "directory",
            versionIdentifier: "0",
            name: "directory",
            remotePath: Self.account.davFilesUrl + "/directory",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        let remoteDirectoryChildFile = MockRemoteItem(
            identifier: "childFile",
            versionIdentifier: "0",
            name: "file.txt",
            remotePath: remoteDirectory.remotePath + "/file.txt",
            data: "Hello, World!".data(using: .utf8),
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        let remoteDirectoryChildDirA = MockRemoteItem(
            identifier: "childDirectoryA",
            versionIdentifier: "0",
            name: "directoryA",
            remotePath: remoteDirectory.remotePath + "/directoryA",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        let remoteDirectoryChildDirB = MockRemoteItem(
            identifier: "childDirectoryB",
            versionIdentifier: "0",
            name: "directoryB",
            remotePath: remoteDirectory.remotePath + "/directoryB",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        let remoteDirectoryChildDirBChildFile = MockRemoteItem(
            identifier: "childDirectoryBChildFile",
            versionIdentifier: "0",
            name: "dirBfile.txt",
            remotePath: remoteDirectoryChildDirB.remotePath + "/dirBfile.txt",
            data: "Hello, World!".data(using: .utf8),
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        rootItem.children = [remoteDirectory]
        remoteDirectory.parent = rootItem
        remoteDirectory.children = [
            remoteDirectoryChildFile, remoteDirectoryChildDirA, remoteDirectoryChildDirB
        ]
        remoteDirectoryChildFile.parent = remoteDirectory
        remoteDirectoryChildDirA.parent = remoteDirectory
        remoteDirectoryChildDirB.parent = remoteDirectory
        remoteDirectoryChildDirB.children = [remoteDirectoryChildDirBChildFile]
        remoteDirectoryChildDirBChildFile.parent = remoteDirectoryChildDirB

        let directoryMetadata = remoteDirectory.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(directoryMetadata)

        let directoryChildFileMetadata =
            remoteDirectoryChildFile.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(directoryChildFileMetadata)

        let directoryChildDirAMetadata =
            remoteDirectoryChildDirA.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(directoryChildDirAMetadata)

        let directoryChildDirBMetadata =
            remoteDirectoryChildDirB.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(directoryChildDirBMetadata)

        let directoryChildDirBChildFileMetadata =
            remoteDirectoryChildDirBChildFile.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(directoryChildDirBChildFileMetadata)

        let item = Item(
            metadata: directoryMetadata,
            parentItemIdentifier: .rootContainer,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager
        )

        let (localPathMaybe, fetchedItemMaybe, error) =
            await item.fetchContents(dbManager: Self.dbManager)
        XCTAssertNil(error)
        let localPath = try XCTUnwrap(localPathMaybe)
        defer { try? FileManager.default.removeItem(at: localPath) }
        let fetchedItem = try XCTUnwrap(fetchedItemMaybe)

        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: directoryMetadata.ocId))

        XCTAssertEqual(fetchedItem.itemIdentifier, item.itemIdentifier)
        XCTAssertEqual(fetchedItem.filename, item.filename)
        XCTAssertEqual(fetchedItem.creationDate, item.creationDate)
        XCTAssertTrue(fetchedItem.isUploaded)
        XCTAssertTrue(fetchedItem.isDownloaded)

        let fm = FileManager.default
        var itemIsDir = ObjCBool(false)
        XCTAssertTrue(fm.fileExists(atPath: localPath.path, isDirectory: &itemIsDir))
        XCTAssertTrue(itemIsDir.boolValue)

        let itemChildFileUrl = localPath.appendingPathComponent("file.txt")
        let itemChildFilePath = itemChildFileUrl.path
        var itemChildFileIsDir = ObjCBool(false)
        XCTAssertTrue(fm.fileExists(atPath: itemChildFilePath, isDirectory: &itemChildFileIsDir))
        XCTAssertFalse(itemChildFileIsDir.boolValue)
        XCTAssertEqual(try Data(contentsOf: itemChildFileUrl), remoteDirectoryChildFile.data)

        let itemChildDirAPath = localPath.appendingPathComponent("directoryA").path
        var itemChildDirAIsDir = ObjCBool(false)
        XCTAssertTrue(fm.fileExists(atPath: itemChildDirAPath, isDirectory: &itemChildDirAIsDir))
        XCTAssertTrue(itemChildDirAIsDir.boolValue)

        let itemChildDirBUrl = localPath.appendingPathComponent("directoryB")
        let itemChildDirBPath = itemChildDirBUrl.path
        var itemChildDirBIsDir = ObjCBool(false)
        XCTAssertTrue(fm.fileExists(atPath: itemChildDirBPath, isDirectory: &itemChildDirBIsDir))
        XCTAssertTrue(itemChildDirBIsDir.boolValue)

        let itemChildDirBChildFileUrl = itemChildDirBUrl.appendingPathComponent("dirBfile.txt")
        let itemChildDirBChildFilePath = itemChildDirBChildFileUrl.path
        var itemChildDirBChildFileIsDir = ObjCBool(false)
        XCTAssertTrue(fm.fileExists(
            atPath: itemChildDirBChildFilePath, isDirectory: &itemChildDirBChildFileIsDir
        ))
        XCTAssertFalse(itemChildDirBChildFileIsDir.boolValue)
        XCTAssertEqual(
            try Data(contentsOf: itemChildDirBChildFileUrl), remoteDirectoryChildDirBChildFile.data
        )

        await reconcileBeforeTheSystemReportsTheDownloads()
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: directoryChildFileMetadata.ocId)?.downloaded, true, "A reconciliation before the system reports the download must not undo it.")
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: directoryChildDirBChildFileMetadata.ocId)?.downloaded, true, "A reconciliation before the system reports the download must not undo it.")
    }
}
