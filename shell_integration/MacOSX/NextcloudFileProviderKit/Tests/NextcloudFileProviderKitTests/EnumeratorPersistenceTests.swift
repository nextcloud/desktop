//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import Alamofire
@preconcurrency import FileProvider
import Foundation
import GRDB
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
@testable import NextcloudKit
import os
import Testing
@testable import TestInterface

@Suite("Enumerator metadata persistence")
struct EnumeratorPersistenceTests {
    private let account: Account
    private let manager: FilesDatabaseManager
    private let folder: MockRemoteItem
    private let file: MockRemoteItem
    private let remote: MockRemoteInterface
    private let anchorDate = Date(timeIntervalSinceNow: -60)

    init() {
        self.init(account: DatabaseTestSuites.account)
    }

    private init(account: Account) {
        self.account = account
        manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let folder = MockRemoteItem(
            identifier: "folder",
            versionIdentifier: "folder-v1",
            name: "folder",
            remotePath: account.davFilesUrl + "/folder",
            directory: true,
            account: account.ncKitAccount,
            username: account.username,
            userId: account.id,
            serverUrl: account.serverUrl
        )
        let file = MockRemoteItem(
            identifier: "file",
            versionIdentifier: "file-v1",
            name: "file.txt",
            remotePath: folder.remotePath + "/file.txt",
            account: account.ncKitAccount,
            username: account.username,
            userId: account.id,
            serverUrl: account.serverUrl
        )
        folder.parent = root
        root.children = [folder]
        file.parent = folder
        folder.children = [file]
        self.folder = folder
        self.file = file
        remote = MockRemoteInterface(account: account, rootItem: root)

        var folderMetadata = folder.toItemMetadata(account: account)
        folderMetadata.visitedDirectory = true
        folderMetadata.syncTime = Date(timeIntervalSinceNow: -120)
        manager.addItemMetadata(folderMetadata)
        var fileMetadata = file.toItemMetadata(account: account)
        fileMetadata.syncTime = folderMetadata.syncTime
        manager.addItemMetadata(fileMetadata)
    }

