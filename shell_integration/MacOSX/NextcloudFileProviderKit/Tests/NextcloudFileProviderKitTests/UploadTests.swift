//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
@preconcurrency import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
@testable import NextcloudKit
import os
import TestInterface
import XCTest

final class UploadTests: NextcloudFileProviderKitTestCase {
    private struct UploadHTTPEvent: Sendable {
        let http: MockHTTPURLProtocol
    }

    static let account = Account(user: "user", id: "id", serverUrl: "test.cloud.com", password: "1234")
    static let dbManager = try! FilesDatabaseManager(account: account, databaseDirectory: makeDatabaseDirectory(), fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"), log: FileProviderLogMock())

    override func setUp() {
        super.setUp()
        setUpDatabase(Self.dbManager)
    }

    /// - Parameter stagedFileSize: The size the upload area reports for `.file` of an existing staging folder, the sum of its chunks.
    private func makeChunkUploadHTTP(
        observeStoppingChunk: String? = nil,
        observeUploadFolderLookup: Bool = false,
        destinationLookupStatus: Int? = nil,
        failChunkFolderProbe: Bool = false,
        webroot: String = "",
        stagedFileSize: Int64? = nil
    ) throws -> (
        account: Account,
        kit: NextcloudKit,
        requests: AsyncStream<UploadHTTPEvent>,
        stoppedRequests: AsyncStream<URLRequest>,
        cleanup: @Sendable () -> Void
    ) {
        let host = "\(UUID().uuidString.lowercased()).example.invalid"
        let account = Account(user: "user", id: "id", serverUrl: "https://\(host)\(webroot)", password: "password")
        let parentPath = try XCTUnwrap(URL(string: account.davFilesUrl)).path
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockHTTPURLProtocol.self]
        let session = Alamofire.Session(configuration: configuration)
        let kit = NextcloudKit()
        kit.nkCommonInstance.nksessions.append(NKSession(
            nkCommonInstance: kit.nkCommonInstance,
            urlBase: account.serverUrl,
            user: account.username,
            userId: account.id,
            password: account.password,
            account: account.ncKitAccount,
            userAgent: "UploadTests",
            groupIdentifier: "",
            httpMaximumConnectionsPerHost: 1,
            httpMaximumConnectionsPerHostInDownload: 1,
            httpMaximumConnectionsPerHostInUpload: 1,
            sessionDataOverride: session
        ))

        let (requests, requestEvents) = AsyncStream<UploadHTTPEvent>.makeStream()
        let (stoppedRequests, stopEvents) = AsyncStream<URLRequest>.makeStream()
        MockHTTPURLProtocol.setHandlers(
            forHost: host,
            start: { http in
                let request = http.request
                guard request.httpMethod == "PROPFIND", let path = request.url?.path else {
                    requestEvents.yield(UploadHTTPEvent(http: http))
                    return
                }

                let respondsToUploadFolder = !observeUploadFolderLookup && path.hasPrefix("/remote.php/dav/uploads/")
                if path == parentPath || respondsToUploadFolder {
                    if respondsToUploadFolder, failChunkFolderProbe {
                        http.respond(status: 412)
                        return
                    }
                    let prop = if let stagedFileSize, path.hasSuffix("/.file") {
                        "<d:resourcetype/><d:getcontentlength>\(stagedFileSize)</d:getcontentlength>"
                    } else {
                        "<d:resourcetype><d:collection/></d:resourcetype><d:quota-available-bytes>1024</d:quota-available-bytes>"
                    }
                    let listing = """
                    <d:multistatus xmlns:d="DAV:">
                      <d:response><d:href>\(path)/</d:href><d:propstat>
                        <d:prop>\(prop)</d:prop>
                        <d:status>HTTP/1.1 200 OK</d:status>
                      </d:propstat></d:response>
                    </d:multistatus>
                    """
                    http.respond(status: 207, headers: ["Content-Type": "application/xml"], body: Data(listing.utf8))
                } else if let destinationLookupStatus, path.hasPrefix(parentPath + "/") {
                    http.respond(status: destinationLookupStatus)
                } else {
                    requestEvents.yield(UploadHTTPEvent(http: http))
                }
            },
            stop: { request in
                if request.httpMethod == "PUT", request.url?.lastPathComponent == observeStoppingChunk {
                    stopEvents.yield(request)
                }
            }
        )
        let cleanup: @Sendable () -> Void = {
            session.session.invalidateAndCancel()
            MockHTTPURLProtocol.removeHandlers(forHost: host)
            requestEvents.finish()
            stopEvents.finish()
        }
        return (account, kit, requests, stoppedRequests, cleanup)
    }

    private func startChunkUpload(
        fileURL: URL,
        destination: URL,
        kit: NextcloudKit,
        account: Account,
        itemIdentifier: String,
        modificationDate: Date,
        options: NKRequestOptions = .init(),
        creatingNewFile: Bool = false,
        destinationEtag: String? = nil,
        progress: Progress = .init(),
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void = { _ in },
        destinationWriteStartHandler: @Sendable @escaping () -> Void = {}
    ) -> Task<(
        ocId: String?,
        etag: String?,
        date: Date?,
        size: Int64?,
        failure: UploadFailure?,
        createAttempt: PendingCreateUploadRecord?
    ), Never> {
        let dbManager = Self.dbManager
        return Task.detached { @Sendable in
            await NextcloudFileProviderKit.upload(
                fileLocatedAt: fileURL.path,
                toRemotePath: destination.absoluteString.removingPercentEncoding ?? destination.absoluteString,
                usingRemoteInterface: kit,
                withAccount: account,
                inChunksSized: 3,
                forItemWithIdentifier: itemIdentifier,
                dbManager: dbManager,
                progress: progress,
                modificationDate: modificationDate,
                options: options,
                creatingNewFile: creatingNewFile,
                destinationEtag: destinationEtag,
                log: FileProviderLogMock(),
                taskHandler: taskHandler,
                destinationWriteStartHandler: destinationWriteStartHandler
            )
        }
    }

    private func nextUploadRequest(
        from requests: AsyncStream<UploadHTTPEvent>,
        method: String,
        name: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> MockHTTPURLProtocol {
        let event = try await nextTestValue(from: requests)
        let http = try XCTUnwrap(event, file: file, line: line).http
        XCTAssertEqual(http.request.httpMethod, method, file: file, line: line)
        XCTAssertEqual(http.request.url?.lastPathComponent, name, file: file, line: line)
        return http
    }

    private func assertDestination(
        _ actual: URL?,
        matches expected: URL,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(actual?.scheme, expected.scheme, file: file, line: line)
        XCTAssertEqual(actual?.host, expected.host, file: file, line: line)
        // The SDK can emit redundant separators when assembling a file at the DAV root.
        XCTAssertEqual(actual?.pathComponents, expected.pathComponents, file: file, line: line)
    }

    func testChunkedUploadRecoversMaskedDestinationPreconditionFailure() async throws {
        let (account, kit, requests, _, cleanup) = try makeChunkUploadHTTP(failChunkFolderProbe: true)
        defer { cleanup() }
        let data = Data(repeating: 1, count: 8)
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let itemIdentifier = UUID().uuidString
        let modificationDate = Date(timeIntervalSince1970: 1_700_000_000)
        let uploadId = chunkUploadIdentifier(forItemWithIdentifier: itemIdentifier, fileSize: Int64(data.count), modificationDate: modificationDate)
        defer { try? kit.removeLocalChunks(remoteChunkStoreFolderName: uploadId) }
        let destination = try XCTUnwrap(URL(string: account.davFilesUrl + "/file.txt"))
        let etag = "version"
        let lock = "<opaquelocktoken:edit-lock>"
        let options = NKRequestOptions(customHeader: ["If": "<\(destination)> (\(lock))"])
        let destinationWriteStarted = OSAllocatedUnfairLock(initialState: false)
        let upload = startChunkUpload(
            fileURL: fileURL,
            destination: destination,
            kit: kit,
            account: account,
            itemIdentifier: itemIdentifier,
            modificationDate: modificationDate,
            options: options,
            destinationEtag: etag,
            destinationWriteStartHandler: { destinationWriteStarted.withLock { $0 = true } }
        )
        defer { upload.cancel() }

        let probe = try await nextUploadRequest(from: requests, method: "PROPFIND", name: "file.txt")
        assertDestination(probe.request.url, matches: destination)
        XCTAssertEqual(probe.request.value(forHTTPHeaderField: "If"), "<\(destination)> (\(lock) [\"\(etag)\"])")
        XCTAssertNil(probe.request.value(forHTTPHeaderField: "If-Match"))
        XCTAssertNil(probe.request.value(forHTTPHeaderField: "Destination"))
        probe.respond(status: 412)

        let result = try await testTaskValue(of: upload)
        XCTAssertEqual(result.failure?.underlyingError.isPreconditionFailedError, true)
        XCTAssertNil(result.ocId)
        XCTAssertFalse(destinationWriteStarted.withLock { $0 })
    }

    private func checkCancellationDuringChunkAssembly(
        moveStatus: Int,
        headers: [String: String] = [:],
        readbackAttempts: Int = 0,
        expectedError: NKError
    ) async throws {
        let (account, kit, requests, _, cleanup) = try makeChunkUploadHTTP()
        defer { cleanup() }
        let data = Data(repeating: 1, count: 8)
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let itemIdentifier = UUID().uuidString
        let modificationDate = Date(timeIntervalSince1970: 1_700_000_000)
        let uploadId = chunkUploadIdentifier(forItemWithIdentifier: itemIdentifier, fileSize: Int64(data.count), modificationDate: modificationDate)
        defer { try? kit.removeLocalChunks(remoteChunkStoreFolderName: uploadId) }
        let destination = try XCTUnwrap(URL(string: account.davFilesUrl + "/file.txt"))
        let upload = startChunkUpload(
            fileURL: fileURL,
            destination: destination,
            kit: kit,
            account: account,
            itemIdentifier: itemIdentifier,
            modificationDate: modificationDate
        )
        defer { upload.cancel() }

        for name in ["1", "2", "3"] {
            let chunk = try await nextUploadRequest(from: requests, method: "PUT", name: name)
            chunk.respond(status: 201)
        }
        let move = try await nextUploadRequest(from: requests, method: "MOVE", name: ".file")
        assertDestination(move.request.value(forHTTPHeaderField: "Destination").flatMap { URL(string: $0) }, matches: destination)
        if readbackAttempts == 0 {
            upload.cancel()
        }
        move.respond(status: moveStatus, headers: headers)

        for attempt in 0 ..< readbackAttempts {
            let readback = try await nextUploadRequest(from: requests, method: "PROPFIND", name: "file.txt")
            assertDestination(readback.request.url, matches: destination)
            if attempt == 0 {
                upload.cancel()
            }
            readback.respond(status: 404)
        }

        let result = try await testTaskValue(of: upload)
        XCTAssertEqual(result.failure?.underlyingError.errorCode, expectedError == .success ? nil : expectedError.errorCode)
        XCTAssertEqual(result.ocId, headers["OC-FileID"])
        XCTAssertEqual(result.etag, headers["OC-ETag"])
        XCTAssertEqual(result.size, expectedError == .success ? Int64(data.count) : nil)
        XCTAssertTrue(try XCTUnwrap(Self.dbManager.remoteFileChunks(uploadId: uploadId)).isEmpty)
    }

    func testConditionalWritePreservesValidOpaqueETags() {
        XCTAssertEqual(etagForConditionalWrite(#""a\b""#), #"a\b"#)
        XCTAssertNil(etagForConditionalWrite(#""trailing\""#))
        XCTAssertNil(etagForConditionalWrite(#"W/"weak""#))
    }

    func testExclusiveChunkedEditUsesNonOverwritingAssembly() async throws {
        let (account, kit, requests, _, cleanup) = try makeChunkUploadHTTP()
        defer { cleanup() }
        let data = Data(repeating: 1, count: 4)
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let itemIdentifier = UUID().uuidString
        let modificationDate = Date(timeIntervalSince1970: 1_700_000_000)
        let destination = try XCTUnwrap(URL(string: account.davFilesUrl + "/file.txt"))
        let cancellation = NetworkOperationCancellation(log: FileProviderLogMock())
        let checksum = try CreateUploadChecksum.header(forFileAt: fileURL.path, cancellation: cancellation)
        let uploadId = chunkUploadIdentifier(
            forItemWithIdentifier: itemIdentifier,
            fileSize: Int64(data.count),
            modificationDate: modificationDate,
            version: (destination.absoluteString, checksum)
        )
        defer { try? kit.removeLocalChunks(remoteChunkStoreFolderName: uploadId) }
        let options = NKRequestOptions(customHeader: ["If-None-Match": "*", "X-Custom": "unchanged"])
        let destinationWriteStarted = OSAllocatedUnfairLock(initialState: false)
        let upload = startChunkUpload(
            fileURL: fileURL,
            destination: destination,
            kit: kit,
            account: account,
            itemIdentifier: itemIdentifier,
            modificationDate: modificationDate,
            options: options,
            destinationWriteStartHandler: { destinationWriteStarted.withLock { $0 = true } }
        )
        defer { upload.cancel() }

        for name in ["1", "2"] {
            let chunk = try await nextUploadRequest(from: requests, method: "PUT", name: name)
            XCTAssertEqual(chunk.request.url?.deletingLastPathComponent().lastPathComponent, uploadId)
            XCTAssertNil(chunk.request.value(forHTTPHeaderField: "If-None-Match"))
            XCTAssertEqual(chunk.request.value(forHTTPHeaderField: "X-Custom"), "unchanged")
            XCTAssertFalse(destinationWriteStarted.withLock { $0 })
            chunk.respond(status: 201)
        }
        let assembly = try await nextUploadRequest(from: requests, method: "MOVE", name: ".file")
        XCTAssertEqual(assembly.request.value(forHTTPHeaderField: "Overwrite"), "F")
        XCTAssertNil(assembly.request.value(forHTTPHeaderField: "If-None-Match"))
        XCTAssertTrue(destinationWriteStarted.withLock { $0 })
        assembly.respond(status: 412)
        let occupied = try await nextUploadRequest(from: requests, method: "PROPFIND", name: "file.txt")
        XCTAssertNil(occupied.request.value(forHTTPHeaderField: "If-None-Match"))
        let listing = """
        <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
          <d:response><d:href>\(destination.path)</d:href><d:propstat>
            <d:prop><oc:id>existing-id</oc:id><d:getetag>"existing-etag"</d:getetag></d:prop>
            <d:status>HTTP/1.1 200 OK</d:status>
          </d:propstat></d:response>
        </d:multistatus>
        """
        occupied.respond(status: 207, headers: ["Content-Type": "application/xml"], body: Data(listing.utf8))
        let result = try await testTaskValue(of: upload)
        guard case let .destinationCollision(error, metadata) = result.failure else {
            return XCTFail("Expected the existing destination to reject assembly.")
        }
        XCTAssertEqual(error.errorCode, 412)
        XCTAssertEqual(metadata?.ocId, "existing-id")
        XCTAssertNil(result.createAttempt)
        XCTAssertNil(Self.dbManager.pendingCreateUpload(itemIdentifier: itemIdentifier))
    }

    func testCancellationDuringUploadCancelsNetworkHandlesAndAllowsRetry() async throws {
        let fileUrl = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let data = Data(repeating: 1, count: 8)
        try data.write(to: fileUrl)
        defer { try? FileManager.default.removeItem(at: fileUrl) }
        let root = MockRemoteItem.rootItem(account: Self.account)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: root)
        let progress = Progress()
        let session = Session(startRequestsImmediately: false)
        let request = session.upload(Data(), to: "https://example.invalid/resource")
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
            XCTAssertTrue(cancelled, "Cancellation must reach the upload operation")
        }
        let itemIdentifier = UUID().uuidString

        let result = await NextcloudFileProviderKit.upload(
            fileLocatedAt: fileUrl.path,
            toRemotePath: Self.account.davFilesUrl + "/file.txt",
            usingRemoteInterface: remoteInterface,
            withAccount: Self.account,
            inChunksSized: data.count,
            forItemWithIdentifier: itemIdentifier,
            dbManager: Self.dbManager,
            progress: progress,
            log: FileProviderLogMock()
        )

        XCTAssertEqual(result.failure?.underlyingError.errorCode, NSURLErrorCancelled)
        XCTAssertNil(result.ocId)
        let cancellationCode = try await nextTestValue(from: networkCompletion)
        XCTAssertEqual(cancellationCode, NSURLErrorCancelled)
        XCTAssertTrue(request.isCancelled)
        XCTAssertNil(progress.cancellationHandler)
        XCTAssertNil(progress.pausingHandler)
        XCTAssertNil(progress.resumingHandler)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 1)
        XCTAssertTrue(root.children.isEmpty)

        remoteInterface.uploadHandler = nil
        remoteInterface.uploadRequest = nil
        remoteInterface.uploadTask = nil
        let retry = await NextcloudFileProviderKit.upload(
            fileLocatedAt: fileUrl.path,
            toRemotePath: Self.account.davFilesUrl + "/file.txt",
            usingRemoteInterface: remoteInterface,
            withAccount: Self.account,
            inChunksSized: data.count,
            forItemWithIdentifier: itemIdentifier,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        XCTAssertNil(retry.failure)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 2)
        XCTAssertEqual(root.children.count, 1)
        XCTAssertEqual(root.children.first?.data, data)
    }

    func testCancellingChunkUploadStopsInFlightPUTAndResumesRemainingChunks() async throws {
        let (account, kit, requests, stoppedRequests, cleanup) = try makeChunkUploadHTTP(observeStoppingChunk: "2")
        defer { cleanup() }
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let data = Data(repeating: 1, count: 8)
        try data.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let itemIdentifier = UUID().uuidString
        let modificationDate = Date(timeIntervalSince1970: 1_700_000_000)
        let uploadId = chunkUploadIdentifier(forItemWithIdentifier: itemIdentifier, fileSize: Int64(data.count), modificationDate: modificationDate)
        let chunksDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(uploadId, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: chunksDirectory) }
        let progress = Progress()
        let (putTasks, taskEvents) = AsyncStream<URLSessionTask>.makeStream()
        defer { taskEvents.finish() }
        let destination = try XCTUnwrap(URL(string: account.davFilesUrl + "/file.txt"))
        let upload = startChunkUpload(
            fileURL: fileURL,
            destination: destination,
            kit: kit,
            account: account,
            itemIdentifier: itemIdentifier,
            modificationDate: modificationDate,
            progress: progress,
            taskHandler: { task in
                if task.originalRequest?.httpMethod == "PUT", task.originalRequest?.url?.lastPathComponent == "2" {
                    taskEvents.yield(task)
                }
            }
        )
        defer { upload.cancel() }

        let first = try await nextUploadRequest(from: requests, method: "PUT", name: "1")
        first.respond(status: 201)
        let interrupted = try await nextUploadRequest(from: requests, method: "PUT", name: "2")
        let reportedTask = try await nextTestValue(from: putTasks)
        XCTAssertEqual(try XCTUnwrap(reportedTask).originalRequest?.url, interrupted.request.url)
        progress.cancel()

        let stopped = try await nextTestValue(from: stoppedRequests)
        XCTAssertEqual(try XCTUnwrap(stopped).url, interrupted.request.url)
        let result = try await testTaskValue(of: upload)
        XCTAssertEqual(result.failure?.underlyingError.errorCode, NSURLErrorCancelled)
        XCTAssertNil(result.ocId)
        XCTAssertNil(progress.cancellationHandler)
        let remainingChunks = try XCTUnwrap(Self.dbManager.remoteFileChunks(uploadId: uploadId))
        XCTAssertEqual(remainingChunks.map(\.fileName).sorted(), ["2", "3"])
        for chunk in remainingChunks {
            XCTAssertTrue(FileManager.default.fileExists(atPath: chunksDirectory.appendingPathComponent(chunk.fileName).path))
        }

        let retry = startChunkUpload(
            fileURL: fileURL,
            destination: destination,
            kit: kit,
            account: account,
            itemIdentifier: itemIdentifier,
            modificationDate: modificationDate
        )
        defer { retry.cancel() }

        for name in ["2", "3"] {
            let chunk = try await nextUploadRequest(from: requests, method: "PUT", name: name)
            chunk.respond(status: 201)
        }
        let move = try await nextUploadRequest(from: requests, method: "MOVE", name: ".file")
        assertDestination(move.request.value(forHTTPHeaderField: "Destination").flatMap { URL(string: $0) }, matches: destination)
        move.respond(status: 201, headers: ["OC-FileID": "assembled-id", "OC-ETag": "assembled-etag"])

        let retried = try await testTaskValue(of: retry)
        XCTAssertNil(retried.failure)
        XCTAssertEqual(retried.ocId, "assembled-id")
        XCTAssertEqual(retried.etag, "assembled-etag")
        XCTAssertEqual(retried.size, Int64(data.count))
        XCTAssertTrue(try XCTUnwrap(Self.dbManager.remoteFileChunks(uploadId: uploadId)).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: chunksDirectory.path))
    }

    func testCancellationDuringPreflightDoesNotStartUpload() async throws {
        let fileUrl = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(repeating: 1, count: 8).write(to: fileUrl)
        defer { try? FileManager.default.removeItem(at: fileUrl) }
        let root = MockRemoteItem.rootItem(account: Self.account)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: root)
        let progress = Progress()
        remoteInterface.enumerateHandler = {
            progress.cancel()
            let cancelled = await waitForCancellation()
            XCTAssertTrue(cancelled, "Cancellation must reach the quota lookup")
        }

        let result = await NextcloudFileProviderKit.upload(
            fileLocatedAt: fileUrl.path,
            toRemotePath: Self.account.davFilesUrl + "/file.txt",
            usingRemoteInterface: remoteInterface,
            withAccount: Self.account,
            inChunksSized: 8,
            forItemWithIdentifier: UUID().uuidString,
            dbManager: Self.dbManager,
            progress: progress,
            log: FileProviderLogMock()
        )

        XCTAssertEqual(result.failure?.underlyingError.errorCode, NSURLErrorCancelled)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 0)
        XCTAssertTrue(root.children.isEmpty)
    }