    @Test func failedWriteReturnsAnErrorWithoutUnpersistedMetadata() async throws {
        file.versionIdentifier = "file-v2"
        try manager.setItemMetadataWriteFailureForTesting(true)

        let result = await readFolder()

        #expect(remote.readOperationCount == 1)
        #expect(result.error == .metadataDatabaseWriteFailed)
        #expect(result.error?.fileProviderError?.code == .cannotSynchronize)
        #expect(result.metadatas == nil)
        #expect(result.changes == nil)
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == "file-v1")
    }

    @Test(arguments: [false, true])
    func singleItemReadReportsMergedUpdate(saveFails: Bool) async throws {
        var cached = file.toItemMetadata(account: account)
        cached.downloaded = true
        cached.keepDownloaded = true
        manager.addItemMetadata(cached)
        file.versionIdentifier = "file-v2"

        let pending: SendableItemMetadata? = if saveFails {
            try #require(manager.setStatusForItemMetadata(cached, status: .uploading))
        } else {
            nil
        }
        if saveFails {
            // A pending upload returns before any item insert or update, so fail at transaction start.
            try await manager.writer.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only = ON") }
        }

        let result = await Enumerator.readServerUrl(
            file.remotePath,
            remoteInterface: remote,
            dbManager: manager,
            depth: .target,
            log: FileProviderLogMock()
        )

        if let pending {
            #expect(result.error == .metadataDatabaseWriteFailed)
            #expect(result.error?.fileProviderError?.code == .cannotSynchronize)
            #expect(result.metadatas == nil)
            #expect(result.changes == nil)
            #expect(manager.itemMetadata(ocId: file.identifier) == pending)
            return
        }
        #expect(result.error == nil)
        let reported = try #require(result.metadatas?.first)
        let changes = try #require(result.changes)
        #expect(changes.created.isEmpty)
        #expect(changes.updated == [reported])
        #expect(reported.downloaded)
        #expect(reported.keepDownloaded)
        #expect(reported.etag == "file-v2")
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == "file-v2")
    }

    @Test(arguments: [false, true])
    func singleItemReadReportsCreatedItemWithInheritedPin(saveFails: Bool) async throws {
        manager.removeItemMetadata(ocId: file.identifier)
        _ = try manager.set(keepDownloaded: true, for: folder.toItemMetadata(account: account))
        try manager.setItemMetadataWriteFailureForTesting(saveFails)

        let result = await Enumerator.readServerUrl(
            file.remotePath,
            remoteInterface: remote,
            dbManager: manager,
            depth: .target,
            log: FileProviderLogMock()
        )

        if saveFails {
            #expect(result.error == .metadataDatabaseWriteFailed)
            #expect(result.metadatas == nil)
            #expect(result.changes == nil)
            #expect(manager.itemMetadata(ocId: file.identifier) == nil)
            return
        }
        #expect(result.error == nil)
        let reported = try #require(result.metadatas?.first)
        let changes = try #require(result.changes)
        #expect(changes.created == [reported])
        #expect(changes.updated.isEmpty)
        #expect(reported.keepDownloaded)
        #expect(manager.itemMetadata(ocId: file.identifier)?.keepDownloaded == true)
    }

    @Test func folderListingReportsNewTargetWithInheritedPin() async throws {
        var root = try #require(folder.parent).toItemMetadata(account: account)
        root.keepDownloaded = true
        manager.addItemMetadata(root)
        manager.removeItemMetadata(ocId: folder.identifier)

        let result = await readFolder()

        #expect(result.error == nil)
        let reported = try #require(result.metadatas?.first)
        let saved = try #require(manager.itemMetadata(ocId: folder.identifier))
        #expect(reported.ocId == folder.identifier)
        #expect(reported.keepDownloaded)
        #expect(reported.visitedDirectory)
        #expect(saved.keepDownloaded)
        #expect(saved.visitedDirectory)
    }

    @Test func refusesDAVReadsBeforeReplacingTheAccountSession() async throws {
        let observer = try MockEnumerationObserver(enumerator: makeEnumerator(.rootContainer))
        manager.invalidateForDAVAccountChange()

        await #expect(throws: NSFileProviderError(.cannotSynchronize)) {
            try await observer.enumerateItems()
        }
        #expect(remote.readOperationCount == 0)
        #expect(observer.items.isEmpty)
    }

    @Test func accountChangeCancelsActiveEnumerationWithoutWaitingForItsResponse() async throws {
        file.versionIdentifier = "file-v2"
        let (requestStarted, reportRequestStarted) = AsyncStream<Void>.makeStream()
        let (resumeRead, releaseRead) = AsyncStream<Void>.makeStream()
        defer { releaseRead.finish() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = try #require(URL(string: folder.remotePath))
        let (networkTask, networkCompletion) = observedNetworkTask(in: session, url: url)
        remote.enumerateCallHandler = { _, _, _, _, _, _, _, taskHandler in taskHandler(networkTask) }
        remote.enumerateHandler = {
            reportRequestStarted.yield(())
            reportRequestStarted.finish()
            // Simulate a response already queued for delivery when cancellation arrives.
            await Task.detached {
                var iterator = resumeRead.makeAsyncIterator()
                _ = await iterator.next()
            }.value
            #expect(Task.isCancelled)
        }

        let enumerator = try makeEnumerator(.init(folder.identifier))
        let anchor = Enumerator.syncAnchor(at: anchorDate, storeIdentity: manager.storeIdentity)
        let observer = MockChangeObserver(enumerator: enumerator)
        let enumeration = Task {
            do {
                try await observer.enumerateChanges(from: anchor)
                return nil as NSFileProviderError.Code?
            } catch {
                return (error as? NSFileProviderError)?.code
            }
        }
        defer { enumeration.cancel() }
        try #require(try await nextTestValue(from: requestStarted) != nil)

        let operations = manager.syncOperations
        operations.stopAcceptingWork()
        let rejected = MockChangeObserver(enumerator: enumerator)
        await #expect(throws: NSFileProviderError(.serverUnreachable)) {
            try await rejected.enumerateChanges(from: anchor)
        }
        #expect(remote.readOperationCount == 1)

        operations.cancelReadsAndResumeWrites()
        let drain = Task { await operations.waitForWrites() }
        #expect(try await testTaskValue(of: drain))
        #expect(try await nextTestValue(from: networkCompletion) == NSURLErrorCancelled)
        let incomingAccount = Account(
            user: account.username,
            id: account.id,
            serverUrl: "https://replacement.example.invalid",
            password: account.password
        )
        let replacement = try manager.replacingDAVAccount(with: incomingAccount)
        manager.invalidateForDAVAccountChange()
        releaseRead.finish()

        #expect(try await testTaskValue(of: enumeration) == .syncAnchorExpired)
        #expect(observer.finishes.isEmpty)
        #expect(observer.changedItems.isEmpty)
        #expect(observer.deletedItemIdentifiers.isEmpty)
        #expect(replacement.itemMetadata(ocId: file.identifier)?.etag == "file-v1")
    }

    @Test func workingSetKeepsItsAnchorAndReportsTheChangeAfterRetry() async throws {
        folder.versionIdentifier = "folder-v2"
        file.versionIdentifier = "file-v2"
        try manager.setItemMetadataWriteFailureForTesting(true)
        let anchor = Enumerator.syncAnchor(at: anchorDate, storeIdentity: manager.storeIdentity)
        let failed = try MockChangeObserver(enumerator: makeEnumerator(.workingSet))

        try await failed.enumerateChanges(from: anchor)

        #expect(failed.error == nil)
        #expect(failed.changedItems.isEmpty)
        #expect(failed.deletedItemIdentifiers.isEmpty)
        #expect(failed.finishes.last?.anchor.rawValue == anchor.rawValue)
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == "file-v1")

        try manager.setItemMetadataWriteFailureForTesting(false)
        let recovered = try MockChangeObserver(enumerator: makeEnumerator(.workingSet))
        try await recovered.enumerateChanges(from: anchor)

        #expect(recovered.error == nil)
        #expect(recovered.changedItems.contains { $0.itemIdentifier.rawValue == file.identifier })
        #expect(recovered.deletedItemIdentifiers.isEmpty)
        let recoveredAnchor = try #require(recovered.finishes.last?.anchor)
        #expect(recoveredAnchor.rawValue != anchor.rawValue)
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == "file-v2")
    }

    @Test func accountSetupLetsCommittedContainerChangesReachFinder() async throws {
        file.versionIdentifier = "file-v2"
        let operations = manager.syncOperations
        let observation = DatabaseRegionObservation(tracking: ItemMetadataRecord.all()).start(
            in: manager.writer,
            onError: { Issue.record($0) },
            onChange: { _ in operations.stopAcceptingWork() }
        )
        defer { observation.cancel() }

        let enumerator = try makeEnumerator(.init(folder.identifier))
        let anchor = Enumerator.syncAnchor(at: anchorDate, storeIdentity: manager.storeIdentity)
        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges(from: anchor)
        #expect(!operations.isAcceptingWork)
        #expect(observer.changedItems.map(\.itemIdentifier.rawValue) == [file.identifier])
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == "file-v2")
    }

    @Test func containerChangeEnumerationReportsThePersistenceError() async throws {
        file.versionIdentifier = "file-v2"
        try manager.setItemMetadataWriteFailureForTesting(true)
        let observer = try MockChangeObserver(enumerator: makeEnumerator(.init(folder.identifier)))

        await #expect(throws: NSFileProviderError(.cannotSynchronize)) {
            try await observer.enumerateChanges(from: Enumerator.syncAnchor(at: anchorDate, storeIdentity: manager.storeIdentity))
        }

        let error = try #require(observer.error) as NSError
        #expect(error.domain == NSFileProviderErrorDomain)
        #expect(error.code == NSFileProviderError.Code.cannotSynchronize.rawValue)
        #expect(observer.finishes.isEmpty)
        #expect(observer.changedItems.isEmpty)
        #expect(observer.deletedItemIdentifiers.isEmpty)
    }

    @Test func unchangedDirectoryReturnsAnEmptyChangeSet() async throws {
        let result = await readFolder()

        #expect(result.error == nil)
        #expect(result.metadatas?.count == 2)
        let changes = try #require(result.changes)
        #expect(changes.created.isEmpty)
        #expect(changes.updated.isEmpty)
        #expect(changes.deleted.isEmpty)
    }

    @Test func successfulWritePersistsAndReportsTheChangedFile() async throws {
        file.versionIdentifier = "file-v2"

        let result = await readFolder()

        #expect(result.error == nil)
        let changes = try #require(result.changes)
        #expect(changes.updated.contains { $0.ocId == file.identifier && $0.etag == "file-v2" })
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == "file-v2")
    }

    @Test func conflictRefreshDoesNotReportARemoteMoveAsDeletion() async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let attempt = try #require(manager.setStatusForItemMetadata(original, status: .uploading))
        let waiting = try #require(manager.recordUploadFailure(
            attempt,
            errorDescription: "Conflict",
            staleLockToken: nil,
            serverVersionConflict: true,
            recovery: .conflict(needsRefresh: true)
        ))
        #expect(waiting.uploadRecovery?.conflictNeedsRefresh == true)
        let destination = account.davFilesUrl + "/" + file.name
        let (_, _, moveError) = await remote.move(
            remotePathSource: file.remotePath,
            remotePathDestination: destination,
            account: account
        )
        try #require(moveError == .success)
        file.versionIdentifier = "file-v2"

        let oldFolder = await readFolder()
        #expect(oldFolder.error == nil)
        #expect(oldFolder.changes?.deleted.isEmpty == true)
        #expect(manager.itemMetadata(ocId: file.identifier)?.deleted == false)

        let newFolder = await Enumerator.readServerUrl(
            account.davFilesUrl,
            remoteInterface: remote,
            dbManager: manager,
            depth: .targetAndDirectChildren,
            log: FileProviderLogMock()
        )
        #expect(newFolder.error == nil)
        let reported = try #require(newFolder.changes?.updated.first { $0.ocId == file.identifier })
        #expect(reported.remotePath() == destination)
        #expect(reported.etag == "file-v2")
        #expect(reported.uploadRecovery?.conflictNeedsRefresh == false)
        #expect(manager.itemMetadata(ocId: file.identifier) == reported)
    }

    @Test func directoryListingPreservesChildrenStoredUnderTheDAVResponseURL() async throws {
        let origin = "https://\(UUID().uuidString.lowercased()).example.invalid"
        let account = Account(
            user: "login",
            id: "backend-id",
            serverUrl: origin + "/instance//nextcloud",
            password: "test"
        )
        let responseDirectoryPath = "/instance/nextcloud" + Account.webDavFilesUrlSuffix + account.id + "/Docs"
        let requestedDirectoryURL = account.davFilesUrl + "/Docs"
        let requestURL = try #require(URL(string: requestedDirectoryURL))
        let manager = DatabaseTestSuites.makeManager(account: account)
        var cached = DatabaseTestSuites.makeFile(
            ocId: "report-id",
            fileName: "Report.txt",
            serverUrl: origin + responseDirectoryPath,
            account: account
        )
        cached.uploaded = true
        cached.downloaded = true
        cached.keepDownloaded = true
        cached.etag = "old-etag"
        try manager.insertForTesting(cached)

        let directoryOcId = "docs-id"
        let etag = "new-etag"
        let body = Data("""
        <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
          <d:response>
            <d:href>\(responseDirectoryPath)/</d:href>
            <d:propstat>
              <d:prop><oc:id>\(directoryOcId)</oc:id><d:resourcetype><d:collection/></d:resourcetype></d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
          <d:response>
            <d:href>\(responseDirectoryPath)/\(cached.fileName)</d:href>
            <d:propstat>
              <d:prop><oc:id>\(cached.ocId)</oc:id><d:getetag>"\(etag)"</d:getetag></d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
        </d:multistatus>
        """.utf8)
        MockHTTPURLProtocol.setResponse(for: requestURL, statusCode: 207, body: body)
        defer { MockHTTPURLProtocol.removeResponse(for: requestURL) }

        let result = await Enumerator.readCompleteDirectory(
            requestedDirectoryURL,
            remoteInterface: nextcloudKitForDAVRead(account: account),
            dbManager: manager,
            expectedDirectoryOcId: directoryOcId,
            log: FileProviderLogMock()
        )

        #expect(result.error == nil)
        #expect(MockHTTPURLProtocol.requests(for: requestURL).map { $0.value(forHTTPHeaderField: "Depth") } == ["1"])
        let stored = try #require(manager.itemMetadata(ocId: cached.ocId))
        #expect(stored.etag == etag)
        #expect(stored.downloaded)
        #expect(stored.keepDownloaded)
    }

    @Test func serverErrorIsPreserved() async {
        let error = NKError(statusCode: 503, fallbackDescription: "Unavailable")
        remote.enumerateErrorBySuffix = ["/folder": error]

        let result = await readFolder()

        #expect(result.error == error)
        #expect(result.metadatas == nil)
        #expect(result.changes == nil)
    }

    @Test(arguments: [
        ("/instance//nextcloud", "/instance//nextcloud"),
        ("/instance/./nextcloud", "/instance/nextcloud"),
        ("/instance/previous/../nextcloud", "/instance/nextcloud")
    ])
    func readsThePathProducedByTheDAVResponseParser(configuredWebroot: String, responseWebroot: String) async throws {
        let origin = "https://\(UUID().uuidString.lowercased()).example.invalid"
        let account = Account(
            user: "login",
            id: "user-id",
            serverUrl: origin + configuredWebroot,
            password: "test"
        )
        let filePath = Account.webDavFilesUrlSuffix + account.id + "/Docs/report.txt"
        let configuredURL = try #require(URL(string: account.serverUrl + filePath))
        let parsedURL = try #require(URL(string: origin + "/instance/nextcloud" + filePath))
        let ocId = "parser-file-id"
        let fileResponse = """
          <d:response>
            <d:href>\(responseWebroot)\(filePath)</d:href>
            <d:propstat>
              <d:prop>
                <oc:id>\(ocId)</oc:id>
                <d:getcontenttype>text/plain</d:getcontenttype>
              </d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
        """
        let body = Data("""
        <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
        \(fileResponse)
        </d:multistatus>
        """.utf8)
        MockHTTPURLProtocol.setResponse(for: configuredURL, statusCode: 207, body: body)
        MockHTTPURLProtocol.setResponse(for: parsedURL, statusCode: 207, body: body)
        defer {
            MockHTTPURLProtocol.removeResponse(for: configuredURL)
            MockHTTPURLProtocol.removeResponse(for: parsedURL)
        }

        let remote = nextcloudKitForDAVRead(account: account)
        let initialRead = await remote.enumerate(remotePath: configuredURL.absoluteString, depth: .target, account: account)
        try #require(initialRead.error == .success)
        let file = try #require(initialRead.files.first)
        try #require(file.matchesResponseItemURL(parsedURL.absoluteString))
        let metadata = file.toItemMetadata()
        try #require(metadata.urlBase == account.serverUrl)

        let manager = DatabaseTestSuites.makeManager(account: account)
        let result = await Enumerator.readServerUrl(
            parsedURL.absoluteString,
            sourceMetadata: metadata,
            remoteInterface: remote,
            dbManager: manager,
            depth: .target,
            log: FileProviderLogMock()
        )
        #expect(result.error == nil)
        #expect(result.metadatas?.map(\.ocId) == [ocId])
    }

    @Test(arguments: [(false, true), (true, true), (false, false), (true, false)])
    func directoryReadAcceptsEquivalentWebrootWithMatchingBackendID(filesRoot: Bool, matchingBackendID: Bool) async throws {
        let origin = "https://\(UUID().uuidString.lowercased()).example.invalid"
        let account = Account(
            user: "login",
            id: "backénd",
            serverUrl: origin + "/N%C3%A9xt",
            password: "test"
        )
        let directorySuffix = filesRoot ? "" : "/Docs"
        let directoryURL = account.davFilesUrl + directorySuffix
        let requestURL = try #require(URL(string: directoryURL))
        let responseBackendID = matchingBackendID ? "back%C3%A9nd" : "backe%CC%81nd"
        let responsePath = "/Ne%CC%81xt" + Account.webDavFilesUrlSuffix + responseBackendID + directorySuffix
        let body = Data("""
        <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
          <d:response>
            <d:href>\(responsePath)/</d:href>
            <d:propstat>
              <d:prop>
                <oc:id>directory-id</oc:id>
                <d:resourcetype><d:collection/></d:resourcetype>
              </d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
          <d:response>
            <d:href>\(responsePath)/report.txt</d:href>
            <d:propstat>
              <d:prop>
                <oc:id>file-id</oc:id>
                <d:getcontenttype>text/plain</d:getcontenttype>
              </d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
        </d:multistatus>
        """.utf8)
        MockHTTPURLProtocol.setResponse(for: requestURL, statusCode: 207, body: body)
        defer { MockHTTPURLProtocol.removeResponse(for: requestURL) }

        let manager = DatabaseTestSuites.makeManager(account: account)
        let result = await Enumerator.readServerUrl(
            directoryURL,
            remoteInterface: nextcloudKitForDAVRead(account: account),
            dbManager: manager,
            depth: .targetAndDirectChildren,
            log: FileProviderLogMock()
        )

        let requests = MockHTTPURLProtocol.requests(for: requestURL)
        #expect(requests.map(\.httpMethod) == ["PROPFIND"])
        #expect(requests.first?.value(forHTTPHeaderField: "Depth") == "1")
        if matchingBackendID {
            #expect(result.error == nil)
            #expect(result.metadatas?.map(\.ocId) == ["directory-id", "file-id"])
            let storedFile = manager.itemMetadata(locatedAtRemoteUrl: directoryURL + "/report.txt")
            #expect(storedFile?.ocId == "file-id")
            #expect(storedFile?.serverUrl.utf8.elementsEqual(directoryURL.utf8) == true)
        } else {
            #expect(result.error == .invalidData)
            #expect(manager.itemMetadata(ocId: "file-id") == nil)
        }
    }

    @Test func relistingWithAnEquivalentDAVWebrootKeepsTheSubfolder() async throws {
        let origin = "https://\(UUID().uuidString.lowercased()).example.invalid"
        let account = Account(user: "login", id: "user-id", serverUrl: origin + "/N%C3%A9xt", password: "test")
        let docsURL = account.davFilesUrl + "/Team/Docs"
        let docsRequestURL = try #require(URL(string: docsURL))
        let subfolderRequestURL = try #require(URL(string: docsURL + "/Sub"))
        let docsResponsePath = "/Ne%CC%81xt" + Account.webDavFilesUrlSuffix + account.id + "/Team/Docs"
        let subfolderResponsePath = docsResponsePath + "/Sub"

        func directoryResponse(_ identifier: String, path: String) -> String {
            """
              <d:response>
                <d:href>\(path)/</d:href>
                <d:propstat>
                  <d:prop>
                    <oc:id>\(identifier)</oc:id>
                    <d:resourcetype><d:collection/></d:resourcetype>
                  </d:prop>
                  <d:status>HTTP/1.1 200 OK</d:status>
                </d:propstat>
              </d:response>
            """
        }

        func multistatus(_ entries: String...) -> Data {
            Data("""
            <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
            \(entries.joined(separator: "\n"))
            </d:multistatus>
            """.utf8)
        }

        let docs = directoryResponse("docs-id", path: docsResponsePath)
        let subfolder = directoryResponse("subfolder-id", path: subfolderResponsePath)
        MockHTTPURLProtocol.setResponse(for: docsRequestURL, statusCode: 207, body: multistatus(docs, subfolder))
        MockHTTPURLProtocol.setResponse(for: subfolderRequestURL, statusCode: 207, body: multistatus(subfolder))
        defer {
            MockHTTPURLProtocol.removeResponse(for: docsRequestURL)
            MockHTTPURLProtocol.removeResponse(for: subfolderRequestURL)
        }

        let manager = DatabaseTestSuites.makeManager(account: account)
        let remote = nextcloudKitForDAVRead(account: account)
        let log = FileProviderLogMock()
        let first = await Enumerator.readServerUrl(docsURL, remoteInterface: remote, dbManager: manager, log: log)
        try #require(first.error == nil)
        try #require(manager.itemMetadata(ocId: "subfolder-id")?.deleted == false)

        let second = await Enumerator.readServerUrl(docsURL, remoteInterface: remote, dbManager: manager, log: log)
        #expect(second.error == nil)
        #expect(second.changes?.deleted.isEmpty == true)
        #expect(manager.itemMetadata(ocId: "subfolder-id")?.deleted == false)
        let requests = MockHTTPURLProtocol.requests(for: docsRequestURL)
        #expect(requests.map(\.httpMethod) == ["PROPFIND", "PROPFIND"])
        #expect(requests.compactMap { $0.value(forHTTPHeaderField: "Depth") } == ["1", "1"])
        #expect(MockHTTPURLProtocol.requests(for: subfolderRequestURL).isEmpty)
    }

    @Test func davReadRejectsThePreviousServerURL() async throws {
        let previousAccount = Account(
            user: account.username,
            id: account.id,
            serverUrl: "https://previous.example.com",
            password: account.password
        )
        try await expectDAVReadToRejectStaleURL(at: previousAccount)
    }

    @Test func davReadRejectsThePreviousURLThatMatchesTheResponseWebroot() async throws {
        let currentAccount = Account(
            user: account.username,
            id: account.id,
            serverUrl: account.serverUrl + "/instance//nextcloud",
            password: account.password
        )
        let previousAccount = Account(
            user: account.username,
            id: account.id,
            serverUrl: account.serverUrl + "/instance/nextcloud",
            password: account.password
        )
        let fixture = Self(account: currentAccount)
        try await fixture.expectDAVReadToRejectStaleURL(at: previousAccount)
    }

    private func nextcloudKitForDAVRead(account: Account) -> NextcloudKit {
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
        return remote
    }

    private func expectDAVReadToRejectStaleURL(at previousAccount: Account) async throws {
        var staleFolder = try #require(manager.itemMetadata(ocId: folder.identifier))
        staleFolder.apply(account: previousAccount)
        staleFolder.serverUrl = previousAccount.davFilesUrl
        let stalePath = staleFolder.remotePath()
        remote.enumerateErrorBySuffix[stalePath] = NKError(statusCode: 404, fallbackDescription: "File not found")

        let result = await Enumerator.readServerUrl(
            stalePath,
            sourceMetadata: staleFolder,
            remoteInterface: remote,
            dbManager: manager,
            log: FileProviderLogMock()
        )

        #expect(result.error == .invalidData)
        #expect(remote.readOperationCount == 0)
        #expect(manager.itemMetadata(ocId: folder.identifier)?.deleted == false)
        #expect(manager.itemMetadata(ocId: file.identifier)?.deleted == false)
    }

    @Test(arguments: [NSFileProviderItemIdentifier.rootContainer.rawValue, "server-root-id"])
    func workingSetRetriesA404ForTheFilesRoot(rootID: String) async throws {
        var root = DatabaseTestSuites.makeFile(
            ocId: rootID,
            fileName: SendableItemMetadata.filesRootPlaceholderName,
            serverUrl: account.davFilesUrl,
            account: account
        )
        root.directory = true
        root.visitedDirectory = true
        root.keepDownloaded = true
        root.syncTime = Date(timeIntervalSinceNow: -120)
        manager.addItemMetadata(root)
        remote.enumerateErrorBySuffix[account.davFilesUrl] = NKError(statusCode: 404, fallbackDescription: "File not found")
        let anchor = Enumerator.syncAnchor(at: anchorDate, storeIdentity: manager.storeIdentity)
        let observer = try MockChangeObserver(enumerator: makeEnumerator(.workingSet))

        try await observer.enumerateChanges(from: anchor)

        #expect(remote.readOperationCount == 2)
        #expect(observer.deletedItemIdentifiers.isEmpty)
        #expect(observer.finishes.last?.anchor.rawValue == anchor.rawValue)
        let savedRoot = try #require(manager.itemMetadata(ocId: rootID))
        #expect(!savedRoot.deleted)
        #expect(savedRoot.keepDownloaded)
    }

    @Test func rootContainerReturnsARetryableErrorWhenDAVReturns404() async throws {
        remote.enumerateErrorBySuffix[account.davFilesUrl] = NKError(statusCode: 404, fallbackDescription: "File not found")
        let anchor = Enumerator.syncAnchor(at: anchorDate, storeIdentity: manager.storeIdentity)
        let observer = try MockChangeObserver(enumerator: makeEnumerator(.rootContainer))

        await #expect(throws: NSFileProviderError(.cannotSynchronize)) {
            try await observer.enumerateChanges(from: anchor)
        }

        #expect(remote.readOperationCount == 1)
        #expect(observer.deletedItemIdentifiers.isEmpty)
    }

    @Test func workingSetReportsA404UnderTheCurrentDAVBaseAsADeletion() async throws {
        remote.enumerateErrorBySuffix = ["/folder": NKError(statusCode: 404, fallbackDescription: "File not found")]
        let observer = try MockChangeObserver(enumerator: makeEnumerator(.workingSet))
        observer.beforeFinishEnumeratingChanges = {
            // Finishing the batch acknowledges the deletion and removes the row.
            let afterScan = Date()
            let changes = manager.pendingWorkingSetChanges(since: anchorDate)
            guard let deletion = changes?.deleted.first(where: { $0.ocId == folder.identifier }) else {
                Issue.record("The working-set scan did not save a deletion after the incoming anchor.")
                return
            }
            #expect(deletion.syncTime > anchorDate)
            #expect(deletion.syncTime <= afterScan)
            #expect(manager.pendingWorkingSetChanges(since: afterScan)?.deleted.isEmpty == true)
        }

        try await observer.enumerateChanges(from: Enumerator.syncAnchor(at: anchorDate, storeIdentity: manager.storeIdentity))

        #expect(remote.readOperationCount == 1)
        #expect(observer.deletedItemIdentifiers == [.init(folder.identifier)])
    }

    @Test func folderTargetWriteFailureStopsBeforePersistingChildren() async throws {
        folder.versionIdentifier = "folder-v2"
        file.versionIdentifier = "file-v2"
        try manager.setItemMetadataWriteFailureForTesting(true, ocId: folder.identifier)

        let result = await readFolder()

        #expect(result.error == .metadataDatabaseWriteFailed)
        #expect(result.metadatas == nil)
        #expect(manager.itemMetadata(ocId: folder.identifier)?.etag == "folder-v1")
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == "file-v1")
    }

    @Test func childWriteFailureRollsBackTheCompleteListingAndAllowsRetry() throws {
        var storedFolder = folder.toNKFile().toItemMetadata()
        storedFolder.visitedDirectory = false
        storedFolder.keepDownloaded = true
        manager.addItemMetadata(storedFolder)
        var stored = file.toNKFile().toItemMetadata()
        stored.keepDownloaded = true
        stored.downloaded = true
        manager.addItemMetadata(stored)
        folder.versionIdentifier = "folder-v2"
        file.versionIdentifier = "file-v2"
        var newFile = file.toNKFile()
        newFile.ocId = "new-file"
        newFile.fileId = "new-file"
        newFile.fileName = "new-file.txt"
        var oldFile = newFile.toItemMetadata()
        oldFile.ocId = "old-file"
        oldFile.fileId = "old-file"
        oldFile.downloaded = true
        oldFile.keepDownloaded = true
        manager.addItemMetadata(oldFile)
        var failingFile = newFile
        failingFile.ocId = "failing-file"
        failingFile.fileId = "failing-file"
        failingFile.fileName = "failing-file.txt"
        var target = folder.toNKFile().toItemMetadata()
        target.visitedDirectory = true
        let listed = [target, file.toNKFile().toItemMetadata(), newFile.toItemMetadata(), failingFile.toItemMetadata()]
        try manager.setItemMetadataWriteFailureForTesting(true, ocId: failingFile.ocId)

        func saveListing() throws -> [SendableItemMetadata] {
            try manager.saveDepth1Listing(
                serverUrl: folder.remotePath,
                updatedMetadatas: listed,
                keepExistingDownloadState: true,
                preserveDeletedTarget: false,
                readStartedAt: Date()
            ).metadatas
        }

        #expect(throws: (any Error).self) { try saveListing() }
        #expect(manager.itemMetadata(ocId: newFile.ocId) == nil)
        #expect(manager.itemMetadata(ocId: oldFile.ocId)?.deleted == false)
        #expect(manager.itemMetadata(ocId: failingFile.ocId) == nil)
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == "file-v1")
        #expect(manager.itemMetadata(ocId: file.identifier)?.keepDownloaded == true)
        #expect(manager.itemMetadata(ocId: file.identifier)?.downloaded == true)
        #expect(manager.itemMetadata(ocId: folder.identifier)?.etag == "folder-v1")
        #expect(manager.itemMetadata(ocId: folder.identifier)?.visitedDirectory == storedFolder.visitedDirectory)

        try manager.setItemMetadataWriteFailureForTesting(false)
        let recovered = try saveListing()
        #expect(recovered.map(\.ocId) == [folder.identifier, file.identifier, newFile.ocId, failingFile.ocId])
        let reported = try #require(recovered.first { $0.ocId == file.identifier })
        #expect(reported.etag == "file-v2")
        #expect(reported.keepDownloaded)
        #expect(reported.downloaded)
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == reported.etag)
        #expect(manager.itemMetadata(ocId: file.identifier)?.keepDownloaded == reported.keepDownloaded)
        #expect(manager.itemMetadata(ocId: file.identifier)?.downloaded == reported.downloaded)
        #expect(manager.itemMetadata(ocId: newFile.ocId)?.keepDownloaded == true)
        #expect(manager.itemMetadata(ocId: newFile.ocId)?.downloaded == true)
        #expect(manager.itemMetadata(ocId: oldFile.ocId)?.deleted == true)
        #expect(manager.itemMetadata(ocId: failingFile.ocId)?.keepDownloaded == true)
        #expect(manager.itemMetadata(ocId: folder.identifier)?.etag == "folder-v2")
        #expect(manager.itemMetadata(ocId: folder.identifier)?.visitedDirectory == true)
    }

    @Test func cancelledListingRollsBackTargetAndChildren() {
        folder.versionIdentifier = "folder-v2"
        file.versionIdentifier = "file-v2"
        let checks = OSAllocatedUnfairLock(initialState: 0)

        #expect(throws: CancellationError.self) {
            try manager.saveDepth1Listing(
                serverUrl: folder.remotePath,
                updatedMetadatas: [folder.toNKFile().toItemMetadata(), file.toNKFile().toItemMetadata()],
                keepExistingDownloadState: true,
                preserveDeletedTarget: false,
                readStartedAt: Date(),
                isCancelled: {
                    checks.withLock { count in
                        count += 1
                        return count >= 2
                    }
                }
            )
        }
        #expect(manager.itemMetadata(ocId: folder.identifier)?.etag == "folder-v1")
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == "file-v1")
    }

    @Test func folderItemReadPropagatesPersistenceFailure() async throws {
        file.versionIdentifier = "file-v2"
        try manager.setItemMetadataWriteFailureForTesting(true, ocId: file.identifier)

        let result = await Enumerator.readCompleteDirectory(
            folder.remotePath,
            remoteInterface: remote,
            dbManager: manager,
            log: FileProviderLogMock()
        )

        #expect(remote.readOperationCount == 1)
        #expect(result.error == .metadataDatabaseWriteFailed)
        #expect(result.error?.fileProviderError?.code == .cannotSynchronize)
        #expect(result.metadatas == nil)
        #expect(result.changes == nil)
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == "file-v1")
    }

    @Test func failedFolderListingDoesNotHideLockChangesFromTheWorkingSet() async throws {
        let account = Account(user: UUID().uuidString, id: "user", serverUrl: "https://mock.nc.com", password: "password")
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let folder = MockRemoteItem(
            identifier: "folder",
            versionIdentifier: "folder-v1",
            name: "folder",
            remotePath: account.davFilesUrl + "/folder",
            directory: true,
            account: account.ncKitAccount,
            username: account.username,
            userId: account.id,
            serverUrl: account.serverUrl
        )
        let file = MockRemoteItem(
            identifier: "file",
            versionIdentifier: "file-v1",
            name: "file.txt",
            remotePath: folder.remotePath + "/file.txt",
            account: account.ncKitAccount,
            username: account.username,
            userId: account.id,
            serverUrl: account.serverUrl
        )
        let laterFile = MockRemoteItem(
            identifier: "later-file",
            versionIdentifier: "later-v1",
            name: "later.txt",
            remotePath: folder.remotePath + "/later.txt",
            account: account.ncKitAccount,
            username: account.username,
            userId: account.id,
            serverUrl: account.serverUrl
        )
        folder.parent = root
        root.children = [folder]
        file.parent = folder
        laterFile.parent = folder
        folder.children = [file, laterFile]
        let baselineDate = Date(timeIntervalSince1970: anchorDate.timeIntervalSince1970.rounded(.down) - 60)
        root.modificationDate = baselineDate
        folder.modificationDate = baselineDate
        file.modificationDate = baselineDate
        laterFile.modificationDate = baselineDate
        for directory in [root, folder] {
            var metadata = directory.toNKFile().toItemMetadata()
            metadata.visitedDirectory = true
            metadata.syncTime = baselineDate
            manager.addItemMetadata(metadata)
        }
        for child in folder.children {
            var metadata = child.toNKFile().toItemMetadata()
            // A downloaded sibling keeps the folder eligible for a scan even with an unchanged ETag.
            metadata.downloaded = child.identifier == laterFile.identifier
            metadata.syncTime = baselineDate
            manager.addItemMetadata(metadata)
        }
        file.locked = true
        file.lockOwner = "other-user"
        file.lockTimeOut = anchorDate.addingTimeInterval(3600)
        laterFile.locked = true
        laterFile.lockOwner = file.lockOwner
        laterFile.lockTimeOut = file.lockTimeOut
        let remote = MockRemoteInterface(account: account, rootItem: root, pagination: true)
        remote.capabilities = remote.capabilities.replacingOccurrences(of: "\"major\": 28", with: "\"major\": 31")
        #expect(remote.directMockCapabilities()?.major == 31)
        let pageSize = folder.children.count + 1
        remote.enumerateCallHandler = { path, depth, _, _, _, _, options, _ in
            #expect(path == folder.remotePath)
            #expect(depth == .targetAndDirectChildren)
            #expect(!options.paginate)
        }
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(folder.identifier),
            remoteInterface: remote,
            dbManager: manager,
            pageSize: pageSize,
            log: FileProviderLogMock()
        )
        try manager.setItemMetadataWriteFailureForTesting(true, ocId: laterFile.identifier)
        let page = NSFileProviderPage.initialPageSortedByName as NSFileProviderPage
        let failed = MockEnumerationObserver(enumerator: enumerator)

        await #expect(throws: NSFileProviderError(.cannotSynchronize)) {
            try await failed.enumerateItemsPage(page: page)
        }

        #expect(remote.readOperationCount == 1)
        #expect(failed.items.isEmpty)
        #expect(manager.itemMetadata(ocId: file.identifier)?.lock == false)
        #expect(manager.itemMetadata(ocId: file.identifier)?.downloaded == false)
        #expect(manager.itemMetadata(ocId: file.identifier)?.syncTime == baselineDate)
        #expect(manager.itemMetadata(ocId: folder.identifier)?.etag == "folder-v1")
        #expect(manager.itemMetadata(ocId: folder.identifier)?.syncTime == baselineDate)
        #expect(manager.itemMetadata(ocId: laterFile.identifier)?.etag == "later-v1")
        #expect(manager.itemMetadata(ocId: laterFile.identifier)?.lock == false)

        try manager.setItemMetadataWriteFailureForTesting(false)
        remote.enumerateCallHandler = nil
        // Change enumeration must still discover the lock before the failed item listing is retried.
        let workingSet = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            remoteInterface: remote,
            dbManager: manager,
            log: FileProviderLogMock()
        )
        let changes = MockChangeObserver(enumerator: workingSet)
        let anchor = Enumerator.syncAnchor(at: anchorDate, storeIdentity: manager.storeIdentity)
        try await changes.enumerateChanges(from: anchor)

        #expect(changes.error == nil)
        #expect(changes.deletedItemIdentifiers.isEmpty)
        let changedFile = try #require(changes.changedItems.first { $0.itemIdentifier.rawValue == file.identifier } as? Item)
        #expect(changedFile.metadata.lock)
        #expect(changedFile.metadata.etag == "file-v1")
        #expect(!changedFile.metadata.downloaded)
        #expect(changedFile.metadata.lockOwner == file.lockOwner)
        #expect(!changedFile.capabilities.contains(.allowsWriting))
        #expect(manager.itemMetadata(ocId: file.identifier)?.lock == true)

        let recovered = MockEnumerationObserver(enumerator: enumerator)
        try await recovered.enumerateItemsPage(page: page)

        #expect(recovered.error == nil)
        let expected = [folder, file, laterFile].map { NSFileProviderItemIdentifier($0.identifier) }
        #expect(Set(recovered.items.map(\.itemIdentifier)) == Set(expected))
        let reportedFile = try #require(recovered.items.first { $0.itemIdentifier.rawValue == file.identifier } as? Item)
        #expect(reportedFile.metadata.lock)
        #expect(!reportedFile.capabilities.contains(.allowsWriting))
        #expect(recovered.page == nil)
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == "file-v1")
    }

    @Test(arguments: [Status.inUpload, .uploading, .uploadError].map(\.rawValue))
    func workingSetFolderReadKeepsPendingUpload(status: Int) async throws {
        manager.setMaterializationStates([(ocId: folder.identifier, downloaded: nil, visitedDirectory: false)])
        var pending = try #require(manager.itemMetadata(ocId: file.identifier))
        pending.status = status
        pending.uploaded = false
        pending.downloaded = true
        pending.chunkUploadId = "pending-chunks"
        pending.sessionError = status == Status.uploadError.rawValue ? "upload failed" : nil
        manager.addItemMetadata(pending)

        remote.enumerateCallHandler = { [folderPath = folder.remotePath] path, depth, _, _, _, _, _, _ in
            #expect(path == folderPath)
            #expect(depth == .targetAndDirectChildren)
        }
        let observer = try MockChangeObserver(enumerator: makeEnumerator(.workingSet))
        let anchor = Enumerator.syncAnchor(at: anchorDate, storeIdentity: manager.storeIdentity)
        try await observer.enumerateChanges(from: anchor)

        #expect(remote.readOperationCount == 1)
        #expect(manager.itemMetadata(ocId: file.identifier) == pending)
        #expect(observer.changedItems.isEmpty)
        #expect(observer.deletedItemIdentifiers.isEmpty)
    }

    @Test func fileReadReportsPinSetDuringRequest() async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let manager = manager
        remote.enumerateHandler = {
            _ = try? manager.set(keepDownloaded: true, for: original)
        }
        file.versionIdentifier = "file-v2"

        let result = await Enumerator.readServerUrl(
            file.remotePath,
            remoteInterface: remote,
            dbManager: manager,
            depth: .target,
            log: FileProviderLogMock()
        )

        let stored = try #require(manager.itemMetadata(ocId: file.identifier))
        #expect(result.error == nil)
        #expect(stored.etag == "file-v2")
        #expect(stored.keepDownloaded)
        #expect(result.metadatas == [stored])
        #expect(result.changes?.updated == [stored])
    }

    @Test func failedFileCacheWriteReturnsARetryableErrorAndLeavesTheRowUnchanged() async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        _ = try manager.set(keepDownloaded: true, for: original)
        let pinned = try #require(manager.itemMetadata(ocId: file.identifier))
        file.versionIdentifier = "file-v2"
        try manager.setItemMetadataWriteFailureForTesting(true)

        let failed = await readFile()
        #expect(failed.error == .metadataDatabaseWriteFailed)
        #expect(failed.error?.fileProviderError?.code == .cannotSynchronize)
        #expect(failed.metadatas == nil)
        #expect(failed.changes == nil)
        #expect(manager.itemMetadata(ocId: file.identifier) == pinned)

        try manager.setItemMetadataWriteFailureForTesting(false)
        let retried = await readFile()
        let saved = try #require(manager.itemMetadata(ocId: file.identifier))
        #expect(retried.error == nil)
        #expect(retried.metadatas == [saved])
        #expect(saved.etag == "file-v2")
        #expect(saved.keepDownloaded)
    }

    @Test(arguments: [Status.inUpload, .uploading, .uploadError].map(\.rawValue))
    func folderReadKeepsPendingChildUpload(status: Int) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        var pending = try #require(manager.setStatusForItemMetadata(original, status: .uploading))
        pending.status = status
        pending.chunkUploadId = "pending-chunks"
        manager.addItemMetadata(pending)

        file.versionIdentifier = "file-v2"
        let result = await readFolder()

        #expect(result.error == nil)
        #expect(manager.itemMetadata(ocId: file.identifier) == pending)
        #expect(result.changes?.isEmpty == true)
    }

    @Test func singleFileReadRetriesAfterUploadFinishes() async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let pending = try #require(manager.setStatusForItemMetadata(original, status: .uploading))
        let manager = manager
        remote.enumerateHandler = {
            // The in-flight read still returns file-v1 after the upload completes locally.
            _ = try? manager.recordSuccessfulUpload(
                pending,
                uploadedOcId: pending.ocId,
                etag: "uploaded-etag",
                modificationDate: pending.date,
                size: pending.size
            )
        }

        let stale = await readFile()

        #expect(stale.error?.fileProviderError?.code == .cannotSynchronize)
        #expect(stale.metadatas == nil)
        #expect(stale.changes == nil)
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == "uploaded-etag")

        remote.enumerateHandler = nil
        file.versionIdentifier = "server-v3"
        let fresh = await readFile()

        #expect(fresh.error == nil)
        #expect(fresh.changes?.updated.first?.etag == "server-v3")
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == "server-v3")
    }

    @Test(arguments: ["server-after-conflict", "W/\"server-after-conflict\""])
    func folderReadRefreshesServerCopyAfterUploadConflict(serverVersion: String) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let attempted = try #require(manager.setStatusForItemMetadata(original, status: .uploading))
        manager.recordUploadFailure(
            attempted,
            errorDescription: "Precondition Failed",
            staleLockToken: nil,
            awaitingReconciliation: true
        )
        file.versionIdentifier = serverVersion

        let result = await readFolder()

        #expect(result.error == nil)
        #expect(result.changes?.created.isEmpty == true)
        #expect(result.changes?.updated.first?.etag == serverVersion)
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == serverVersion)
        #expect(manager.itemMetadata(ocId: file.identifier)?.hasPendingUpload == false)
    }

    enum RenameDiscovery: CaseIterable {
        case singleItem
        case folderChanges
        case folderItems
    }

    @Test(arguments: RenameDiscovery.allCases)
    func remoteRenamePreservesFailedUpload(discovery: RenameDiscovery) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let targetBeforeRename = Item(
            metadata: original,
            parentItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager
        )
        let attempted = try #require(manager.setStatusForItemMetadata(original, status: .uploading))
        var pending = attempted
        pending.chunkUploadId = "pending-chunks"
        manager.addItemMetadata(pending)
        manager.recordUploadFailure(
            attempted,
            errorDescription: "Not Found",
            staleLockToken: nil
        )
        file.name = "renamed.txt"
        file.remotePath = folder.remotePath + "/" + file.name
        file.versionIdentifier = "server-etag"

        let result: RemoteReadResult = switch discovery {
            case .singleItem:
                await readFile()
            case .folderChanges:
                await readFolder()
            case .folderItems:
                await Enumerator.readCompleteDirectory(
                    folder.remotePath,
                    remoteInterface: remote,
                    dbManager: manager,
                    log: FileProviderLogMock()
                )
        }

        #expect(result.error == nil)
        let stored = try #require(manager.itemMetadata(ocId: file.identifier))
        #expect(stored.remotePath() == file.remotePath)
        #expect(stored.status == Status.uploadError.rawValue)
        #expect(stored.sessionError == "Not Found")
        #expect(stored.chunkUploadId == pending.chunkUploadId)
        #expect(stored.etag == original.etag)
        #expect(!stored.uploaded)
        if discovery == .folderItems {
            #expect(result.metadatas?.first { $0.ocId == file.identifier } == stored)
        } else {
            #expect(result.changes?.created.isEmpty == true)
            #expect(result.changes?.updated == [stored])
        }

        let currentItem = Item(
            metadata: stored,
            parentItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager
        )
        let edit = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let contents = Data("Retry after the server rename".utf8)
        try contents.write(to: edit)
        defer { try? FileManager.default.removeItem(at: edit) }

        let (modified, error) = await currentItem.modify(
            itemTarget: targetBeforeRename,
            changedFields: [.contents],
            contents: edit,
            dbManager: manager
        )

        #expect(error == nil)
        #expect(modified?.metadata.remotePath() == file.remotePath)
        #expect(file.data == contents)
        #expect(folder.children.count == 1)
    }

    @Test func olderFolderListingKeepsRediscoveredUploadPath() async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let attempted = try #require(manager.setStatusForItemMetadata(original, status: .uploading))
        manager.recordUploadFailure(
            attempted,
            errorDescription: "Not Found",
            staleLockToken: nil
        )
        var renamed = original
        renamed.apply(fileName: "renamed.txt")
        let newerMetadata = renamed
        let manager = manager
        remote.enumerateHandler = {
            // A newer single-item response commits the rename while the folder read is in flight.
            do {
                _ = try await manager.reconcileItemMetadataFromRemoteRead(
                    newerMetadata,
                    requestedURL: newerMetadata.remotePath(),
                    readStartedAt: Date(),
                    isCancelled: { false }
                )
            } catch {
                Issue.record(error)
            }
        }

        let result = await Enumerator.readServerUrl(
            folder.remotePath,
            remoteInterface: remote,
            dbManager: manager,
            log: FileProviderLogMock()
        )

        #expect(result.error == .staleRemoteRead)
        #expect(result.metadatas == nil)
        #expect(result.changes == nil)
        let stored = try #require(manager.itemMetadata(ocId: file.identifier))
        #expect(stored.remotePath() == newerMetadata.remotePath())
        #expect(stored.status == Status.uploadError.rawValue)
    }

    @Test func completedUploadUpdatesTheExistingRow() async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        var pinned = original
        pinned.keepDownloaded = true
        manager.addItemMetadata(pinned)
        file.versionIdentifier = "file-v2"
        let contents = Data("New uploaded content".utf8)
        let modifiedAt = Date(timeIntervalSince1970: 1_700_000_000.125)
        try await manager.rejectMetadataWriteForTesting(.insert, size: Int64(contents.count))
        var reads: [EnumerateDepth] = []
        remote.enumerateCallHandler = { [file] path, depth, _, _, _, _, _, _ in
            if path == file.remotePath {
                reads.append(depth)
            }
        }

        let (reported, error) = try await uploadEdit(metadata: pinned, contents: contents, modifiedAt: modifiedAt)

        #expect(error == nil)
        #expect(reads.isEmpty)
        #expect(remote.uploadOperationCount == 1)
        #expect(file.data == contents)
        let stored = try #require(manager.itemMetadata(ocId: file.identifier))
        #expect(stored.etag == "file-v2")
        #expect(stored.fileProviderContentVersion == "file-v2")
        #expect(stored.size == Int64(contents.count))
        #expect(stored.date == modifiedAt)
        #expect(stored.syncTime > original.syncTime)
        #expect(stored.keepDownloaded)
        #expect(stored.uploaded)
        #expect(stored.downloaded)
        #expect(stored.status == Status.normal.rawValue)
        #expect(reported?.metadata == stored)
    }

    @Test(arguments: [nil, "", "W/\"file-v2\""] as [String?])
    func uploadWithoutUsableETagVerifiesTheCommittedVersion(responseETag: String?) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let contents = Data("Uploaded without a usable response ETag".utf8)
        remote.omitUploadETag = responseETag == nil
        remote.uploadResponseETag = responseETag
        file.versionIdentifier = "file-v2"

        let modifiedAt = Date(timeIntervalSince1970: 1_700_000_000.125)
        let (reported, error) = try await uploadEdit(metadata: original, contents: contents, modifiedAt: modifiedAt)

        #expect(error == nil)
        #expect(remote.uploadOperationCount == 1)
        #expect(remote.downloadOperationCount == 1)
        #expect(remote.lastDownloadIfMatchHeader == "\"file-v2\"")
        #expect(file.data == contents)
        let stored = try #require(manager.itemMetadata(ocId: file.identifier))
        #expect(reported?.metadata == stored)
        #expect(stored.etag == "file-v2")
        #expect(stored.fileProviderContentVersion == stored.etag)
        #expect(stored.size == Int64(contents.count))
        #expect(stored.date == modifiedAt)
        #expect(stored.status == Status.normal.rawValue)
    }

    enum UploadRetryVerification: CaseIterable {
        case matchingContents
        case changedContents
        case partialResponse
        case unavailable
    }

    @Test(arguments: UploadRetryVerification.allCases, [false, true])
    func uploadRetryVerifiesContentsWithoutWritingAgain(
        verification: UploadRetryVerification,
        useNativeConflictHandling: Bool
    ) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let contents = Data("Uploaded contents".utf8)
        let modifiedAt = Date(timeIntervalSince1970: 1_700_000_000.125)
        let options: NSFileProviderModifyItemOptions = if useNativeConflictHandling, #available(macOS 26.0, *) {
            .failOnConflict
        } else {
            []
        }
        let unavailable = NKError(statusCode: 503, fallbackDescription: "Unavailable")
        remote.omitUploadETag = true
        remote.downloadError = unavailable
        file.versionIdentifier = "file-v2"

        let (firstItem, firstError) = try await uploadEdit(metadata: original, contents: contents, modifiedAt: modifiedAt, options: options)

        #expect(firstItem == nil)
        #expect((firstError as? CocoaError)?.code == .fileWriteUnknown)
        #expect(remote.uploadOperationCount == 1)
        #expect(file.data == contents)
        let stored = try #require(manager.itemMetadata(ocId: original.ocId))
        #expect(stored.etag == original.etag)
        #expect(stored.hasPendingUpload)
        #expect(stored.awaitsUploadVerification)

        remote.downloadError = verification == .unavailable
            ? NKError(statusCode: 412, fallbackDescription: "Precondition failed") : nil
        if verification == .partialResponse {
            remote.conditionalDownloadStatusCode = 206
        }
        if verification == .changedContents {
            file.data = Data("Different content".utf8)
            #expect(file.data?.count == contents.count)
            #expect(file.modificationDate == modifiedAt)
            file.versionIdentifier = "other-edit"
        }

        let databaseURL = try #require(manager.databaseURL)
        let reopened = try FilesDatabaseManager(
            account: account,
            databaseDirectory: databaseURL.deletingLastPathComponent(),
            fileProviderDomainIdentifier: .init(databaseURL.deletingPathExtension().lastPathComponent),
            log: FileProviderLogMock(),
            defaults: DatabaseTestSuites.defaults
        )
        let (reported, error) = try await uploadEdit(
            metadata: original,
            contents: contents,
            modifiedAt: modifiedAt,
            options: options,
            database: reopened
        )

        #expect(remote.uploadOperationCount == 1)
        #expect(remote.downloadOperationCount == 2)
        #expect(remote.lastDownloadIfMatchHeader == "\"\(file.versionIdentifier)\"")
        let afterRetry = try #require(reopened.itemMetadata(ocId: original.ocId))
        switch verification {
            case .matchingContents:
                #expect(error == nil)
                #expect(reported?.metadata == afterRetry)
                #expect(afterRetry.etag == "file-v2")
                #expect(afterRetry.size == Int64(contents.count))
                #expect(afterRetry.status == Status.normal.rawValue)
            case .changedContents:
                #expect(reported == nil)
                if useNativeConflictHandling, #available(macOS 26.0, *) {
                    #expect(error as? NSFileProviderError == NSFileProviderError(.localVersionConflictingWithServer))
                } else {
                    #expect((error as? CocoaError)?.code == .fileWriteUnknown)
                }
                #expect(afterRetry.etag == original.etag)
                #expect(!afterRetry.hasPendingUpload)
                #expect(!afterRetry.awaitsUploadVerification)

                // The normal listing must publish the remote edit while the local retry stays guarded.
                let listing = await Enumerator.readServerUrl(
                    folder.remotePath,
                    remoteInterface: remote,
                    dbManager: reopened,
                    depth: .targetAndDirectChildren,
                    log: FileProviderLogMock()
                )
                #expect(listing.error == nil)
                let refreshed = try #require(reopened.itemMetadata(ocId: original.ocId))
                #expect(refreshed.etag == "other-edit")
                #expect(listing.changes?.updated.first { $0.ocId == original.ocId }?.etag == refreshed.etag)

                let staleVersion = NSFileProviderItemVersion(contentVersion: Data(original.etag.utf8), metadataVersion: Data())
                let (_, staleError) = try await uploadEdit(
                    metadata: refreshed,
                    contents: contents,
                    modifiedAt: modifiedAt,
                    database: reopened,
                    baseVersion: staleVersion
                )
                #expect((staleError as? CocoaError)?.code == .fileWriteUnknown)
                #expect(remote.uploadOperationCount == 1)
                #expect(file.data == Data("Different content".utf8))

                remote.omitUploadETag = false
                let (_, freshError) = try await uploadEdit(metadata: refreshed, contents: contents, modifiedAt: modifiedAt, database: reopened)
                #expect(freshError == nil)
                #expect(remote.uploadOperationCount == 2)
                #expect(remote.lastUploadIfMatchHeader == "\"other-edit\"")
                #expect(file.data == contents)
            case .partialResponse, .unavailable:
                #expect(reported == nil)
                #expect((error as? CocoaError)?.code == .fileWriteUnknown)
                #expect(afterRetry.etag == original.etag)
                #expect(afterRetry.hasPendingUpload)
        }
    }

    @Test func conflictVerificationRetriesWhenTheFileMovesWhileReading() async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let acceptedBytes = Data("Accepted edit".utf8)
        let remoteEdit = Data("Concurrent server edit".utf8)
        let modifiedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let oldPath = file.remotePath
        let newPath = folder.remotePath + "/relocated.txt"
        remote.omitUploadETag = true
        remote.downloadError = NKError(statusCode: 503, fallbackDescription: "Unavailable")
        file.versionIdentifier = "file-v2"

        let (_, firstError) = try await uploadEdit(metadata: original, contents: acceptedBytes, modifiedAt: modifiedAt)

        #expect((firstError as? CocoaError)?.code == .fileWriteUnknown)
        let pending = try #require(manager.itemMetadata(ocId: original.ocId))
        let acceptedDigest = try #require(pending.acceptedUploadDigest)
        remote.downloadError = nil
        file.data = remoteEdit
        file.versionIdentifier = "file-v3"

        let (reported, error): (Item?, Error?)
        do {
            remote.downloadCompletionHandler = { [account, manager, remote] in
                let (_, _, moveError) = await remote.move(
                    remotePathSource: oldPath,
                    remotePathDestination: newPath,
                    account: account
                )
                #expect(moveError == .success)
                let read = await Enumerator.readServerUrl(
                    newPath,
                    remoteInterface: remote,
                    dbManager: manager,
                    depth: .target,
                    log: FileProviderLogMock()
                )
                #expect(read.error == nil)
                #expect(read.changes?.updated.first?.remotePath() == newPath)
            }
            defer { remote.downloadCompletionHandler = nil }
            (reported, error) = try await uploadEdit(metadata: pending, contents: acceptedBytes, modifiedAt: modifiedAt)
        }

        #expect(reported == nil)
        #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        let relocated = try #require(manager.itemMetadata(ocId: original.ocId))
        #expect(relocated.remotePath() == newPath)
        #expect(relocated.session != pending.session)
        #expect(relocated.acceptedUploadDigest == acceptedDigest)

        let (_, conflictError) = try await uploadEdit(metadata: relocated, contents: acceptedBytes, modifiedAt: modifiedAt)

        #expect((conflictError as? CocoaError)?.code == .fileWriteUnknown)
        let conflicted = try #require(manager.itemMetadata(ocId: original.ocId))
        #expect(conflicted.uploadRecovery?.conflictNeedsRefresh == true)
        #expect(!conflicted.hasPendingUpload)
        #expect(file.data == remoteEdit)
        #expect(remote.uploadOperationCount == 1)
    }

    enum DelayedGuardedListing: CaseIterable {
        case fullFolder
        case missingChild
        case formerParent
    }

    @Test(arguments: DelayedGuardedListing.allCases)
    func delayedFolderReadDoesNotRegressTheGuardedUploadBase(listing: DelayedGuardedListing) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let pending = try #require(manager.setStatusForItemMetadata(original, status: .uploading))
        let conflicted = try #require(manager.recordUploadFailure(
            pending,
            errorDescription: "A different edit reached the server",
            staleLockToken: nil,
            serverVersionConflict: true,
            recovery: .conflict(needsRefresh: true)
        ))
        let delayedSnapshot = EnumeratorPersistenceTests(account: account)
        delayedSnapshot.file.versionIdentifier = "older-b"
        if listing == .missingChild {
            delayedSnapshot.folder.children.removeAll()
        }
        let delayedRemote = delayedSnapshot.remote
        let remoteFolderPath = folder.remotePath
        let (readStarted, reportReadStarted) = AsyncStream<Date>.makeStream()
        let (resumeRead, allowRead) = AsyncStream<Void>.makeStream()
        defer { allowRead.finish() }
        delayedRemote.enumerateHandler = {
            reportReadStarted.yield(Date())
            for await _ in resumeRead {
                break
            }
        }
        let olderRead = Task { [manager] in
            await Enumerator.readServerUrl(
                remoteFolderPath,
                remoteInterface: delayedRemote,
                dbManager: manager,
                depth: .targetAndDirectChildren,
                log: FileProviderLogMock()
            )
        }
        defer { olderRead.cancel() }
        let startedEvent = try await nextTestValue(from: readStarted)
        let olderReadWentToNetworkAt = try #require(startedEvent)
        #expect(conflicted.syncTime < olderReadWentToNetworkAt)

        file.versionIdentifier = "live-c"
        let newer: RemoteReadResult
        if listing == .formerParent {
            let (_, _, moveError) = await remote.move(
                remotePathSource: file.remotePath,
                remotePathDestination: account.davFilesUrl + "/" + file.name,
                account: account
            )
            #expect(moveError == .success)
            newer = await readFile()
        } else {
            newer = await readFolder()
        }
        #expect(newer.error == nil)
        #expect(newer.changes?.updated.first { $0.ocId == original.ocId }?.etag == "live-c")
        let ready = try #require(manager.itemMetadata(ocId: original.ocId))
        #expect(ready.etag == "live-c")
        #expect(ready.uploadRecovery?.conflictNeedsRefresh == false)
        #expect(olderReadWentToNetworkAt < ready.syncTime)

        allowRead.yield(())
        let delayed = try await testTaskValue(of: olderRead)
        #expect(delayed.error == nil)
        let afterDelayedRead = try #require(manager.itemMetadata(ocId: original.ocId))
        #expect(afterDelayedRead == ready)
        let published = delayed.metadatas?.first { $0.ocId == original.ocId }
        if listing == .formerParent {
            #expect(published == nil)
            #expect(afterDelayedRead.serverUrl == account.davFilesUrl)
            return
        }
        #expect(published?.etag == "live-c")
        #expect(delayed.changes?.deleted.contains { $0.ocId == original.ocId } != true)

        if listing == .missingChild {
            folder.children.removeAll()
            let fresh = await readFolder()
            #expect(fresh.changes?.deleted.contains { $0.ocId == original.ocId } == true)
            #expect(manager.itemMetadata(ocId: original.ocId)?.deleted == true)
            return
        }

        #expect(file.versionIdentifier == "live-c")
        let base = NSFileProviderItemVersion(contentVersion: Data("live-c".utf8), metadataVersion: Data())
        let options: NSFileProviderModifyItemOptions = if #available(macOS 26.0, *) {
            .failOnConflict
        } else {
            []
        }
        let (_, editError) = try await uploadEdit(
            metadata: afterDelayedRead,
            contents: Data("Local edit based on C".utf8),
            modifiedAt: Date(),
            options: options,
            baseVersion: base
        )

        #expect(editError == nil)
        #expect(remote.uploadOperationCount == 1)
        #expect(remote.lastUploadIfMatchHeader == "\"live-c\"")
    }

    @Test func freshGuardedListingKeepsTheLockPreservedPublishedVersion() async throws {
        var guarded = try #require(manager.itemMetadata(ocId: file.identifier))
        guarded.session = UploadRecovery.conflict(needsRefresh: false).makeSessionIdentifier()
        guarded.fileProviderContentVersion = "published-content"
        guarded.etag = "locked-etag"
        guarded.lockToken = "local-lock"
        manager.addItemMetadata(guarded)
        file.versionIdentifier = "locked-etag"

        let listing = await readFolder()
        let published = try #require(listing.metadatas?.first { $0.ocId == guarded.ocId })
        #expect(published.fileProviderContentVersion == "published-content")
        #expect(published.etag == "locked-etag")

        let downloadListing = await Enumerator.readServerUrl(
            folder.remotePath,
            remoteInterface: remote,
            dbManager: manager,
            expectedDirectoryOcId: folder.identifier,
            log: FileProviderLogMock()
        )
        let raw = try #require(downloadListing.metadatas?.first { $0.ocId == guarded.ocId })
        #expect(raw.fileProviderContentVersion == nil)
        #expect(raw.etag == "locked-etag")
    }

    @Test(arguments: [false, true])
    func guardedUploadDistinguishesAStaleLockFromAConflict(versionChanged: Bool) async throws {
        var stored = try #require(manager.itemMetadata(ocId: file.identifier))
        stored.session = UploadRecovery.conflict(needsRefresh: false).makeSessionIdentifier()
        stored.lockToken = "expired-lock"
        manager.addItemMetadata(stored)
        if versionChanged {
            file.versionIdentifier = "other-edit"
        }
        remote.uploadError = NKError(statusCode: 412, fallbackDescription: "Precondition failed")
        let options: NSFileProviderModifyItemOptions = if #available(macOS 26.0, *) {
            .failOnConflict
        } else {
            []
        }
        let contents = Data("Edited after conflict".utf8)

        let (_, error) = try await uploadEdit(metadata: stored, contents: contents, modifiedAt: Date(), options: options)

        if versionChanged, #available(macOS 26.0, *) {
            #expect(error as? NSFileProviderError == NSFileProviderError(.localVersionConflictingWithServer))
        } else {
            #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        }
        #expect(remote.lastUploadIfMatchHeader == "\"\(stored.etag)\"")
        #expect(remote.lastUploadIfHeader?.contains("expired-lock") == true)
        let afterFailure = try #require(manager.itemMetadata(ocId: file.identifier))
        #expect(afterFailure.lockToken == nil)
        #expect(afterFailure.uploadRecovery?.conflictNeedsRefresh == versionChanged)
        #expect(afterFailure.hasPendingUpload != versionChanged)

        if !versionChanged {
            remote.uploadError = nil
            let (_, retryError) = try await uploadEdit(metadata: afterFailure, contents: contents, modifiedAt: Date(), options: options)
            #expect(retryError == nil)
            #expect(remote.lastUploadIfHeader == nil)
            #expect(remote.lastUploadIfMatchHeader == "\"\(stored.etag)\"")
        }
    }

    @Test func cancellingUploadVerificationKeepsTheAcceptedEditPending() async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let contents = Data("Accepted edit".utf8)
        let progress = Progress()
        remote.omitUploadETag = true
        remote.downloadCompletionHandler = { progress.cancel() }
        file.versionIdentifier = "file-v2"

        let (reported, error) = try await uploadEdit(metadata: original, contents: contents, modifiedAt: Date(), progress: progress)

        #expect(reported == nil)
        #expect((error as? CocoaError)?.code == .userCancelled)
        #expect(remote.uploadOperationCount == 1)
        #expect(remote.downloadOperationCount == 1)
        let pending = try #require(manager.itemMetadata(ocId: file.identifier))
        #expect(pending.awaitsUploadVerification)

        let retry = Progress()
        retry.cancel()
        let (_, retryError) = try await uploadEdit(metadata: pending, contents: contents, modifiedAt: Date(), progress: retry)

        #expect((retryError as? CocoaError)?.code == .userCancelled)
        #expect(remote.uploadOperationCount == 1)
        #expect(remote.downloadOperationCount == 1)
        #expect(manager.itemMetadata(ocId: file.identifier)?.awaitsUploadVerification == true)
    }

    @Test(arguments: [false, true])
    func uploadRetryVerifiesAcceptedVersionBeforeSendingNewerLocalEdit(useNativeConflictHandling: Bool) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let firstContents = Data("First local edit".utf8)
        let newerContents = Data("Second local edit".utf8)
        let firstModifiedAt = Date(timeIntervalSince1970: 1_700_000_000.125)
        let newerModifiedAt = Date(timeIntervalSince1970: 1_700_000_300.250)
        let options: NSFileProviderModifyItemOptions = if useNativeConflictHandling, #available(macOS 26.0, *) {
            .failOnConflict
        } else {
            []
        }
        remote.omitUploadETag = true
        remote.downloadError = NKError(statusCode: 503, fallbackDescription: "Unavailable")
        file.versionIdentifier = "file-v2"

        let (firstItem, firstError) = try await uploadEdit(
            metadata: original,
            contents: firstContents,
            modifiedAt: firstModifiedAt,
            options: options
        )

        #expect(firstItem == nil)
        #expect((firstError as? CocoaError)?.code == .fileWriteUnknown)
        #expect(remote.uploadOperationCount == 1)
        #expect(file.data == firstContents)
        #expect(manager.itemMetadata(ocId: original.ocId)?.awaitsUploadVerification == true)

        let databaseURL = try #require(manager.databaseURL)
        let reopened = try FilesDatabaseManager(
            account: account,
            databaseDirectory: databaseURL.deletingLastPathComponent(),
            fileProviderDomainIdentifier: .init(databaseURL.deletingPathExtension().lastPathComponent),
            log: FileProviderLogMock(),
            defaults: DatabaseTestSuites.defaults
        )
        remote.downloadError = nil
        remote.omitUploadETag = false
        remote.uploadHandler = { [remote, remotePath = file.remotePath, accountKey = account.ncKitAccount] in
            remote.item(remotePath: remotePath, account: accountKey)?.versionIdentifier = "file-v3"
        }
        let (reported, error) = try await uploadEdit(
            metadata: original,
            contents: newerContents,
            modifiedAt: newerModifiedAt,
            options: options,
            database: reopened
        )

        #expect(error == nil)
        #expect(remote.downloadOperationCount == 2)
        #expect(remote.lastDownloadIfMatchHeader == "\"file-v2\"")
        #expect(remote.uploadOperationCount == 2)
        #expect(remote.lastUploadIfMatchHeader == "\"file-v2\"")
        #expect(file.data == newerContents)
        let stored = try #require(reopened.itemMetadata(ocId: original.ocId))
        #expect(reported?.metadata == stored)
        #expect(stored.etag == "file-v3")
        #expect(stored.date == newerModifiedAt)
        #expect(stored.status == Status.normal.rawValue)
    }

    @Test(arguments: [false, true])
    func retryOfAcceptedEditKeepsNewerUploadAttempt(includesRename: Bool) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let acceptedBytes = Data("Accepted edit".utf8)
        let newerBytes = Data("Newer local edit".utf8)
        let modifiedAt = Date(timeIntervalSince1970: 1_700_000_000)
        remote.omitUploadETag = true
        remote.downloadError = NKError(statusCode: 503, fallbackDescription: "Unavailable")
        file.versionIdentifier = "file-v2"

        let (_, firstError) = try await uploadEdit(metadata: original, contents: acceptedBytes, modifiedAt: modifiedAt)

        #expect((firstError as? CocoaError)?.code == .fileWriteUnknown)
        #expect(file.data == acceptedBytes)
        let pending = try #require(manager.itemMetadata(ocId: original.ocId))
        #expect(pending.awaitsUploadVerification)

        remote.omitUploadETag = false
        remote.downloadError = nil
        let (uploadStarted, reportUploadStarted) = AsyncStream<Void>.makeStream()
        let (resumeUpload, allowUpload) = AsyncStream<Void>.makeStream()
        defer {
            allowUpload.finish()
            remote.uploadHandler = nil
        }
        remote.uploadHandler = { [remote, remotePath = file.remotePath, accountKey = account.ncKitAccount] in
            guard remote.uploadOperationCount == 2 else { return }
            reportUploadStarted.yield(())
            for await _ in resumeUpload {
                break
            }
            remote.item(remotePath: remotePath, account: accountKey)?.versionIdentifier = "file-v3"
        }
        let pendingItem = Item(
            metadata: pending,
            parentItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager
        )
        let newerContents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try newerBytes.write(to: newerContents)
        defer { try? FileManager.default.removeItem(at: newerContents) }
        let newerUpload = Task { [manager] in
            await pendingItem.modify(
                itemTarget: pendingItem,
                baseVersion: pendingItem.itemVersion,
                changedFields: [.contents],
                contents: newerContents,
                dbManager: manager
            )
        }
        defer { newerUpload.cancel() }
        _ = try await nextTestValue(from: uploadStarted)

        let active = try #require(manager.itemMetadata(ocId: original.ocId))
        #expect(active.status == Status.uploading.rawValue)
        #expect(active.session != pending.session)
        #expect(file.data == acceptedBytes)

        var retryMetadata = active
        if includesRename {
            retryMetadata.apply(fileName: "renamed.txt")
        }
        let retryTarget = Item(
            metadata: retryMetadata,
            parentItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager
        )
        let acceptedContents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try acceptedBytes.write(to: acceptedContents)
        defer { try? FileManager.default.removeItem(at: acceptedContents) }
        let (retried, retryError) = await pendingItem.modify(
            itemTarget: retryTarget,
            baseVersion: pendingItem.itemVersion,
            changedFields: includesRename ? [.contents, .filename] : [.contents],
            contents: acceptedContents,
            dbManager: manager
        )

        #expect(retried == nil)
        #expect((retryError as? CocoaError)?.code == .fileWriteUnknown)
        #expect(manager.itemMetadata(ocId: original.ocId)?.session == active.session)
        #expect(remote.downloadOperationCount == 2)
        #expect(remote.lastMoveRemotePathSource == nil)
        allowUpload.yield(())
        let (reported, error) = try await testTaskValue(of: newerUpload)
        #expect(error == nil)
        #expect(reported?.metadata.etag == "file-v3")
        #expect(manager.itemMetadata(ocId: original.ocId)?.etag == "file-v3")
        #expect(file.data == newerBytes)
    }

    @Test(arguments: [false, true])
    func interruptedSupersedingUploadCanVerifyTheAcceptedEditAfterReopening(serverRenamedFile: Bool) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let contents = Data("Accepted edit".utf8)
        let modifiedAt = Date(timeIntervalSince1970: 1_700_000_000)
        remote.omitUploadETag = true
        remote.downloadError = NKError(statusCode: 503, fallbackDescription: "Unavailable")
        file.versionIdentifier = "file-v2"

        let (_, firstError) = try await uploadEdit(metadata: original, contents: contents, modifiedAt: modifiedAt)

        #expect((firstError as? CocoaError)?.code == .fileWriteUnknown)
        let pending = try #require(manager.itemMetadata(ocId: original.ocId))
        let interrupted = try #require(manager.setStatusForItemMetadata(pending, status: .uploading, replacingVerifiedUpload: true))
        #expect(interrupted.status == Status.uploading.rawValue)

        let databaseURL = try #require(manager.databaseURL)
        let reopened = try FilesDatabaseManager(
            account: account,
            databaseDirectory: databaseURL.deletingLastPathComponent(),
            fileProviderDomainIdentifier: .init(databaseURL.deletingPathExtension().lastPathComponent),
            log: FileProviderLogMock(),
            defaults: DatabaseTestSuites.defaults
        )
        remote.downloadError = nil

        if serverRenamedFile {
            let destination = folder.remotePath + "/relocated.txt"
            let (_, _, moveError) = await remote.move(
                remotePathSource: file.remotePath,
                remotePathDestination: destination,
                account: account
            )
            try #require(moveError == .success)

            do {
                try #require(manager.beginItemModification(ocId: interrupted.ocId))
                defer { manager.endItemModification(ocId: interrupted.ocId) }
                let activeRead = await readFile(database: reopened)
                #expect(activeRead.error == .invalidData)
                #expect(activeRead.metadatas == nil)
                #expect(activeRead.changes == nil)
                #expect(reopened.itemMetadata(ocId: interrupted.ocId) == interrupted)
            }

            let read = await readFile(database: reopened)
            #expect(read.error == nil)
            let relocated = try #require(read.changes?.updated.first)
            #expect(relocated.remotePath() == destination)
            #expect(relocated.status == Status.uploadError.rawValue)
            #expect(relocated.acceptedUploadDigest == interrupted.acceptedUploadDigest)
            #expect(relocated.session != interrupted.session)
        }

        let current = try #require(reopened.itemMetadata(ocId: interrupted.ocId))
        let (reported, error) = try await uploadEdit(metadata: current, contents: contents, modifiedAt: modifiedAt, database: reopened)

        #expect(error == nil)
        #expect(reported?.metadata.etag == "file-v2")
        #expect(reported?.metadata.remotePath() == file.remotePath)
        #expect(reopened.itemMetadata(ocId: original.ocId)?.status == Status.normal.rawValue)
        #expect(remote.uploadOperationCount == 1)
    }

    @Test func failedCompletionUpdateReturnsAnErrorWithoutPublishingPartOfTheUpload() async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let contents = Data("On the server despite a failed database write".utf8)
        file.versionIdentifier = "file-v2"
        try await manager.rejectMetadataWriteForTesting(.update, size: Int64(contents.count))

        let (reported, error) = try await uploadEdit(metadata: original, contents: contents, modifiedAt: Date())

        #expect(reported == nil)
        #expect(error as? NSFileProviderError == NSFileProviderError(.cannotSynchronize))
        #expect(remote.uploadOperationCount == 1)
        #expect(file.data == contents)
        let stored = try #require(manager.itemMetadata(ocId: file.identifier))
        #expect(stored.etag == original.etag)
        #expect(stored.size == original.size)
        #expect(stored.date == original.date)
        #expect(stored.syncTime == original.syncTime)
        #expect(stored.hasPendingUpload)
        #expect(stored.awaitsUploadVerification)
    }

    enum VerificationBeforeParentMove: CaseIterable {
        case initialReadback
        case matchingRetry
        case conflictingRetry
        case supersedingRetry
    }

    @Test(arguments: VerificationBeforeParentMove.allCases)
    func uploadVerificationRetriesWhenTheParentMovesAfterReadback(verification: VerificationBeforeParentMove) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let acceptedBytes = Data("Accepted edit".utf8)
        let localBytes = verification == .supersedingRetry ? Data("Newer local edit".utf8) : acceptedBytes
        let relocatedBytes = switch verification {
            case .conflictingRetry, .supersedingRetry: acceptedBytes
            case .initialReadback, .matchingRetry: Data("Different edit at the moved location".utf8)
        }
        let modifiedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let oldParentPath = folder.remotePath
        let newParentPath = account.davFilesUrl + "/relocated-folder"
        let newFilePath = newParentPath + "/" + file.name
        remote.omitUploadETag = true
        file.versionIdentifier = "file-v2"

        let verifying: SendableItemMetadata
        if verification == .initialReadback {
            verifying = original
        } else {
            remote.downloadError = NKError(statusCode: 503, fallbackDescription: "Unavailable")
            let (_, error) = try await uploadEdit(metadata: original, contents: acceptedBytes, modifiedAt: modifiedAt)
            #expect((error as? CocoaError)?.code == .fileWriteUnknown)
            verifying = try #require(manager.itemMetadata(ocId: original.ocId))
            #expect(verifying.awaitsUploadVerification)
            remote.downloadError = nil
        }
        if verification == .conflictingRetry {
            file.data = Data("Different edit at the old location".utf8)
            file.versionIdentifier = "other-edit"
        }

        let (reported, error): (Item?, Error?)
        do {
            remote.downloadCompletionHandler = { [weak remote, manager, account] in
                guard let remote else { return }
                let (_, _, moveError) = await remote.move(
                    remotePathSource: oldParentPath,
                    remotePathDestination: newParentPath,
                    account: account
                )
                #expect(moveError == .success)
                if let movedFile = remote.item(remotePath: newFilePath, account: account.ncKitAccount) {
                    movedFile.data = relocatedBytes
                    movedFile.versionIdentifier = "file-v3"
                }
                let read = await Enumerator.readServerUrl(
                    account.davFilesUrl,
                    remoteInterface: remote,
                    dbManager: manager,
                    log: FileProviderLogMock()
                )
                #expect(read.error == nil)
                #expect(manager.itemMetadata(ocId: original.ocId)?.serverUrl == newParentPath)
            }
            defer { remote.downloadCompletionHandler = nil }
            (reported, error) = try await uploadEdit(metadata: verifying, contents: localBytes, modifiedAt: modifiedAt)
        }

        #expect(reported == nil)
        #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        let moved = try #require(manager.itemMetadata(ocId: original.ocId))
        #expect(moved.remotePath() == newFilePath)
        #expect(moved.etag == original.etag)
        #expect(moved.awaitsUploadVerification)
        #expect(file.data == relocatedBytes)

        if verification == .conflictingRetry {
            let (completed, retryError) = try await uploadEdit(metadata: moved, contents: acceptedBytes, modifiedAt: modifiedAt)
            #expect(retryError == nil)
            #expect(completed?.metadata.etag == "file-v3")
        }
        #expect(remote.uploadOperationCount == 1)
    }

    @Test(arguments: [404, 412])
    func supersedingUploadRetriesWhenTheSourceMovesBeforeConditionalPUT(statusCode: Int) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let acceptedBytes = Data("Accepted edit".utf8)
        let newerBytes = Data("Newer local edit".utf8)
        let modifiedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let oldParentPath = folder.remotePath
        let oldFilePath = file.remotePath
        let newParentPath = account.davFilesUrl + "/relocated-folder"
        let newFilePath = newParentPath + "/" + file.name
        let options: NSFileProviderModifyItemOptions = if #available(macOS 26.0, *) {
            .failOnConflict
        } else {
            []
        }
        remote.omitUploadETag = true
        remote.downloadError = NKError(statusCode: 503, fallbackDescription: "Unavailable")
        file.versionIdentifier = "file-v2"

        let (_, firstError) = try await uploadEdit(
            metadata: original,
            contents: acceptedBytes,
            modifiedAt: modifiedAt,
            options: options
        )

        #expect((firstError as? CocoaError)?.code == .fileWriteUnknown)
        let pending = try #require(manager.itemMetadata(ocId: original.ocId))
        let acceptedDigest = try #require(pending.acceptedUploadDigest)
        remote.downloadError = nil
        remote.omitUploadETag = false

        let (reported, error): (Item?, Error?)
        do {
            remote.uploadHandler = { [weak remote, manager, account] in
                guard let remote else { return }
                #expect(remote.lastUploadIfMatchHeader == "\"file-v2\"")
                let (_, _, moveError) = await remote.move(
                    remotePathSource: oldParentPath,
                    remotePathDestination: newParentPath,
                    account: account
                )
                #expect(moveError == .success)
                #expect(remote.item(remotePath: oldFilePath, account: account.ncKitAccount) == nil)
                #expect(remote.item(remotePath: newFilePath, account: account.ncKitAccount)?.identifier == original.ocId)
                let read = await Enumerator.readServerUrl(
                    account.davFilesUrl,
                    remoteInterface: remote,
                    dbManager: manager,
                    log: FileProviderLogMock()
                )
                #expect(read.error == nil)
                #expect(manager.itemMetadata(ocId: original.ocId)?.remotePath() == newFilePath)
                remote.uploadError = NKError(statusCode: statusCode, fallbackDescription: "The upload target no longer exists.")
            }
            defer {
                remote.uploadHandler = nil
                remote.uploadError = nil
            }
            (reported, error) = try await uploadEdit(
                metadata: pending,
                contents: newerBytes,
                modifiedAt: modifiedAt,
                options: options
            )
        }

        #expect(reported == nil)
        #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        let moved = try #require(manager.itemMetadata(ocId: original.ocId))
        #expect(moved.remotePath() == newFilePath)
        #expect(moved.acceptedUploadDigest == acceptedDigest)
        #expect(moved.uploadRecovery?.conflictNeedsRefresh == nil)
        #expect(file.data == acceptedBytes)
        #expect(remote.uploadOperationCount == 2)

        remote.uploadResponseETag = "file-v3"
        let (retried, retryError) = try await uploadEdit(
            metadata: moved,
            contents: newerBytes,
            modifiedAt: modifiedAt,
            options: options
        )

        #expect(retryError == nil)
        #expect(retried?.metadata.remotePath() == newFilePath)
        #expect(retried?.metadata.etag == "file-v3")
        #expect(remote.lastUploadIfMatchHeader == "\"file-v2\"")
        #expect(remote.uploadOperationCount == 3)
        #expect(file.data == newerBytes)
    }

    @Test func guardedUploadReportsChangedVersionForSameItemWithoutALock() async throws {
        var stored = try #require(manager.itemMetadata(ocId: file.identifier))
        stored.session = UploadRecovery.conflict(needsRefresh: false).makeSessionIdentifier()
        manager.addItemMetadata(stored)
        let serverContents = Data("Concurrent server edit".utf8)
        file.data = serverContents
        file.versionIdentifier = "other-edit"
        remote.uploadError = NKError(statusCode: 412, fallbackDescription: "Precondition failed")
        let options: NSFileProviderModifyItemOptions = if #available(macOS 26.0, *) {
            .failOnConflict
        } else {
            []
        }

        let (reported, error) = try await uploadEdit(
            metadata: stored,
            contents: Data("Newer local edit".utf8),
            modifiedAt: Date(),
            options: options
        )

        #expect(reported == nil)
        if #available(macOS 26.0, *) {
            #expect(error as? NSFileProviderError == NSFileProviderError(.localVersionConflictingWithServer))
        } else {
            #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        }
        #expect(remote.lastUploadIfMatchHeader == "\"\(stored.etag)\"")
        #expect(remote.lastUploadIfHeader == nil)
        let afterFailure = try #require(manager.itemMetadata(ocId: file.identifier))
        #expect(afterFailure.uploadRecovery?.conflictNeedsRefresh == true)
        #expect(!afterFailure.hasPendingUpload)
        #expect(file.data == serverContents)
    }

    @Test func rejectedUploadReportsCollisionWithoutReadback() async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let contents = Data("Pending local edit".utf8)
        let originalContents = file.data
        let folderID = folder.identifier
        remote.uploadError = NKError(statusCode: 405, fallbackDescription: "Method Not Allowed")
        remote.uploadHandler = { [manager] in
            manager.removeItemMetadata(ocId: folderID)
        }
        remote.enumerateCallHandler = { [manager] _, _, _, _, _, _, _, _ in
            #expect(manager.itemMetadata(ocId: folderID) != nil)
        }

        let (reported, error) = try await uploadEdit(metadata: original, contents: contents, modifiedAt: Date())

        #expect(reported == nil)
        #expect((error as? NSFileProviderError)?.code == .filenameCollision)
        let collision = try #require(error) as NSError
        #expect(collision.userInfo[NSFileProviderErrorItemKey] == nil)
        #expect(remote.uploadOperationCount == 1)
        #expect(file.data == originalContents)
        let stored = try #require(manager.itemMetadata(ocId: original.ocId))
        #expect(stored.hasPendingUpload)
        #expect(stored.etag == original.etag)
    }

    @Test(arguments: [Data(), Data("W/\"base\"".utf8), Data("bad,base".utf8), Data([0xFF])])
    func uploadRejectsAnUnusableBaseVersion(contentVersion: Data) async throws {
        var original = try #require(manager.itemMetadata(ocId: file.identifier))
        if contentVersion.isEmpty {
            original.etag = ""
            original.downloaded = true
            manager.addItemMetadata(original)
        }
        let baseVersion = NSFileProviderItemVersion(contentVersion: contentVersion, metadataVersion: Data())
        let originalContents = file.data

        for _ in 0 ..< 2 {
            let current = try #require(manager.itemMetadata(ocId: original.ocId))
            let (uploaded, error) = try await uploadEdit(
                metadata: current,
                contents: Data("Pending local edit".utf8),
                modifiedAt: Date(),
                baseVersion: baseVersion
            )

            #expect(uploaded == nil)
            #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        }
        #expect(remote.uploadOperationCount == 0)
        #expect(file.data == originalContents)
        #expect(manager.itemMetadata(ocId: original.ocId)?.status == Status.uploadAwaitingReconciliation.rawValue)
    }

    @Test func successfulResponseForDifferentIdentityLeavesTheUploadPending() async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        file.versionIdentifier = "server-after-upload"
        remote.uploadResponseOcId = "different-file"

        let (uploaded, error) = try await uploadEdit(
            metadata: original,
            contents: Data("Pending local edit".utf8),
            modifiedAt: Date()
        )

        #expect(uploaded == nil)
        #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        let stored = try #require(manager.itemMetadata(ocId: original.ocId))
        #expect(stored.hasPendingUpload)
        #expect(stored.status == Status.uploadAwaitingReconciliation.rawValue)
        #expect(stored.etag == original.etag)
    }

    @Test(arguments: [false, true])
    func collisionErrorUsesOnlyCachedParentMetadata(parentIsCached: Bool) async throws {
        if !parentIsCached {
            manager.removeItemMetadata(ocId: folder.identifier)
        }
        let error = NKError(statusCode: 405, fallbackDescription: "Method Not Allowed")

        let mappedError = await error.fileProviderError(
            handlingCollisionAgainstItemInRemotePath: file.remotePath,
            dbManager: manager,
            remoteInterface: remote,
            log: FileProviderLogMock()
        )

        #expect((mappedError as? NSFileProviderError)?.code == .filenameCollision)
        let collision = try #require(mappedError) as NSError
        let item = collision.userInfo[NSFileProviderErrorItemKey] as? Item
        #expect(item?.parentItemIdentifier.rawValue == (parentIsCached ? folder.identifier : nil))
        #expect(remote.readOperationCount == 0)
    }

    @Test(arguments: [true, false])
    func uploadCompletesAfterParentRenameOnlyWithMatchingIdentity(matchesIdentity: Bool) async throws {
        var original = try #require(manager.itemMetadata(ocId: file.identifier))
        original.fileId = "42"
        manager.addItemMetadata(original)
        let originalOcId = original.ocId
        let oldParentPath = folder.remotePath
        let renamedParentPath = account.davFilesUrl + "/renamed-folder"
        let contents = Data("Uploaded before parent rename".utf8)
        file.versionIdentifier = "file-v2"
        if !matchesIdentity {
            file.identifier = "replacement-file"
        }
        remote.uploadCompletionHandler = { [weak remote, manager, account] in
            guard let remote else { return }
            let (_, _, moveError) = await remote.move(
                remotePathSource: oldParentPath,
                remotePathDestination: renamedParentPath,
                overwrite: false,
                account: account,
                options: .init(),
                taskHandler: { _ in }
            )
            #expect(moveError == .success)
            let read = await Enumerator.readServerUrl(
                account.davFilesUrl,
                remoteInterface: remote,
                dbManager: manager,
                log: FileProviderLogMock()
            )
            #expect(read.error == nil)
            #expect(manager.itemMetadata(ocId: originalOcId)?.serverUrl == renamedParentPath)
            #expect(manager.itemMetadata(ocId: originalOcId)?.status == Status.uploading.rawValue)
        }

        let (reported, error) = try await uploadEdit(metadata: original, contents: contents, modifiedAt: Date())

        #expect(remote.uploadOperationCount == 1)
        #expect(file.data == contents)
        let stored = try #require(manager.itemMetadata(ocId: original.ocId))
        #expect(stored.serverUrl == renamedParentPath)
        if matchesIdentity {
            #expect(error == nil)
            #expect(reported?.metadata == stored)
            #expect(reported?.parentItemIdentifier == NSFileProviderItemIdentifier(folder.identifier))
            #expect(stored.etag == "file-v2")
            #expect(stored.size == Int64(contents.count))
            #expect(stored.status == Status.normal.rawValue)
            #expect(stored.uploaded)
        } else {
            #expect((error as? CocoaError)?.code == .fileWriteUnknown)
            #expect(reported == nil)
            #expect(stored.etag == original.etag)
            #expect(stored.size == original.size)
            #expect(stored.hasPendingUpload)
        }
    }

    private func uploadEdit(
        metadata: SendableItemMetadata,
        contents: Data,
        modifiedAt: Date,
        targetMetadata: SendableItemMetadata? = nil,
        options: NSFileProviderModifyItemOptions = [],
        database: FilesDatabaseManager? = nil,
        baseVersion: NSFileProviderItemVersion? = nil,
        progress: Progress = .init()
    ) async throws -> (Item?, Error?) {
        let manager = database ?? manager
        let parent = NSFileProviderItemIdentifier(folder.identifier)
        let item = Item(
            metadata: metadata,
            parentItemIdentifier: parent,
            account: account,
            remoteInterface: remote,
            dbManager: manager
        )
        var edited = targetMetadata ?? metadata
        edited.date = modifiedAt
        let target = Item(
            metadata: edited,
            parentItemIdentifier: parent,
            account: account,
            remoteInterface: remote,
            dbManager: manager
        )
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try contents.write(to: url)
        return await item.modify(
            itemTarget: target,
            baseVersion: baseVersion ?? item.itemVersion,
            changedFields: [.contents, .contentModificationDate],
            contents: url,
            options: options,
            progress: progress,
            dbManager: manager
        )
    }

    private func readFile(database: FilesDatabaseManager? = nil) async -> RemoteReadResult {
        await Enumerator.readServerUrl(
            file.remotePath,
            remoteInterface: remote,
            dbManager: database ?? manager,
            depth: .target,
            log: FileProviderLogMock()
        )
    }

    @Test func targetReadRejectsDifferentItemAtPendingUploadPath() async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let pending = try #require(manager.setStatusForItemMetadata(original, status: .uploading))
        file.identifier = "replacement-file"

        let blocked = await readFile()

        #expect(blocked.error == .staleRemoteRead)
        #expect(blocked.metadatas == nil)
        #expect(blocked.changes == nil)
        #expect(manager.itemMetadata(ocId: pending.ocId) == pending)
        #expect(manager.itemMetadata(ocId: file.identifier) == nil)

        manager.removeItemMetadata(ocId: pending.ocId)
        let retried = await readFile()

        #expect(retried.error == nil)
        #expect(retried.metadatas?.map(\.ocId) == [file.identifier])
        #expect(manager.itemMetadata(ocId: file.identifier)?.remotePath() == file.remotePath)
    }

    @Test(arguments: [false, true])
    func listingFailsAsAWholeWhenAnUploadBlocksAName(downloaded: Bool) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        var pending = try #require(manager.setStatusForItemMetadata(original, status: .uploading))
        pending.downloaded = downloaded
        pending.chunkUploadId = "pending-chunks"
        manager.addItemMetadata(pending)

        let moved = await remote.move(
            remotePathSource: file.remotePath,
            remotePathDestination: folder.remotePath + "/renamed.txt",
            account: account
        )
        try #require(moved.error == .success)
        file.versionIdentifier = "server-after-rename"

        let replacement = MockRemoteItem(
            identifier: "replacement",
            versionIdentifier: "replacement-version",
            name: pending.fileName,
            remotePath: pending.remotePath(),
            data: Data("Server replacement".utf8),
            account: account.ncKitAccount,
            username: account.username,
            userId: account.id,
            serverUrl: account.serverUrl
        )
        replacement.parent = folder
        folder.children.insert(replacement, at: 0)

        let result = await readFolder()

        #expect(result.error == .staleRemoteRead)
        #expect(result.metadatas == nil)
        #expect(result.changes == nil)
        #expect(manager.itemMetadata(ocId: replacement.identifier) == nil)
        #expect(manager.itemMetadata(ocId: pending.ocId) == pending)

        manager.setMaterializationStates([(ocId: folder.identifier, downloaded: nil, visitedDirectory: false)])
        remote.enforceUploadIfMatch = true
        let edit = Data("Pending local edit".utf8)
        let serverContents = replacement.data
        for _ in 0 ..< 2 {
            let (uploaded, error) = try await uploadEdit(metadata: pending, contents: edit, modifiedAt: Date())
            #expect(uploaded == nil)
            #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        }
        #expect(remote.uploadOperationCount == 1)
        #expect(remote.lastUploadIfMatchHeader == "\"\(pending.etag)\"")
        #expect(replacement.data == serverContents)
        #expect(manager.itemMetadata(ocId: pending.ocId)?.status == Status.uploadAwaitingReconciliation.rawValue)

        let readCount = remote.readOperationCount
        remote.enumerateCallHandler = { [folderPath = folder.remotePath] path, depth, _, _, _, _, _, _ in
            #expect(path == folderPath)
            #expect(depth == .targetAndDirectChildren)
        }
        let observer = try MockChangeObserver(enumerator: makeEnumerator(.workingSet))
        observer.suggestedBatchSize = 1
        let anchor = Enumerator.syncAnchor(at: anchorDate, storeIdentity: manager.storeIdentity)

        try await observer.enumerateChanges(from: anchor)

        #expect(remote.readOperationCount == readCount + 1)
        #expect(observer.changedItems.map(\.itemIdentifier.rawValue) == [pending.ocId, replacement.identifier])
        #expect(observer.deletedItemIdentifiers.isEmpty)
        let relocated = try #require(manager.itemMetadata(ocId: pending.ocId))
        #expect(relocated.remotePath() == file.remotePath)
        #expect(relocated.hasPendingUpload)
        #expect(relocated.chunkUploadId == pending.chunkUploadId)
        #expect(relocated.etag == pending.etag)
        #expect(manager.itemMetadata(ocId: replacement.identifier)?.remotePath() == pending.remotePath())
    }

    @Test(arguments: [false, true])
    func replacedPendingFileIsListedAndUploadedAsAConflictCopy(unrelatedFolderUnavailable: Bool) async throws {
        var original = try #require(manager.itemMetadata(ocId: file.identifier))
        original.downloaded = true
        manager.addItemMetadata(original)
        let folderID = NSFileProviderItemIdentifier(folder.identifier)
        let originalItem = Item(
            metadata: original,
            parentItemIdentifier: folderID,
            account: account,
            remoteInterface: remote,
            dbManager: manager
        )
        let pending = try #require(manager.setStatusForItemMetadata(original, status: .uploading))

        let replacementData = Data("Remote replacement".utf8)
        file.identifier = "replacement"
        file.versionIdentifier = "replacement-version"
        file.data = replacementData

        let blocked = await readFolder()

        #expect(blocked.error == .staleRemoteRead)
        #expect(manager.itemMetadata(ocId: original.ocId) == pending)
        #expect(manager.itemMetadata(ocId: file.identifier) == nil)

        let activeDelete = await originalItem.delete(dbManager: manager)
        #expect((activeDelete as? CocoaError)?.code == .fileWriteUnknown)
        #expect(remote.lastDeleteRemotePath == nil)

        remote.enforceUploadIfMatch = true
        let edit = Data("Unsynchronised local edit".utf8)
        let (rejected, rejection) = try await uploadEdit(metadata: pending, contents: edit, modifiedAt: Date())

        #expect(rejected == nil)
        #expect((rejection as? CocoaError)?.code == .fileWriteUnknown)
        #expect(remote.lastUploadIfMatchHeader == "\"\(original.etag)\"")
        #expect(file.data == replacementData)
        #expect(manager.itemMetadata(ocId: original.ocId)?.status == Status.uploadAwaitingReconciliation.rawValue)

        let deletionError = await originalItem.delete(dbManager: manager)
        #expect((deletionError as? CocoaError)?.code == .fileWriteUnknown)
        #expect(remote.lastDeleteRemotePath == nil)
        #expect(file.data == replacementData)

        if unrelatedFolderUnavailable {
            let root = try #require(folder.parent)
            let unavailable = MockRemoteItem(
                identifier: "other-folder",
                name: "other-folder",
                remotePath: account.davFilesUrl + "/other-folder",
                directory: true,
                account: account.ncKitAccount,
                username: account.username,
                userId: account.id,
                serverUrl: account.serverUrl
            )
            unavailable.parent = root
            root.children.append(unavailable)
            var metadata = unavailable.toItemMetadata(account: account)
            metadata.visitedDirectory = true
            metadata.syncTime = anchorDate.addingTimeInterval(-1)
            manager.addItemMetadata(metadata)
            remote.enumerateErrorBySuffix = [unavailable.remotePath: NKError(statusCode: 503, fallbackDescription: "Unavailable")]
        }

        let readCount = remote.readOperationCount
        remote.enumerateCallHandler = { _, depth, _, _, _, _, _, _ in
            #expect(depth == .targetAndDirectChildren)
        }
        let observer = try MockChangeObserver(enumerator: makeEnumerator(.workingSet))
        observer.suggestedBatchSize = 1
        let anchor = Enumerator.syncAnchor(at: anchorDate, storeIdentity: manager.storeIdentity)
        try await observer.enumerateChanges(from: anchor)

        #expect(remote.readOperationCount == readCount + (unrelatedFolderUnavailable ? 2 : 1))
        let copy = try #require(manager.itemMetadata(ocId: original.ocId))
        #expect(copy.status == Status.uploadConflictCopy.rawValue)
        #expect(copy.serverUrl == original.serverUrl)
        #expect(copy.fileName == "file (conflicted copy).txt")
        #expect(copy.etag == original.etag)
        #expect(copy.downloaded)
        #expect(!copy.uploaded)
        #expect(manager.itemMetadata(ocId: file.identifier)?.remotePath() == original.remotePath())
        #expect(observer.deletedItemIdentifiers.isEmpty)
        #expect(observer.changedItems.map(\.itemIdentifier.rawValue) == [original.ocId, file.identifier])

        let finder = try MockEnumerationObserver(enumerator: makeEnumerator(folderID))
        finder.suggestedPageSize = 1
        try await finder.enumerateItems()

        let children = finder.items.filter { $0.parentItemIdentifier == folderID }
        #expect(finder.observedPages.count == finder.items.count)
        #expect(children.count == 2)
        #expect(children.map(\.itemIdentifier.rawValue) == [original.ocId, file.identifier])
        let finderCopy = try #require(children.first { $0.itemIdentifier.rawValue == original.ocId } as? Item)
        #expect(finderCopy.filename == copy.fileName)
        #expect(finderCopy.itemVersion.contentVersion == originalItem.itemVersion.contentVersion)
        #expect(finderCopy.itemVersion.metadataVersion != originalItem.itemVersion.metadataVersion)

        remote.enumerateCallHandler = nil
        remote.uploadError = NKError(statusCode: 503, fallbackDescription: "Unavailable")
        let (failed, failure) = try await uploadEdit(
            metadata: copy,
            contents: edit,
            modifiedAt: Date(),
            targetMetadata: original
        )

        #expect(failed == nil)
        #expect(failure != nil)
        #expect(remote.lastUploadIfNoneMatchHeader == "*")
        #expect(folder.children.count == 1)
        #expect(file.data == replacementData)
        let retry = try #require(manager.itemMetadata(ocId: original.ocId))
        #expect(retry.status == Status.uploadConflictCopy.rawValue)
        #expect(retry.remotePath() == copy.remotePath())
        #expect(retry.etag == original.etag)
        let refreshedFinder = try MockEnumerationObserver(enumerator: makeEnumerator(folderID))
        try await refreshedFinder.enumerateItems()
        let refreshedChildren = refreshedFinder.items.filter { $0.parentItemIdentifier == folderID }
        #expect(Set(refreshedChildren.map(\.itemIdentifier.rawValue)) == Set([original.ocId, file.identifier]))

        remote.uploadError = nil
        let (completed, completionError) = try await uploadEdit(
            metadata: retry,
            contents: edit,
            modifiedAt: Date(),
            targetMetadata: original
        )

        #expect(completionError == nil)
        let uploaded = try #require(completed)
        let recovered = try #require(folder.children.first { $0.remotePath == copy.remotePath() })
        #expect(remote.lastUploadIfNoneMatchHeader == "*")
        #expect(uploaded.itemIdentifier.rawValue == recovered.identifier)
        #expect(recovered.identifier != original.ocId)
        #expect(recovered.data == edit)
        #expect(file.data == replacementData)
        #expect(folder.children.count == 2)
        #expect(manager.itemMetadata(ocId: recovered.identifier)?.uploaded == true)
        #expect(manager.itemMetadata(ocId: original.ocId)?.hasPendingUpload != true)

        let lateDelete = await finderCopy.delete(dbManager: manager)
        #expect(lateDelete == nil)
        #expect(remote.lastDeleteRemotePath == nil)
        #expect(folder.children.contains { $0.identifier == recovered.identifier })
    }

    private func readFolder() async -> RemoteReadResult {
        await Enumerator.readServerUrl(
            folder.remotePath,
            remoteInterface: remote,
            dbManager: manager,
            depth: .targetAndDirectChildren,
            log: FileProviderLogMock()
        )
    }

    private func makeEnumerator(_ identifier: NSFileProviderItemIdentifier) throws -> Enumerator {
        try Enumerator(
            enumeratedItemIdentifier: identifier,
            remoteInterface: remote,
            dbManager: manager,
            log: FileProviderLogMock()
        )
    }
}