    func testCancellationErrorMappingForCollisions() async {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: MockRemoteItem.rootItem(account: Self.account))
        let error = NKError(errorCode: NSURLErrorCancelled, errorDescription: "Cancelled")
        let mappedError = await error.fileProviderError(
            handlingCollisionAgainstItemInRemotePath: Self.account.davFilesUrl + "/file.txt",
            dbManager: Self.dbManager,
            remoteInterface: remoteInterface,
            log: FileProviderLogMock()
        )
        XCTAssertEqual((mappedError as? CocoaError)?.code, .userCancelled)
    }

    func testChunkPreparationErrorMappingForCollisionsWithoutCancellation() async {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: MockRemoteItem.rootItem(account: Self.account))
        for description in ["Files empty.", "Chunking was cancelled."] {
            let error = NKError(errorCode: -5, errorDescription: description)
            let mappedError = await error.fileProviderError(
                handlingCollisionAgainstItemInRemotePath: Self.account.davFilesUrl + "/file.txt",
                dbManager: Self.dbManager,
                remoteInterface: remoteInterface,
                log: FileProviderLogMock()
            )
            XCTAssertEqual((mappedError as? NSFileProviderError)?.code, .cannotSynchronize)
            XCTAssertNotEqual((mappedError as? CocoaError)?.code, .userCancelled)
        }
        XCTAssertEqual(remoteInterface.readOperationCount, 0)
    }

    func testCancellationDuringChunkPreparationReturnsCancellation() async throws {
        let fileUrl = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(repeating: 1, count: 8).write(to: fileUrl)
        defer { try? FileManager.default.removeItem(at: fileUrl) }
        let root = MockRemoteItem.rootItem(account: Self.account)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: root)
        let progress = Progress()
        remoteInterface.chunkPreparationHandler = {
            progress.cancel()
            let cancelled = await waitForCancellation()
            XCTAssertTrue(cancelled, "Chunk preparation must receive cancellation")
        }

        let result = await NextcloudFileProviderKit.upload(
            fileLocatedAt: fileUrl.path,
            toRemotePath: Self.account.davFilesUrl + "/file.txt",
            usingRemoteInterface: remoteInterface,
            withAccount: Self.account,
            inChunksSized: 3,
            forItemWithIdentifier: UUID().uuidString,
            dbManager: Self.dbManager,
            progress: progress,
            log: FileProviderLogMock()
        )

        XCTAssertEqual(result.failure?.underlyingError.errorCode, NSURLErrorCancelled)
        XCTAssertEqual((result.failure?.underlyingError.fileProviderError(handlingNoSuchItemErrorUsingItemIdentifier: .init("file")) as? CocoaError)?.code, .userCancelled)
        XCTAssertNil(result.ocId)
        XCTAssertTrue(progress.isCancelled)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 0)
        XCTAssertTrue(root.children.isEmpty)
        XCTAssertTrue(remoteInterface.chunkUploadDirectories.isEmpty)
    }

    func testChunkPreparationErrorsArePreserved() async throws {
        let fileUrl = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(repeating: 1, count: 8).write(to: fileUrl)
        defer { try? FileManager.default.removeItem(at: fileUrl) }
        let emptyChunksError = NKError(error: NSError(
            domain: "chunkedFile",
            code: -5,
            userInfo: [NSLocalizedDescriptionKey: "Files empty."]
        ))
        let scenarios = [
            (NKError(errorCode: -4, errorDescription: "Could not write chunks."), false),
            (emptyChunksError, false),
            (NKError(errorCode: -5, errorDescription: "Chunking was cancelled."), false),
            (emptyChunksError, true)
        ]
        for (preparationError, cancelProgress) in scenarios {
            let root = MockRemoteItem.rootItem(account: Self.account)
            let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: root)
            remoteInterface.chunkPreparationError = preparationError
            let progress = Progress()
            if cancelProgress {
                remoteInterface.chunkPreparationHandler = { progress.cancel() }
            }

            let result = await NextcloudFileProviderKit.upload(
                fileLocatedAt: fileUrl.path,
                toRemotePath: Self.account.davFilesUrl + "/file.txt",
                usingRemoteInterface: remoteInterface,
                withAccount: Self.account,
                inChunksSized: 3,
                forItemWithIdentifier: UUID().uuidString,
                dbManager: Self.dbManager,
                progress: progress,
                log: FileProviderLogMock()
            )

            XCTAssertEqual(result.failure?.underlyingError.errorCode, preparationError.errorCode)
            XCTAssertEqual(result.failure?.underlyingError.errorDescription, preparationError.errorDescription)
            let mappedError = result.failure?.underlyingError.fileProviderError(handlingNoSuchItemErrorUsingItemIdentifier: .init("file"))
            XCTAssertEqual((mappedError as? NSFileProviderError)?.code, .cannotSynchronize)
            XCTAssertNotEqual((mappedError as? CocoaError)?.code, .userCancelled)
            XCTAssertEqual(progress.isCancelled, cancelProgress)
            XCTAssertNil(result.ocId)
            XCTAssertEqual(remoteInterface.uploadOperationCount, 0)
            XCTAssertTrue(root.children.isEmpty)
        }
    }

    private func checkChunkedCreatePreconditionFailure(on failingMethod: String) async throws {
        let (account, kit, requests, _, cleanup) = try makeChunkUploadHTTP()
        defer { cleanup() }
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1, 2, 3, 4]).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let destination = try XCTUnwrap(URL(string: account.davFilesUrl + "/file.txt"))
        let upload = startChunkUpload(
            fileURL: fileURL,
            destination: destination,
            kit: kit,
            account: account,
            itemIdentifier: UUID().uuidString,
            modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
            creatingNewFile: true
        )
        defer { upload.cancel() }

        let preflight = try await nextUploadRequest(from: requests, method: "PROPFIND", name: "file.txt")
        preflight.respond(status: failingMethod == "PUT" ? 404 : 503)
        let firstChunk = try await nextUploadRequest(from: requests, method: "PUT", name: "1")
        let uploadId = try XCTUnwrap(firstChunk.request.url?.deletingLastPathComponent().lastPathComponent)
        defer { try? kit.removeLocalChunks(remoteChunkStoreFolderName: uploadId) }

        if failingMethod == "PUT" {
            firstChunk.respond(
                status: 412,
                headers: ["Content-Type": "application/xml"],
                body: Data("""
                <d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns">
                    <s:message>Missing metadata for chunked upload.</s:message>
                </d:error>
                """.utf8)
            )
        } else {
            firstChunk.respond(status: 201)
            let secondChunk = try await nextUploadRequest(from: requests, method: "PUT", name: "2")
            secondChunk.respond(status: 201)
            let move = try await nextUploadRequest(from: requests, method: "MOVE", name: ".file")
            XCTAssertEqual(move.request.value(forHTTPHeaderField: "Overwrite"), "F")
            assertDestination(move.request.value(forHTTPHeaderField: "Destination").flatMap { URL(string: $0) }, matches: destination)
            // A JSON error lacks the request context NextcloudKit uses when parsing XML errors.
            move.respond(
                status: 412,
                headers: ["Content-Type": "application/json"],
                body: Data(#"{"message":"Destination exists"}"#.utf8)
            )
            let collisionLookup = try await nextUploadRequest(from: requests, method: "PROPFIND", name: "file.txt")
            collisionLookup.respond(status: 404)
        }

        let result = try await testTaskValue(of: upload)
        XCTAssertNil(result.ocId)
        switch (failingMethod, result.failure) {
            case let ("PUT", .other(error)), let ("MOVE", .destinationCollision(error, _)):
                XCTAssertEqual(error.errorCode, 412)
            default:
                XCTFail("Unexpected upload failure for \(failingMethod): \(String(describing: result.failure))")
        }
    }

    func testChunkPutPreconditionFailureIsNotDestinationCollision() async throws {
        try await checkChunkedCreatePreconditionFailure(on: "PUT")
    }

    func testChunkMovePreconditionFailureIsDestinationCollision() async throws {
        try await checkChunkedCreatePreconditionFailure(on: "MOVE")
    }

    private func checkConditionalChunkedOverwrite(moveStatus: Int) async throws {
        let (account, kit, requests, _, cleanup) = try makeChunkUploadHTTP(observeUploadFolderLookup: true)
        defer { cleanup() }
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1, 2, 3, 4]).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let uploadId = UUID().uuidString
        defer { try? kit.removeLocalChunks(remoteChunkStoreFolderName: uploadId) }
        let fileName = "file + draft.txt"
        let destination = account.davFilesUrl + "/" + fileName
        let encodedDestination = try XCTUnwrap(destination.urlEncoded)
        let destinationURL = try XCTUnwrap(URL(string: encodedDestination))
        let etag = "base-etag"
        let options = NKRequestOptions()
        let upload = Task.detached {
            await kit.chunkedUpload(
                localPath: fileURL.path,
                remotePath: destination,
                remoteChunkStoreFolderName: uploadId,
                chunkSize: 3,
                remainingChunks: [],
                overwrite: true,
                destinationEtag: etag,
                account: account,
                options: options,
                log: FileProviderLogMock()
            )
        }
        defer { upload.cancel() }

        let stagingRequests = [
            (method: "PROPFIND", name: uploadId, status: 404),
            (method: "MKCOL", name: uploadId, status: 201),
            (method: "PUT", name: "1", status: 201),
            (method: "PUT", name: "2", status: 201)
        ]
        for request in stagingRequests {
            let http = try await nextUploadRequest(from: requests, method: request.method, name: request.name)
            XCTAssertNil(http.request.value(forHTTPHeaderField: "If"))
            XCTAssertNil(http.request.value(forHTTPHeaderField: "If-Match"))
            http.respond(status: request.status)
        }

        let move = try await nextUploadRequest(from: requests, method: "MOVE", name: ".file")
        let moveDestination = try XCTUnwrap(move.request.value(forHTTPHeaderField: "Destination"))
        let taggedCondition = "<\(moveDestination)> ([\"\(etag)\"])"
        XCTAssertEqual(move.request.value(forHTTPHeaderField: "If"), taggedCondition)
        XCTAssertNil(move.request.value(forHTTPHeaderField: "If-Match"))
        XCTAssertEqual(move.request.value(forHTTPHeaderField: "Overwrite"), "T")
        assertDestination(URL(string: moveDestination), matches: destinationURL)
        if moveStatus == 412 {
            move.respond(status: moveStatus)
            let result = try await testTaskValue(of: upload)
            XCTAssertNil(result.file)
            guard case let .destinationCollision(error, _) = result.failure else {
                return XCTFail("Expected a destination collision for the rejected guarded MOVE")
            }
            XCTAssertEqual(error.errorCode, 412)
            return
        }
        move.respond(status: moveStatus)

        let readback = try await nextUploadRequest(from: requests, method: "PROPFIND", name: fileName)
        XCTAssertNil(readback.request.value(forHTTPHeaderField: "If"))
        XCTAssertNil(readback.request.value(forHTTPHeaderField: "If-Match"))
        assertDestination(readback.request.url, matches: destinationURL)
        let listing = """
        <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
          <d:response><d:href>\(destinationURL.path(percentEncoded: true))</d:href><d:propstat>
            <d:prop><oc:id>existing-id</oc:id><d:getetag>"new-etag"</d:getetag></d:prop>
            <d:status>HTTP/1.1 200 OK</d:status>
          </d:propstat></d:response>
        </d:multistatus>
        """
        readback.respond(status: 207, headers: ["Content-Type": "application/xml"], body: Data(listing.utf8))

        let result = try await testTaskValue(of: upload)
        XCTAssertNil(result.failure)
        XCTAssertEqual(result.file?.ocId, "existing-id")
        XCTAssertEqual(result.file?.etag, "new-etag")
        XCTAssertNil(options.customHeader?["If"])
    }

    func testConditionalChunkedOverwriteRejectsUnrepresentableETag() async throws {
        let (account, kit, _, _, cleanup) = try makeChunkUploadHTTP()
        defer { cleanup() }
        let result = await kit.chunkedUpload(
            localPath: "unused",
            remotePath: account.davFilesUrl + "/file.txt",
            remoteChunkStoreFolderName: UUID().uuidString,
            chunkSize: 3,
            remainingChunks: [],
            overwrite: true,
            destinationEtag: "provider]version",
            account: account,
            options: .init(),
            log: FileProviderLogMock()
        )

        XCTAssertNil(result.file)
        XCTAssertNil(result.chunksDirectory)
        XCTAssertEqual(result.failure?.underlyingError, .urlError)
    }

    func testConditionalChunkedOverwriteChecksTheDestinationAndOmitsGuardOnReadback() async throws {
        try await checkConditionalChunkedOverwrite(moveStatus: 204)
    }

    func testConditionalChunkedOverwriteChecksTheDestinationAndSurfacesARejectedMove() async throws {
        try await checkConditionalChunkedOverwrite(moveStatus: 412)
    }

    func testRenamedChunkedCreateStartsFreshUploadSession() async throws {
        let (account, kit, requests, _, cleanup) = try makeChunkUploadHTTP(observeUploadFolderLookup: true)
        defer { cleanup() }
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1, 2, 3, 4]).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let parent = try XCTUnwrap(URL(string: account.davFilesUrl))
        let itemIdentifier = UUID().uuidString
        let modificationDate = Date(timeIntervalSince1970: 1_700_000_000)
        var uploadFolders = Set<URL>()

        for (filename, moveStatus) in [("file.txt", 412), ("file 2.txt", 201)] {
            let destination = parent.appendingPathComponent(filename)
            let upload = startChunkUpload(
                fileURL: fileURL,
                destination: destination,
                kit: kit,
                account: account,
                itemIdentifier: itemIdentifier,
                modificationDate: modificationDate,
                creatingNewFile: true
            )
            defer { upload.cancel() }

            let preflight = try await nextUploadRequest(from: requests, method: "PROPFIND", name: filename)
            preflight.respond(status: 404)
            let lookup = try await nextTestValue(from: requests)
            let folderLookup = try XCTUnwrap(lookup).http
            XCTAssertEqual(folderLookup.request.httpMethod, "PROPFIND")
            let uploadFolder = try XCTUnwrap(folderLookup.request.url)
            guard uploadFolders.insert(uploadFolder).inserted else {
                XCTFail("Retried a different destination with the original upload folder.")
                return
            }
            folderLookup.respond(status: 404)
            let createFolder = try await nextUploadRequest(from: requests, method: "MKCOL", name: uploadFolder.lastPathComponent)
            assertDestination(createFolder.request.value(forHTTPHeaderField: "Destination").flatMap { URL(string: $0) }, matches: destination)
            createFolder.respond(status: 201)
            defer { try? kit.removeLocalChunks(remoteChunkStoreFolderName: uploadFolder.lastPathComponent) }

            for part in ["1", "2"] {
                let chunk = try await nextUploadRequest(from: requests, method: "PUT", name: part)
                XCTAssertEqual(chunk.request.url?.deletingLastPathComponent().pathComponents, uploadFolder.pathComponents)
                chunk.respond(status: 201)
            }
            let move = try await nextUploadRequest(from: requests, method: "MOVE", name: ".file")
            XCTAssertEqual(move.request.value(forHTTPHeaderField: "Overwrite"), "F")
            assertDestination(move.request.value(forHTTPHeaderField: "Destination").flatMap { URL(string: $0) }, matches: destination)

            let headers = moveStatus == 201 ? ["OC-FileID": "new-file-id", "OC-ETag": "new-etag"] : [:]
            move.respond(status: moveStatus, headers: headers)
            if moveStatus == 412 {
                let collisionLookup = try await nextUploadRequest(from: requests, method: "PROPFIND", name: filename)
                collisionLookup.respond(status: 404)
            }
            let result = try await testTaskValue(of: upload)
            XCTAssertEqual(result.ocId, headers["OC-FileID"])
            if moveStatus == 201 {
                XCTAssertNil(result.failure)
            } else if case let .destinationCollision(error, _) = result.failure {
                XCTAssertEqual(error.errorCode, 412)
            } else {
                XCTFail("Expected a destination collision.")
            }
        }
    }

    func testFreshChunkedCreateReportsAnOccupiedDestinationBeforeStartingUpload() async throws {
        let (account, kit, requests, _, cleanup) = try makeChunkUploadHTTP(observeUploadFolderLookup: true)
        defer { cleanup() }
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1, 2, 3, 4]).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let destination = try XCTUnwrap(URL(string: account.davFilesUrl + "/occupied.txt"))
        let upload = startChunkUpload(
            fileURL: fileURL,
            destination: destination,
            kit: kit,
            account: account,
            itemIdentifier: UUID().uuidString,
            modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
            creatingNewFile: true
        )
        defer { upload.cancel() }

        let preflight = try await nextUploadRequest(from: requests, method: "PROPFIND", name: "occupied.txt")
        let listing = """
        <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
          <d:response><d:href>\(destination.path)</d:href><d:propstat>
            <d:prop><oc:id>existing-id</oc:id><d:getcontentlength>4</d:getcontentlength><d:resourcetype/></d:prop>
            <d:status>HTTP/1.1 200 OK</d:status>
          </d:propstat></d:response>
        </d:multistatus>
        """
        preflight.respond(status: 207, headers: ["Content-Type": "application/xml"], body: Data(listing.utf8))

        // Only the target read gets a response, so starting a chunk session would time out here.
        let result = try await testTaskValue(of: upload)
        guard case let .destinationCollision(error, metadata) = result.failure else {
            return XCTFail("Expected the occupied destination to stop chunking.")
        }
        XCTAssertEqual(error.errorCode, 412)
        XCTAssertEqual(metadata?.ocId, "existing-id")
        XCTAssertNil(result.createAttempt)
    }

    func testCancellationDuringRejectedChunkAssemblyPreservesServerError() async throws {
        try await checkCancellationDuringChunkAssembly(
            moveStatus: 507,
            expectedError: NKError(errorCode: 507, errorDescription: "Insufficient quota.")
        )
    }

    func testCancellationDuringSuccessfulChunkAssemblyPreservesFileIdentity() async throws {
        try await checkCancellationDuringChunkAssembly(
            moveStatus: 201,
            headers: ["OC-FileID": "assembled-id", "OC-ETag": "assembled-etag"],
            expectedError: .success
        )
    }

    func testCancellationAfterSuccessfulMovePreservesFailedReadbackError() async throws {
        try await checkCancellationDuringChunkAssembly(
            moveStatus: 201,
            readbackAttempts: 3,
            expectedError: .errorChunkMoveFile
        )
    }

    func testRejectedPendingEditVerifiesItsSourceAndWaitsForACompleteListing() async throws {
        let (account, kit, requests, _, cleanup) = try makeChunkUploadHTTP(webroot: "/instance//nextcloud")
        defer { cleanup() }
        let manager = DatabaseTestSuites.makeManager(account: account)
        let log = FileProviderLogMock()
        let folderName = "Docs"
        let configuredFolder = account.davFilesUrl + "/" + folderName
        let folderURL = try XCTUnwrap(URL(string: configuredFolder))
        let fileName = "Report.txt"
        let destination = configuredFolder + "/" + fileName
        let destinationURL = try XCTUnwrap(URL(string: destination))
        func listing(etag: String, includesFolder: Bool = false) -> Data {
            let folderResponse = """
              <d:response><d:href>\(folderURL.path)/</d:href><d:propstat>
                <d:prop><oc:id>folder-id</oc:id><d:resourcetype><d:collection/></d:resourcetype></d:prop>
                <d:status>HTTP/1.1 200 OK</d:status>
              </d:propstat></d:response>
            """
            let xml = """
            <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
              \(includesFolder ? folderResponse : "")
              <d:response><d:href>\(destinationURL.path)</d:href><d:propstat>
                <d:prop><oc:id>file-id</oc:id><d:getetag>"\(etag)"</d:getetag><d:getcontenttype>text/plain</d:getcontenttype></d:prop>
                <d:status>HTTP/1.1 200 OK</d:status>
              </d:propstat></d:response>
            </d:multistatus>
            """
            return Data(xml.utf8)
        }
        let read = Task { await kit.enumerate(remotePath: destination, depth: .target, account: account) }
        defer { read.cancel() }
        let first = try await nextUploadRequest(from: requests, method: "PROPFIND", name: fileName)
        first.respond(status: 207, headers: ["Content-Type": "application/xml"], body: listing(etag: "before"))
        let result = try await testTaskValue(of: read)
        XCTAssertEqual(result.error, .success)
        var file = try XCTUnwrap(result.files.first).toItemMetadata()
        XCTAssertNotEqual(file.remotePath(), destination)
        XCTAssertEqual(file.remotePath(), destination.replacingOccurrences(of: "/instance//", with: "/instance/"))
        file.status = Status.uploadError.rawValue
        file.uploaded = false
        manager.addItemMetadata(file)
        var folder = DatabaseTestSuites.makeFile(ocId: "folder-id", fileName: folderName, account: account)
        folder.serverUrl = account.davFilesUrl
        folder.directory = true
        folder.uploaded = true
        manager.addItemMetadata(folder)
        let item = Item(
            metadata: file,
            parentItemIdentifier: .init(folder.ocId),
            account: account,
            remoteInterface: kit,
            dbManager: manager
        )
        let edit = Data("Edited under a webroot".utf8)
        let editURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try edit.write(to: editURL)
        defer { try? FileManager.default.removeItem(at: editURL) }
        let upload = Task {
            await item.modify(
                itemTarget: item,
                baseVersion: item.itemVersion,
                changedFields: [.contents],
                contents: editURL,
                forcedChunkSize: edit.count,
                dbManager: manager
            )
        }
        defer { upload.cancel() }
        let source = try await nextUploadRequest(from: requests, method: "PROPFIND", name: fileName)
        XCTAssertEqual(source.request.url?.path, destinationURL.path)
        source.respond(status: 207, headers: ["Content-Type": "application/xml"], body: listing(etag: "before"))
        let quota = try await nextUploadRequest(from: requests, method: "PROPFIND", name: folderName)
        XCTAssertEqual(quota.request.value(forHTTPHeaderField: "Depth"), "0")
        for header in ["If-Match", "If-None-Match", "If"] {
            XCTAssertNil(quota.request.value(forHTTPHeaderField: header), header)
        }
        quota.respond(status: 403)
        let put = try await nextUploadRequest(from: requests, method: "PUT", name: fileName)
        XCTAssertEqual(put.request.url?.path, destinationURL.path)
        XCTAssertEqual(put.request.value(forHTTPHeaderField: "If-Match"), "\"before\"")
        put.respond(status: 412)
        let (modified, error) = try await testTaskValue(of: upload)
        XCTAssertNil(modified)
        XCTAssertEqual((error as? CocoaError)?.code, .fileWriteUnknown)
        let rejected = try XCTUnwrap(manager.itemMetadata(ocId: file.ocId))
        XCTAssertEqual(rejected.status, Status.uploadAwaitingReconciliation.rawValue)
        XCTAssertEqual(rejected.etag, "before")
        XCTAssertTrue(rejected.hasPendingUpload)

        func readVersion(at url: URL, includesFolder: Bool) async throws -> RemoteReadResult {
            let read = Task {
                await Enumerator.readServerUrl(
                    url.absoluteString,
                    account: account,
                    remoteInterface: kit,
                    dbManager: manager,
                    depth: includesFolder ? .targetAndDirectChildren : .target,
                    log: log
                )
            }
            defer { read.cancel() }
            let request = try await nextUploadRequest(from: requests, method: "PROPFIND", name: url.lastPathComponent)
            XCTAssertEqual(request.request.value(forHTTPHeaderField: "Depth"), includesFolder ? "1" : "0")
            request.respond(status: 207, headers: ["Content-Type": "application/xml"], body: listing(etag: "after", includesFolder: includesFolder))
            return try await testTaskValue(of: read)
        }

        let target = try await readVersion(at: destinationURL, includesFolder: false)
        XCTAssertNil(target.error)
        XCTAssertEqual(target.metadatas?.first?.etag, "before")
        XCTAssertEqual(manager.itemMetadata(ocId: file.ocId), rejected)

        let completeFolder = try await readVersion(at: folderURL, includesFolder: true)
        XCTAssertNil(completeFolder.error)
        XCTAssertEqual(completeFolder.changes?.updated.first { $0.ocId == file.ocId }?.etag, "after")
        XCTAssertEqual(manager.itemMetadata(ocId: file.ocId)?.hasPendingUpload, false)
    }

    func testStandardUpload() async throws {
        let fileUrl =
            FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let data = Data(repeating: 1, count: 8)
        try data.write(to: fileUrl)

        let remoteInterface =
            MockRemoteInterface(account: Self.account, rootItem: MockRemoteItem.rootItem(account: Self.account))
        let remotePath = Self.account.davFilesUrl + "/file.txt"
        let result = await NextcloudFileProviderKit.upload(
            fileLocatedAt: fileUrl.path,
            toRemotePath: remotePath,
            usingRemoteInterface: remoteInterface,
            withAccount: Self.account,
            forItemWithIdentifier: "standard-upload-item",
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        XCTAssertNil(result.failure)
        XCTAssertEqual(result.size, Int64(data.count))
        XCTAssertNotNil(result.ocId)
        XCTAssertNotNil(result.etag)
    }

    func testChunkedUpload() async throws {
        let fileUrl =
            FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let data = Data(repeating: 1, count: 8)
        try data.write(to: fileUrl)
        defer { try? FileManager.default.removeItem(at: fileUrl) }

        let remoteInterface =
            MockRemoteInterface(account: Self.account, rootItem: MockRemoteItem.rootItem(account: Self.account))
        let remotePath = Self.account.davFilesUrl + "/file.txt"
        let chunkSize = 3
        let itemIdentifier = "chunked-upload-\(UUID().uuidString)"
        let chunkDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mock-chunks-\(UUID().uuidString)", isDirectory: true)
        remoteInterface.chunkUploadDirectory = chunkDirectory
        defer { try? FileManager.default.removeItem(at: chunkDirectory) }

        let uploadedChunks = UploadChunkRecorder()
        let result = await NextcloudFileProviderKit.upload(
            fileLocatedAt: fileUrl.path,
            toRemotePath: remotePath,
            usingRemoteInterface: remoteInterface,
            withAccount: Self.account,
            inChunksSized: chunkSize,
            forItemWithIdentifier: itemIdentifier,
            dbManager: Self.dbManager,
            log: FileProviderLogMock(),
            chunkUploadCompleteHandler: { chunk in
                uploadedChunks.record(chunk, fileExists: FileManager.default.fileExists(
                    atPath: chunkDirectory.appendingPathComponent(chunk.fileName).path
                ))
            }
        )
        let expectedChunkCount = Int(ceil(Double(data.count) / Double(chunkSize)))

        XCTAssertNil(result.failure)
        XCTAssertEqual(result.size, Int64(data.count))
        XCTAssertNotNil(result.ocId)
        XCTAssertNotNil(result.etag)

        let firstUploadedChunk = try XCTUnwrap(uploadedChunks.chunks.first)
        let firstUploadedChunkNameInt = try XCTUnwrap(Int(firstUploadedChunk.fileName))
        let lastUploadedChunk = try XCTUnwrap(uploadedChunks.chunks.last)
        let lastUploadedChunkNameInt = try XCTUnwrap(Int(lastUploadedChunk.fileName))
        XCTAssertEqual(firstUploadedChunkNameInt, 1)
        XCTAssertEqual(lastUploadedChunkNameInt, expectedChunkCount)
        XCTAssertEqual(Int(firstUploadedChunk.size), chunkSize)
        XCTAssertEqual(
            Int(lastUploadedChunk.size), data.count - ((lastUploadedChunkNameInt - 1) * chunkSize)
        )
        XCTAssertTrue(uploadedChunks.chunksExisted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: chunkDirectory.path))
        XCTAssertEqual(
            Self.dbManager.remoteChunkStoreFolderNames()?
                .filter { $0.hasPrefix(chunkUploadIdentifierPrefix(forItemWithIdentifier: itemIdentifier)) }
                .count,
            0
        )
    }

    func testFailedChunkedUploadKeepsTemporaryChunksForResume() async throws {
        let fileUrl = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let data = Data(repeating: 1, count: 8)
        try data.write(to: fileUrl)
        defer { try? FileManager.default.removeItem(at: fileUrl) }

        let remoteInterface =
            MockRemoteInterface(account: Self.account, rootItem: MockRemoteItem.rootItem(account: Self.account))
        remoteInterface.uploadError = NKError(statusCode: 500, fallbackDescription: "Upload failed")
        remoteInterface.chunkUploadCompletedChunkCount = 1

        let chunkSize = 3
        let itemIdentifier = "failed-chunked-upload-\(UUID().uuidString)"
        let chunkDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mock-chunks-\(UUID().uuidString)", isDirectory: true)
        remoteInterface.chunkUploadDirectory = chunkDirectory
        defer { try? FileManager.default.removeItem(at: chunkDirectory) }

        let result = await NextcloudFileProviderKit.upload(
            fileLocatedAt: fileUrl.path,
            toRemotePath: Self.account.davFilesUrl + "/file.txt",
            usingRemoteInterface: remoteInterface,
            withAccount: Self.account,
            inChunksSized: chunkSize,
            forItemWithIdentifier: itemIdentifier,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        XCTAssertEqual(result.failure?.underlyingError.errorCode, 500)
        XCTAssertTrue(FileManager.default.fileExists(atPath: chunkDirectory.path))
        let storedChunks = try FileManager.default.contentsOfDirectory(atPath: chunkDirectory.path)
        XCTAssertEqual(storedChunks.count, Int(ceil(Double(data.count) / Double(chunkSize))))
        XCTAssertEqual(
            Self.dbManager.remoteChunkStoreFolderNames()?
                .filter { $0.hasPrefix(chunkUploadIdentifierPrefix(forItemWithIdentifier: itemIdentifier)) }
                .count,
            2
        )
    }

    func testChunkedUploadIsNotStartedWhenTheRecordedChunksCannotBeRead() async throws {
        let fileUrl = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(repeating: 1, count: 8).write(to: fileUrl)
        defer { try? FileManager.default.removeItem(at: fileUrl) }

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: MockRemoteItem.rootItem(account: Self.account))
        let chunkDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mock-chunks-\(UUID().uuidString)", isDirectory: true)
        remoteInterface.chunkUploadDirectory = chunkDirectory
        defer { try? FileManager.default.removeItem(at: chunkDirectory) }

        // Starting from scratch would overwrite the chunks recorded for a resumable upload.
        try Self.dbManager.breakTableForTesting(RemoteFileChunkRecord.databaseTableName)
        defer { Self.dbManager.recreateTablesForTesting() }

        let result = await NextcloudFileProviderKit.upload(
            fileLocatedAt: fileUrl.path,
            toRemotePath: Self.account.davFilesUrl + "/file.txt",
            usingRemoteInterface: remoteInterface,
            withAccount: Self.account,
            inChunksSized: 3,
            forItemWithIdentifier: "unreadable-chunks-\(UUID().uuidString)",
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        XCTAssertEqual(result.failure?.underlyingError, .metadataDatabaseUnreadable)
        XCTAssertNil(result.ocId)
        XCTAssertFalse(FileManager.default.fileExists(atPath: chunkDirectory.path), "No chunk was uploaded.")
    }

    func testDirectCreateDoesNotSendPutWhenPendingUploadCannotBeRecorded() async throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1, 2, 3]).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let root = MockRemoteItem.rootItem(account: Self.account)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: root)
        try Self.dbManager.breakTableForTesting(PendingCreateUploadRecord.databaseTableName)
        defer { Self.dbManager.recreateTablesForTesting() }

        let result = await NextcloudFileProviderKit.upload(
            fileLocatedAt: fileURL.path,
            toRemotePath: Self.account.davFilesUrl + "/file.txt",
            usingRemoteInterface: remoteInterface,
            withAccount: Self.account,
            inChunksSized: 3,
            forItemWithIdentifier: UUID().uuidString,
            dbManager: Self.dbManager,
            creatingNewFile: true,
            log: FileProviderLogMock()
        )

        XCTAssertEqual(result.failure?.underlyingError, .metadataDatabaseWriteFailed)
        XCTAssertNil(result.ocId)
        XCTAssertEqual(remoteInterface.uploadOperationCount, 0)
        XCTAssertTrue(root.children.isEmpty)
    }

    func testChunkedCreateDoesNotSendFinalMoveWhenPendingUploadCannotBeRecorded() async throws {
        let (account, kit, requests, _, cleanup) = try makeChunkUploadHTTP(destinationLookupStatus: 404)
        defer { cleanup() }
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1, 2, 3, 4]).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let destination = try XCTUnwrap(URL(string: account.davFilesUrl + "/file.txt"))
        try Self.dbManager.breakTableForTesting(PendingCreateUploadRecord.databaseTableName)
        defer { Self.dbManager.recreateTablesForTesting() }

        let upload = startChunkUpload(
            fileURL: fileURL,
            destination: destination,
            kit: kit,
            account: account,
            itemIdentifier: UUID().uuidString,
            modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
            creatingNewFile: true
        )
        defer { upload.cancel() }
        let firstChunk = try await nextUploadRequest(from: requests, method: "PUT", name: "1")
        let uploadId = try XCTUnwrap(firstChunk.request.url?.deletingLastPathComponent().lastPathComponent)
        defer { try? kit.removeLocalChunks(remoteChunkStoreFolderName: uploadId) }
        firstChunk.respond(status: 201)
        let secondChunk = try await nextUploadRequest(from: requests, method: "PUT", name: "2")
        secondChunk.respond(status: 201)

        // Issuing a final MOVE would wait for an HTTP response that this test never sends.
        let result = try await testTaskValue(of: upload)
        XCTAssertEqual(result.failure?.underlyingError, .metadataDatabaseWriteFailed)
        XCTAssertNil(result.ocId)
        XCTAssertNil(result.createAttempt)
    }

    func testFailedChunkedUploadWithoutRemainingChunksRemovesTemporaryDirectory() async throws {
        let fileUrl = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let data = Data(repeating: 1, count: 8)
        try data.write(to: fileUrl)
        defer { try? FileManager.default.removeItem(at: fileUrl) }

        let remoteInterface = MockRemoteInterface(
            account: Self.account,
            rootItem: MockRemoteItem.rootItem(account: Self.account)
        )
        remoteInterface.uploadError = NKError(statusCode: 500, fallbackDescription: "Upload failed")

        let itemIdentifier = "failed-complete-chunks-\(UUID().uuidString)"
        let chunkDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mock-chunks-\(UUID().uuidString)", isDirectory: true)
        remoteInterface.chunkUploadDirectory = chunkDirectory
        defer { try? FileManager.default.removeItem(at: chunkDirectory) }

        let result = await NextcloudFileProviderKit.upload(
            fileLocatedAt: fileUrl.path,
            toRemotePath: Self.account.davFilesUrl + "/file.txt",
            usingRemoteInterface: remoteInterface,
            withAccount: Self.account,
            inChunksSized: 3,
            forItemWithIdentifier: itemIdentifier,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )

        XCTAssertEqual(result.failure?.underlyingError.errorCode, 500)
        XCTAssertFalse(FileManager.default.fileExists(atPath: chunkDirectory.path))
        XCTAssertEqual(
            Self.dbManager.remoteChunkStoreFolderNames()?
                .filter { $0.hasPrefix(chunkUploadIdentifierPrefix(forItemWithIdentifier: itemIdentifier)) }
                .count,
            0
        )
    }

    func testResumingInterruptedChunkedUpload() async throws {
        let fileUrl =
            FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let data = Data(repeating: 1, count: 8)
        try data.write(to: fileUrl)

        let remoteInterface =
            MockRemoteInterface(account: Self.account, rootItem: MockRemoteItem.rootItem(account: Self.account))
        let chunkSize = 3

        // The chunk id is derived from (item, size, modificationDate). Seed the prior attempt's
        // bookkeeping under exactly that derived id so the resume path recognises identical content.
        let itemIdentifier = "resume-item"
        let modificationDate = Date(timeIntervalSince1970: 1_700_000_000)
        let uploadId = chunkUploadIdentifier(
            forItemWithIdentifier: itemIdentifier,
            fileSize: Int64(data.count),
            modificationDate: modificationDate
        )

        let previousUploadedChunkNum = 1
        let previousUploadedChunk = RemoteFileChunk(
            fileName: String(previousUploadedChunkNum),
            size: Int64(chunkSize),
            remoteChunkStoreFolderName: uploadId
        )
        remoteInterface.currentChunks = [uploadId: [previousUploadedChunk]]

        Self.dbManager.addRemoteFileChunks([
            RemoteFileChunk(
                fileName: String(previousUploadedChunkNum + 1),
                size: Int64(chunkSize),
                remoteChunkStoreFolderName: uploadId
            ),
            RemoteFileChunk(
                fileName: String(previousUploadedChunkNum + 2),
                size: Int64(data.count - (chunkSize * (previousUploadedChunkNum + 1))),
                remoteChunkStoreFolderName: uploadId
            )
        ])

        let remotePath = Self.account.davFilesUrl + "/file.txt"
        let uploadedChunks = UploadChunkRecorder()
        let result = await NextcloudFileProviderKit.upload(
            fileLocatedAt: fileUrl.path,
            toRemotePath: remotePath,
            usingRemoteInterface: remoteInterface,
            withAccount: Self.account,
            inChunksSized: chunkSize,
            forItemWithIdentifier: itemIdentifier,
            dbManager: Self.dbManager,
            modificationDate: modificationDate,
            log: FileProviderLogMock(),
            chunkUploadCompleteHandler: { uploadedChunks.record($0) }
        )

        XCTAssertNil(result.failure)
        XCTAssertEqual(result.size, Int64(data.count))
        XCTAssertNotNil(result.ocId)
        XCTAssertNotNil(result.etag)

        // Only the not-yet-uploaded chunks (2 and 3) are re-sent; chunk 1 is resumed from the server.
        let firstUploadedChunk = try XCTUnwrap(uploadedChunks.chunks.first)
        let firstUploadedChunkNameInt = try XCTUnwrap(Int(firstUploadedChunk.fileName))
        let lastUploadedChunk = try XCTUnwrap(uploadedChunks.chunks.last)
        let lastUploadedChunkNameInt = try XCTUnwrap(Int(lastUploadedChunk.fileName))
        XCTAssertEqual(firstUploadedChunkNameInt, previousUploadedChunkNum + 1)
        XCTAssertEqual(lastUploadedChunkNameInt, previousUploadedChunkNum + 2)
        XCTAssertEqual(Int(firstUploadedChunk.size), chunkSize)
        XCTAssertEqual(
            Int(lastUploadedChunk.size), data.count - ((lastUploadedChunkNameInt - 1) * chunkSize)
        )
    }

    /// Stages a file with `header` as its only custom header and assembles it, answering the assembly with `moveStatus` and `moveHeaders`, and returns the requests and results.
    private func stagedUploadRequests(withHeader header: [String: String], moveStatus: Int, moveHeaders: [String: String] = [:]) async throws -> (staging: [URLRequest], move: URLRequest, destination: URL, folder: String, staged: NKError, placed: (ocId: String?, etag: String?, error: NKError)) {
        let (account, kit, requests, _, cleanup) = try makeChunkUploadHTTP()
        defer { cleanup() }
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(repeating: 1, count: 8).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let itemIdentifier = UUID().uuidString
        let modificationDate = Date(timeIntervalSince1970: 1_700_000_000)
        let uploadId = chunkUploadIdentifier(forItemWithIdentifier: itemIdentifier, fileSize: 8, modificationDate: modificationDate, staged: true)
        defer { try? kit.removeLocalChunks(remoteChunkStoreFolderName: uploadId) }
        let destination = try XCTUnwrap(URL(string: account.davFilesUrl + "/file.txt"))
        let options = NKRequestOptions(customHeader: header, queue: .global(qos: .utility))
        let dbManager = Self.dbManager
        let staging = Task.detached { @Sendable in
            await NextcloudFileProviderKit.stageUpload(fileLocatedAt: fileURL.path, toRemotePath: destination.absoluteString, usingRemoteInterface: kit, withAccount: account, inChunksSized: 3, forItemWithIdentifier: itemIdentifier, dbManager: dbManager, modificationDate: modificationDate, options: options, log: FileProviderLogMock())
        }
        defer { staging.cancel() }

        let folder = try await nextUploadRequest(from: requests, method: "MKCOL", name: uploadId)
        folder.respond(status: 201)
        var stagingRequests = [folder.request]

        for name in ["1", "2", "3"] {
            let chunk = try await nextUploadRequest(from: requests, method: "PUT", name: name)
            stagingRequests.append(chunk.request)
            chunk.respond(status: 201)
        }

        let staged = try await testTaskValue(of: staging)
        XCTAssertEqual(staged.remoteChunkStoreFolderName, staged.error == .success ? uploadId : nil)

        let assembly = Task.detached { @Sendable in
            await kit.assembleChunkedUpload(remoteChunkStoreFolderName: uploadId, remotePath: destination.absoluteString, size: 8, creationDate: nil, modificationDate: modificationDate, account: account, options: options, taskHandler: { _ in })
        }
        defer { assembly.cancel() }

        let move = try await nextUploadRequest(from: requests, method: "MOVE", name: ".file")
        move.respond(status: moveStatus, headers: moveHeaders)
        let placed = try await testTaskValue(of: assembly)
        return (stagingRequests, move.request, destination, uploadId, staged.error, placed)
    }

    /// A staged overwrite sends its chunks to the upload area and checks the destination's etag with every request. Only the assembly names the destination and places the file, and its response gives the new identity.
    func testStagedOverwriteChecksDestinationAndPlacesOnAssembly() async throws {
        let (staging, move, destination, folder, staged, placed) = try await stagedUploadRequests(withHeader: ["If-Match": "\"etag-1\""], moveStatus: 204, moveHeaders: ["OC-ETag": "\"etag-2\"", "OC-FileId": "00000123ocid"])
        let expectedIf = "<\(destination.absoluteString)> ([\"etag-1\"])"

        XCTAssertEqual(staged, .success)
        XCTAssertEqual(staging.first?.url?.path, "/remote.php/dav/uploads/id/" + folder)

        for request in staging + [move] {
            XCTAssertTrue(request.url?.path.hasPrefix("/remote.php/dav/uploads/id/" + folder) == true)
            XCTAssertNil(request.value(forHTTPHeaderField: "If-Match"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "If"), expectedIf)
        }

        // Staging names no destination, whose folder may not exist yet.
        for request in staging {
            XCTAssertNil(request.value(forHTTPHeaderField: "Destination"))
            XCTAssertNil(request.value(forHTTPHeaderField: "OC-Total-Length"))
        }

        assertDestination(move.value(forHTTPHeaderField: "Destination").flatMap { URL(string: $0) }, matches: destination)
        XCTAssertEqual(move.value(forHTTPHeaderField: "OC-Total-Length"), "8")
        XCTAssertEqual(move.value(forHTTPHeaderField: "Overwrite"), "T")
        XCTAssertEqual(move.value(forHTTPHeaderField: "X-OC-MTime"), "1700000000.0")
        XCTAssertEqual(placed.error, .success)
        XCTAssertEqual(placed.etag, "etag-2")
        XCTAssertEqual(placed.ocId, "00000123ocid")
    }

    /// A staged new file sends no `If-None-Match`, which the server would check against the upload area, and its assembly refuses to replace a file which appeared meanwhile.
    func testStagedCreateDoesNotOverwrite() async throws {
        let (staging, move, _, _, staged, placed) = try await stagedUploadRequests(withHeader: ["If-None-Match": "*"], moveStatus: 412)

        XCTAssertEqual(staged, .success)

        for request in staging + [move] {
            XCTAssertNil(request.value(forHTTPHeaderField: "If-None-Match"))
            XCTAssertNil(request.value(forHTTPHeaderField: "If"))
        }

        XCTAssertEqual(move.value(forHTTPHeaderField: "Overwrite"), "F")
        XCTAssertTrue(placed.error.isPreconditionFailedError)
        XCTAssertNil(placed.etag)
    }

    /// Stages an 8 byte file in chunks of 3 into an upload folder which already exists, and reports that `.file` there holds `stagedFileSize` bytes.
    private func stageIntoExistingFolder(stagedFileSize: Int64) async throws -> (requests: AsyncStream<UploadHTTPEvent>, result: (remoteChunkStoreFolderName: String?, error: NKError), uploadId: String, cleanup: @Sendable () -> Void) {
        let (account, kit, requests, _, cleanup) = try makeChunkUploadHTTP(stagedFileSize: stagedFileSize)
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(repeating: 1, count: 8).write(to: fileURL)
        let itemIdentifier = UUID().uuidString
        let modificationDate = Date(timeIntervalSince1970: 1_700_000_000)
        let uploadId = chunkUploadIdentifier(forItemWithIdentifier: itemIdentifier, fileSize: 8, modificationDate: modificationDate, staged: true)
        let destination = try XCTUnwrap(URL(string: account.davFilesUrl + "/file.txt"))
        let dbManager = Self.dbManager
        let staging = Task.detached { @Sendable in
            await NextcloudFileProviderKit.stageUpload(fileLocatedAt: fileURL.path, toRemotePath: destination.absoluteString, usingRemoteInterface: kit, withAccount: account, inChunksSized: 3, forItemWithIdentifier: itemIdentifier, dbManager: dbManager, modificationDate: modificationDate, options: NKRequestOptions(customHeader: ["If-Match": "\"etag-1\""], queue: .global(qos: .utility)), log: FileProviderLogMock())
        }

        let folder = try await nextUploadRequest(from: requests, method: "MKCOL", name: uploadId)
        folder.respond(status: 405)

        if stagedFileSize != 8 {
            // Chunks which do not add up to the file are removed with their folder before the file is staged again.
            let removal = try await nextUploadRequest(from: requests, method: "DELETE", name: uploadId)
            removal.respond(status: 204)
            let newFolder = try await nextUploadRequest(from: requests, method: "MKCOL", name: uploadId)
            newFolder.respond(status: 201)

            for name in ["1", "2", "3"] {
                let chunk = try await nextUploadRequest(from: requests, method: "PUT", name: name)
                chunk.respond(status: 201)
            }
        }

        let result = try await testTaskValue(of: staging)
        try? FileManager.default.removeItem(at: fileURL)
        try? kit.removeLocalChunks(remoteChunkStoreFolderName: uploadId)
        return (requests, result, uploadId, cleanup)
    }

    /// Two versions written within one second get separate staging folders, so complete chunks of the older one are never placed for the newer one, and a staged upload never shares its folder with a chunked upload of the same file.
    func testStagedUploadIdentifierTellsVersionsWithinOneSecondApart() {
        let first = Date(timeIntervalSince1970: 1_700_000_000.1)
        let second = Date(timeIntervalSince1970: 1_700_000_000.2)

        XCTAssertNotEqual(chunkUploadIdentifier(forItemWithIdentifier: "item", fileSize: 8, modificationDate: first, staged: true), chunkUploadIdentifier(forItemWithIdentifier: "item", fileSize: 8, modificationDate: second, staged: true))
        XCTAssertEqual(chunkUploadIdentifier(forItemWithIdentifier: "item", fileSize: 8, modificationDate: first, staged: true), chunkUploadIdentifier(forItemWithIdentifier: "item", fileSize: 8, modificationDate: first, staged: true))
        XCTAssertNotEqual(chunkUploadIdentifier(forItemWithIdentifier: "item", fileSize: 8, modificationDate: first, staged: true), chunkUploadIdentifier(forItemWithIdentifier: "item", fileSize: 8, modificationDate: first))
        XCTAssertTrue(chunkUploadIdentifier(forItemWithIdentifier: "item", fileSize: 8, modificationDate: first, staged: true).hasPrefix(chunkUploadIdentifierPrefix(forItemWithIdentifier: "item")))
    }

    /// A retry after a refused assembly finds all chunks of the earlier attempt in the upload area and sends none of them again.
    func testStagingReusesTheCompleteChunksOfAnEarlierAttempt() async throws {
        let (_, result, uploadId, cleanup) = try await stageIntoExistingFolder(stagedFileSize: 8)
        defer { cleanup() }

        XCTAssertEqual(result.error, .success)
        XCTAssertEqual(result.remoteChunkStoreFolderName, uploadId)
    }

    /// An upload folder whose chunks do not add up to the file, as after a change of the chunk size, starts over, so an incomplete or mixed earlier attempt is never assembled.
    func testStagingUploadsAgainWhenTheEarlierAttemptIsIncomplete() async throws {
        let (_, result, uploadId, cleanup) = try await stageIntoExistingFolder(stagedFileSize: 6)
        defer { cleanup() }

        XCTAssertEqual(result.error, .success)
        XCTAssertEqual(result.remoteChunkStoreFolderName, uploadId)
    }

    /// A delete passes its precondition on to the server.
    func testDeleteSendsPrecondition() async throws {
        let (account, kit, requests, _, cleanup) = try makeChunkUploadHTTP()
        defer { cleanup() }
        let target = account.davFilesUrl + "/file.txt"
        let deletion = Task.detached { @Sendable in
            await kit.delete(remotePath: target, account: account, options: NKRequestOptions(customHeader: ["If-Match": "\"etag-1\""], queue: .global(qos: .utility)))
        }
        defer { deletion.cancel() }

        let request = try await nextUploadRequest(from: requests, method: "DELETE", name: "file.txt")
        XCTAssertEqual(request.request.value(forHTTPHeaderField: "If-Match"), "\"etag-1\"")
        request.respond(status: 412)

        let result = try await testTaskValue(of: deletion)
        XCTAssertTrue(result.error.isPreconditionFailedError)
    }

    func testSharedCapabilitiesLookupOmitsUploadPrecondition() async throws {
        let root = MockRemoteItem.rootItem(account: Self.account)
        let remoteFile = MockRemoteItem(
            identifier: "file",
            versionIdentifier: "base-etag",
            name: "file.txt",
            remotePath: Self.account.davFilesUrl + "/file.txt",
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        root.children.append(remoteFile)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: root)
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let contents = Data("Updated file".utf8)
        try contents.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let ifMatch = "\"base-etag\""

        let result = await NextcloudFileProviderKit.upload(
            fileLocatedAt: fileURL.path,
            toRemotePath: Self.account.davFilesUrl + "/file.txt",
            usingRemoteInterface: remoteInterface,
            withAccount: Self.account,
            forItemWithIdentifier: UUID().uuidString,
            dbManager: Self.dbManager,
            options: NKRequestOptions(customHeader: ["If-Match": ifMatch]),
            log: FileProviderLogMock()
        )

        XCTAssertNil(result.failure)
        let capabilityOptions = try XCTUnwrap(remoteInterface.lastCapabilitiesRequestOptions)
        XCTAssertNil(capabilityOptions.customHeader?["If-Match"])
        XCTAssertEqual(remoteInterface.lastUploadIfMatchHeader, ifMatch)
        XCTAssertEqual(root.children.first?.data, contents)
    }

    func testUsingServerCapabilitiesChunkSize() async throws {
        let capabilities = ##"""
        {
            "ocs": {
                "meta": {
                    "status": "ok",
                    "statuscode": 100,
                    "message": "OK",
                    "totalitems": "",
                    "itemsperpage": ""
                },
                "data": {
                    "version": {
                        "major": 28,
                        "minor": 0,
                        "micro": 4,
                        "string": "28.0.4",
                        "edition": "",
                        "extendedSupport": false
                    },
                    "capabilities": {
                        "core": {
                            "pollinterval": 60,
                            "webdav-root": "remote.php/webdav",
                            "reference-api": true,
                            "reference-regex": "(\\s|\n|^)(https?:\\/\\/)((?:[-A-Z0-9+_]+\\.)+[-A-Z]+(?:\\/[-A-Z0-9+&@#%?=~_|!:,.;()]*)*)(\\s|\n|$)"
                        },
                        "files": {
                            "bigfilechunking": true,
                            "blacklisted_files": [
                                ".htaccess"
                            ],
                            "chunked_upload": {
                                "max_size": 4,
                                "max_parallel_count": 5
                            },
                            "directEditing": {
                                "url": "https://mock.nc.com/ocs/v2.php/apps/files/api/v1/directEditing",
                                "etag": "c748e8fc588b54fc5af38c4481a19d20",
                                "supportsFileId": true
                            },
                            "comments": true,
                            "undelete": true,
                            "versioning": true,
                            "version_labeling": true,
                            "version_deletion": true
                        },
                        "dav": {
                            "chunking": "1.0",
                            "bulkupload": "1.0"
                        }
                    }
                }
            }
        }
        """##
        let fileUrl =
            FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let data = Data(repeating: 1, count: 8)
        try data.write(to: fileUrl)

        let remoteInterface =
            MockRemoteInterface(account: Self.account, rootItem: MockRemoteItem.rootItem(account: Self.account))
        remoteInterface.capabilities = capabilities

        let remotePath = Self.account.davFilesUrl + "/file.txt"
        let uploadedChunks = UploadChunkRecorder()
        let result = await NextcloudFileProviderKit.upload(
            fileLocatedAt: fileUrl.path,
            toRemotePath: remotePath,
            usingRemoteInterface: remoteInterface,
            withAccount: Self.account,
            forItemWithIdentifier: "caps-chunk-size-item",
            dbManager: Self.dbManager,
            log: FileProviderLogMock(),
            chunkUploadCompleteHandler: { uploadedChunks.record($0) }
        )

        XCTAssertNil(result.failure)
        XCTAssertEqual(result.size, Int64(data.count))
        XCTAssertNotNil(result.ocId)
        XCTAssertNotNil(result.etag)

        XCTAssertEqual(uploadedChunks.chunks.first?.size, 4)
        XCTAssertEqual(uploadedChunks.chunks.last?.size, 4)
    }

    func testUsingServerCapabilitiesWithoutChunkSize() async throws {
        let capabilities = ##"""
        {
            "ocs": {
                "meta": {
                    "status": "ok",
                    "statuscode": 100,
                    "message": "OK",
                    "totalitems": "",
                    "itemsperpage": ""
                },
                "data": {
                    "version": {
                        "major": 28,
                        "minor": 0,
                        "micro": 4,
                        "string": "28.0.4",
                        "edition": "",
                        "extendedSupport": false
                    },
                    "capabilities": {
                        "core": {
                            "pollinterval": 60,
                            "webdav-root": "remote.php/webdav",
                            "reference-api": true,
                            "reference-regex": "(\\s|\n|^)(https?:\\/\\/)((?:[-A-Z0-9+_]+\\.)+[-A-Z]+(?:\\/[-A-Z0-9+&@#%?=~_|!:,.;()]*)*)(\\s|\n|$)"
                        },
                        "files": {
                            "bigfilechunking": true,
                            "blacklisted_files": [
                                ".htaccess"
                            ],
                            "comments": true,
                            "undelete": true,
                            "versioning": true,
                            "version_labeling": true,
                            "version_deletion": true
                        },
                        "dav": {
                            "chunking": "1.0",
                            "bulkupload": "1.0"
                        }
                    }
                }
            }
        }
        """##
        let fileUrl =
            FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let data = Data(repeating: 1, count: defaultFileChunkSize + 1)
        try data.write(to: fileUrl)

        let remoteInterface =
            MockRemoteInterface(account: Self.account, rootItem: MockRemoteItem.rootItem(account: Self.account))
        remoteInterface.capabilities = capabilities

        let remotePath = Self.account.davFilesUrl + "/file.txt"
        let uploadedChunks = UploadChunkRecorder()
        let result = await NextcloudFileProviderKit.upload(
            fileLocatedAt: fileUrl.path,
            toRemotePath: remotePath,
            usingRemoteInterface: remoteInterface,
            withAccount: Self.account,
            forItemWithIdentifier: "caps-no-chunk-size-item",
            dbManager: Self.dbManager,
            log: FileProviderLogMock(),
            chunkUploadCompleteHandler: { uploadedChunks.record($0) }
        )

        XCTAssertNil(result.failure)
        XCTAssertEqual(result.size, Int64(data.count))
        XCTAssertNotNil(result.ocId)
        XCTAssertNotNil(result.etag)

        XCTAssertEqual(uploadedChunks.chunks.first?.size, Int64(defaultFileChunkSize))
        XCTAssertEqual(uploadedChunks.chunks.last?.size, 1)
    }

    /// F3 content-safety: a prior interrupted chunked upload of a *different* version of the same item
    /// (different derived id) must NOT be resumed. Its stale chunk bookkeeping is swept and the upload
    /// starts fresh, so old chunks can never be spliced into the new content.
    func testChunkedUploadDiscardsStaleChunksAfterContentChange() async throws {
        try await assertChunkedUploadDiscardsStaleChunks(creatingNewFile: false)
    }

    func testChunkedCreateDiscardsStaleChunksWhenSizeAndMtimeMatch() async throws {
        try await assertChunkedUploadDiscardsStaleChunks(creatingNewFile: true)
    }

    func testExclusiveChunkedEditRestartsWhenBytesChangeAtTheSameSizeAndMtime() async throws {
        try await assertConflictCopyChunksRestartWhenBytesChange(replacesExistingCopy: false)
    }

    func testSupersedingChunkedConflictCopyRestartsWhenBytesChangeAtTheSameSizeAndMtime() async throws {
        try await assertConflictCopyChunksRestartWhenBytesChange(replacesExistingCopy: true)
    }

    private func assertConflictCopyChunksRestartWhenBytesChange(replacesExistingCopy: Bool) async throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let oldBytes = Data("11112222".utf8)
        let newBytes = Data("33334444".utf8)
        try oldBytes.write(to: fileURL)

        let root = MockRemoteItem.rootItem(account: Self.account)
        let remote = MockRemoteInterface(account: Self.account, rootItem: root)
        let itemId = UUID().uuidString
        let filename = "report (conflicted copy).txt"
        let remotePath = Self.account.davFilesUrl + "/" + filename
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let chunkSize = oldBytes.count / 2
        let options: NKRequestOptions
        let sourceMetadata: SendableItemMetadata?
        let destinationETag: String?
        if replacesExistingCopy {
            let publishedCopy = MockRemoteItem(
                identifier: "accepted-copy",
                versionIdentifier: "accepted-etag",
                name: filename,
                remotePath: remotePath,
                data: Data("Published copy".utf8),
                account: Self.account.ncKitAccount,
                username: Self.account.username,
                userId: Self.account.id,
                serverUrl: Self.account.serverUrl
            )
            root.addChild(publishedCopy)
            remote.enforceUploadIfMatch = true
            var syntheticCopy = publishedCopy.toItemMetadata(account: Self.account)
            syntheticCopy.ocId = itemId
            syntheticCopy.status = Status.uploadConflictCopy.rawValue
            sourceMetadata = syntheticCopy
            destinationETag = publishedCopy.versionIdentifier
            options = .init()
        } else {
            sourceMetadata = nil
            destinationETag = nil
            options = .init(customHeader: ["If-None-Match": "*"])
        }
        remote.chunkUploadCompletedChunkCount = 1
        remote.uploadError = NKError(statusCode: 503, fallbackDescription: "Upload interrupted")

        func upload(recording chunks: UploadChunkRecorder? = nil) async -> UploadResult {
            await NextcloudFileProviderKit.upload(
                fileLocatedAt: fileURL.path,
                toRemotePath: remotePath,
                sourceMetadata: sourceMetadata,
                usingRemoteInterface: remote,
                withAccount: Self.account,
                inChunksSized: chunkSize,
                forItemWithIdentifier: itemId,
                dbManager: Self.dbManager,
                modificationDate: date,
                options: options,
                destinationEtag: destinationETag,
                log: FileProviderLogMock(),
                chunkUploadCompleteHandler: { chunks?.record($0) }
            )
        }

        let interrupted = await upload()
        XCTAssertEqual(interrupted.failure?.underlyingError.errorCode, 503)
        let prefix = chunkUploadIdentifierPrefix(forItemWithIdentifier: itemId)
        let stagedUpload = try XCTUnwrap(Self.dbManager.remoteChunkStoreFolderNames()?.first { $0.hasPrefix(prefix) })
        XCTAssertEqual(Self.dbManager.remoteFileChunks(uploadId: stagedUpload)?.map(\.fileName), ["2"])

        try newBytes.write(to: fileURL)
        remote.uploadError = nil
        remote.chunkUploadCompletedChunkCount = nil
        let uploadedChunks = UploadChunkRecorder()
        let retried = await upload(recording: uploadedChunks)
        XCTAssertNil(retried.failure)
        XCTAssertEqual(uploadedChunks.chunks.map(\.fileName), ["1", "2"])
        XCTAssertEqual(root.children.first { $0.remotePath == remotePath }?.data, newBytes)
    }

    private func assertChunkedUploadDiscardsStaleChunks(creatingNewFile: Bool) async throws {
        let fileUrl =
            FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fileUrl) }
        let data = Data(repeating: 1, count: 8)
        let remoteInterface =
            MockRemoteInterface(account: Self.account, rootItem: MockRemoteItem.rootItem(account: Self.account))
        let chunkSize = 3
        let itemIdentifier = UUID().uuidString
        let remotePath = Self.account.davFilesUrl + "/file.txt"
        let newModificationDate = Date(timeIntervalSince1970: 1_700_000_000)
        let log = FileProviderLogMock()
        let cancellation = NetworkOperationCancellation(log: log)

        let staleModificationDate = creatingNewFile ? newModificationDate : Date(timeIntervalSince1970: 1_600_000_000)
        var staleChecksum: String?
        if creatingNewFile {
            try Data(repeating: 0, count: data.count).write(to: fileUrl)
            staleChecksum = try CreateUploadChecksum.header(forFileAt: fileUrl.path, cancellation: cancellation)
        }
        let staleUploadId = chunkUploadIdentifier(
            forItemWithIdentifier: itemIdentifier,
            fileSize: Int64(data.count),
            modificationDate: staleModificationDate,
            version: staleChecksum.map { (remotePath, $0) }
        )
        let staleChunksDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("stale-chunks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: staleChunksDirectory,
            withIntermediateDirectories: true
        )
        try Data([1]).write(to: staleChunksDirectory.appendingPathComponent("2"))
        remoteInterface.chunkUploadDirectories[staleUploadId] = staleChunksDirectory
        defer { try? FileManager.default.removeItem(at: staleChunksDirectory) }

        if creatingNewFile {
            let pendingChunk = RemoteFileChunk(fileName: "2", size: Int64(chunkSize), remoteChunkStoreFolderName: staleUploadId)
            XCTAssertTrue(Self.dbManager.addRemoteFileChunks([pendingChunk]))
        } else {
            // Seed the interrupted upload pointer after its individual chunk rows were consumed.
            var metadata = SendableItemMetadata(ocId: itemIdentifier, fileName: "file.txt", account: Self.account)
            metadata.status = Status.uploadError.rawValue
            metadata.chunkUploadId = staleUploadId
            Self.dbManager.addItemMetadata(metadata)
        }

        try data.write(to: fileUrl)
        let newChecksum = try creatingNewFile ? CreateUploadChecksum.header(forFileAt: fileUrl.path, cancellation: cancellation) : nil
        let newUploadId = chunkUploadIdentifier(
            forItemWithIdentifier: itemIdentifier,
            fileSize: Int64(data.count),
            modificationDate: newModificationDate,
            version: newChecksum.map { (remotePath, $0) }
        )
        XCTAssertNotEqual(staleUploadId, newUploadId)

        let uploadedChunks = UploadChunkRecorder()
        let result = await NextcloudFileProviderKit.upload(
            fileLocatedAt: fileUrl.path,
            toRemotePath: remotePath,
            usingRemoteInterface: remoteInterface,
            withAccount: Self.account,
            inChunksSized: chunkSize,
            forItemWithIdentifier: itemIdentifier,
            dbManager: Self.dbManager,
            modificationDate: newModificationDate,
            creatingNewFile: creatingNewFile,
            log: log,
            chunkUploadCompleteHandler: { uploadedChunks.record($0) }
        )
        if let attempt = result.createAttempt {
            Self.dbManager.discardPendingCreateUpload(attempt)
        }

        XCTAssertNil(result.failure)

        // The old metadata pointer is consumed before it is replaced with the new attempt.
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: itemIdentifier)?.chunkUploadId)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleChunksDirectory.path))
        XCTAssertFalse(Self.dbManager.hasRemoteFileChunks(uploadId: staleUploadId))

        // The upload started fresh (chunk 1 was re-sent, not resumed from chunk 2).
        let firstUploadedChunk = try XCTUnwrap(uploadedChunks.chunks.first)
        XCTAssertEqual(Int(firstUploadedChunk.fileName), 1)
        XCTAssertNotNil(remoteInterface.completedChunkTransferSize[newUploadId])
    }
}
