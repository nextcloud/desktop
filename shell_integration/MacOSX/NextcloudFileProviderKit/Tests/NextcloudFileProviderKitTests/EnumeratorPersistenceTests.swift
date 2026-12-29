//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import Alamofire
import CryptoKit
@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
@testable import NextcloudKit
import os
import Testing
@testable import TestInterface
import UniformTypeIdentifiers

@Suite("Enumerator metadata persistence")
struct EnumeratorPersistenceTests {
    enum AbandonedUploadMutation: CaseIterable {
        case rename
        case delete
        case excludedDelete
    }

    enum FirstConflictCopyAttempt: CaseIterable {
        case abandonedAfterServerMove
        case liveNameCollision
        case ambiguousServerResponse
        case timeoutWithoutCommit
        case unconfirmedChunkAssembly
        case chunkStagingCancellation
    }

    enum AmbiguousSupersedingCopyEdit: CaseIterable {
        case committed
        case committedWithUnavailableResponse
        case notCommitted
        case differentServerEdit
        case rejected

        var committed: Bool {
            self == .committed || self == .committedWithUnavailableResponse
        }
    }

    enum ConflictCopyReadback: CaseIterable {
        case reopened
        case replacedIdentity
        case changedServerContents
        case missingIdentityWithETag
        case movedParent
        case movedCopy
        case movedCopyWithCachedIdentity
    }

    enum DeletedFile: CaseIterable {
        /// A listing stored the server's file ID.
        case listed
        /// Created on this Mac and deleted on the server before a listing stored its file ID, on a server whose instance ID begins with digits.
        case createdHere
        /// The first upload could not reach the server, so the next attempt checks the file at its path before it writes.
        case serverUnreachableAtFirst
        case timedOut
        case connectionLost
    }

    enum ServerFileAtPath: CaseIterable {
        /// Another client edited the file.
        case changed
        /// Another file took the name.
        case replaced
    }

    enum FileIdSearchReply: CaseIterable {
        /// A multistatus which lists the file at its new path.
        case found
        /// An empty multistatus with a success status other than 207.
        case otherSuccessStatus
        /// The server refuses the search.
        case errorStatus
        /// A multistatus which ends in the middle of an element.
        case truncated
        /// A well-formed page which is no DAV multistatus.
        case htmlPage
        /// A multistatus whose response NextcloudKit could not turn into a file.
        case unreadableResponse
        case responseWithoutNamespace
        case errorElement
        case unsupportedQuery

        var statusCode: Int {
            switch self {
                case .otherSuccessStatus: 200
                case .errorStatus: 405
                case .found, .truncated, .htmlPage, .unreadableResponse, .responseWithoutNamespace, .errorElement, .unsupportedQuery: 207
            }
        }

        /// A body which NextcloudKit reads no file from.
        var body: Data? {
            switch self {
                case .found, .errorStatus:
                    nil
                case .otherSuccessStatus:
                    Data(#"<d:multistatus xmlns:d="DAV:"/>"#.utf8)
                case .truncated:
                    Data(#"<d:multistatus xmlns:d="DAV:"><d:response><d:hr"#.utf8)
                case .htmlPage:
                    Data("<!DOCTYPE html><html><body><p>Moved</p></body></html>".utf8)
                case .responseWithoutNamespace:
                    Data(#"<d:multistatus xmlns:d="DAV:"><response><href>/elsewhere</href></response></d:multistatus>"#.utf8)
                case .errorElement:
                    Data(#"<d:multistatus xmlns:d="DAV:"><d:error/></d:multistatus>"#.utf8)
                case .unsupportedQuery:
                    Data(#"<d:multistatus xmlns:d="DAV:"><d:responsedescription>Unsupported query</d:responsedescription></d:multistatus>"#.utf8)
                case .unreadableResponse:
                    Data(#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/remote.php/dav/files/user/file.txt</d:href></d:response></d:multistatus>"#.utf8)
            }
        }
    }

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

    @Test(arguments: [(412, false), (412, true), (503, false)])
    func permanentlyDeletingARejectedEditWithNoServerSourceDiscardsOnlyLocalState(
        uploadStatus: Int,
        refreshBeforeRemoval: Bool
    ) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        remote.uploadError = NKError(statusCode: uploadStatus, fallbackDescription: "Upload rejected")
        let (reported, error) = try await uploadEdit(
            metadata: original,
            contents: Data("Pending edit".utf8),
            modifiedAt: Date()
        )
        #expect(reported == nil)
        if uploadStatus == 412 {
            #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        } else {
            #expect((error as? NSFileProviderError)?.code == .serverUnreachable)
        }

        if !refreshBeforeRemoval {
            folder.removeChild(file)
        }
        let listing = await readFolder()
        try #require(listing.error == nil)
        let pending = try #require(manager.itemMetadata(ocId: original.ocId))
        let awaitsListing = uploadStatus == 412 && !refreshBeforeRemoval
        let status: Status = awaitsListing ? .uploadAwaitingReconciliation : .uploadError
        #expect(pending.status == status.rawValue)
        #expect(pending.uploaded == refreshBeforeRemoval)
        if refreshBeforeRemoval {
            folder.removeChild(file)
        }
        let item = Item(
            metadata: pending,
            parentItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager
        )

        #expect(await item.delete(trashing: true, dbManager: manager) != nil)
        #expect(manager.itemMetadata(ocId: pending.ocId) == pending)

        remote.enumerateErrorBySuffix[pending.fileName] = NKError(statusCode: 503, fallbackDescription: "Unavailable")
        #expect(await item.delete(dbManager: manager) != nil)
        #expect(manager.itemMetadata(ocId: pending.ocId) == pending)
        remote.enumerateErrorBySuffix = [:]

        if awaitsListing {
            folder.addChild(file)
            #expect(await item.delete(dbManager: manager) != nil)
            #expect(manager.itemMetadata(ocId: pending.ocId) == pending)
            folder.removeChild(file)
        }
        let replacement = Self.makeConflictCopyOccupant(metadata: original, contents: Data("Replacement".utf8), account: account)
        folder.addChild(replacement)
        #expect(await item.delete(dbManager: manager) != nil)
        #expect(manager.itemMetadata(ocId: pending.ocId) == pending)
        #expect(folder.children.contains(replacement))
        folder.removeChild(replacement)

        #expect(await item.delete(dbManager: manager) == nil)
        let discarded = try #require(manager.itemMetadata(ocId: pending.ocId))
        #expect(discarded.deleted)
        #expect(!discarded.hasPendingUpload)
        #expect(remote.lastDeleteRemotePath == nil)
    }

    @Test(arguments: [Status.uploading.rawValue, Status.inUpload.rawValue], AbandonedUploadMutation.allCases)
    func abandonedOrdinaryUploadAllowsExplicitMutation(status: Int, mutation: AbandonedUploadMutation) async throws {
        remote.rootTrashItem = MockRemoteItem.rootTrashItem(account: account)
        let originalPath = file.remotePath
        let acceptedBytes = Data("The server accepted the interrupted edit".utf8)
        file.data = acceptedBytes
        file.versionIdentifier = "accepted-before-reopen"

        var persisted = try #require(manager.itemMetadata(ocId: file.identifier))
        persisted.status = status
        persisted.uploaded = false
        persisted.downloaded = true
        persisted.session = status == Status.uploading.rawValue ? UUID().uuidString : nil
        manager.addItemMetadata(persisted)
        if mutation == .excludedDelete {
            try #require(manager.markItemAsExcludedFromSync(ocId: persisted.ocId))
        }

        let reopened = try reopenDatabase()
        let current = try #require(reopened.itemMetadata(ocId: persisted.ocId))
        #expect(current.status == status)
        let parent = NSFileProviderItemIdentifier(folder.identifier)
        let item = Item(metadata: current, parentItemIdentifier: parent, account: account, remoteInterface: remote, dbManager: reopened)

        if mutation == .rename {
            var targetMetadata = current
            targetMetadata.fileName = "renamed.txt"
            let target = Item(metadata: targetMetadata, parentItemIdentifier: parent, account: account, remoteInterface: remote, dbManager: reopened)
            let (renamed, error) = await item.modify(itemTarget: target, changedFields: [.filename], contents: nil, dbManager: reopened)
            #expect(error == nil)
            #expect(renamed?.itemIdentifier == item.itemIdentifier)
            #expect(file.remotePath == folder.remotePath + "/renamed.txt")
            #expect(file.data == acceptedBytes)
            #expect(remote.lastMoveIfMatchHeader == "\"accepted-before-reopen\"")
        } else {
            #expect(await item.delete(dbManager: reopened) == nil)
            #expect(reopened.itemMetadata(ocId: persisted.ocId)?.deleted == true)
            #expect(remote.lastDeleteRemotePath == (mutation == .excludedDelete ? nil : originalPath))
            #expect(remote.lastDeleteIfMatchHeader == (mutation == .excludedDelete ? nil : "\"accepted-before-reopen\""))
        }
    }

    @Test(arguments: [Status.uploading.rawValue, Status.inUpload.rawValue], [AbandonedUploadMutation.rename, .delete])
    func abandonedUploadFollowsTheOriginalAtItsNewServerName(status: Int, mutation: AbandonedUploadMutation) async throws {
        remote.rootTrashItem = MockRemoteItem.rootTrashItem(account: account)
        var pending = try #require(manager.itemMetadata(ocId: file.identifier))
        pending.status = status
        pending.uploaded = false
        pending.downloaded = true
        pending.session = status == Status.uploading.rawValue ? UUID().uuidString : nil
        manager.addItemMetadata(pending)
        let remoteName = "renamed-on-server.txt"
        let remotePath = folder.remotePath + "/" + remoteName
        let (_, _, moveError) = await remote.move(
            remotePathSource: file.remotePath,
            remotePathDestination: remotePath,
            account: account
        )
        try #require(moveError == .success)
        file.versionIdentifier = "server-v2"
        let reopened = try reopenDatabase()

        func readFolder() async -> RemoteReadResult {
            await Enumerator.readServerUrl(
                folder.remotePath,
                account: account,
                remoteInterface: remote,
                dbManager: reopened,
                log: FileProviderLogMock()
            )
        }

        do {
            try #require(reopened.beginItemModification(ocId: pending.ocId))
            defer { reopened.endItemModification(ocId: pending.ocId) }
            let read = await readFolder()
            #expect(read.error == nil)
            #expect(reopened.itemMetadata(ocId: pending.ocId) == pending)
        }

        let read = await readFolder()
        #expect(read.error == nil)
        let relocated = try #require(reopened.itemMetadata(ocId: pending.ocId))
        #expect(relocated.remotePath() == remotePath)
        #expect(relocated.status == Status.uploadError.rawValue)
        #expect(relocated.hasPendingUpload)
        #expect(relocated.downloaded)
        #expect(relocated.session == pending.session)
        #expect(relocated.etag == pending.etag)
        #expect(read.changes?.updated.contains { $0.ocId == relocated.ocId } == true)
        let parent = NSFileProviderItemIdentifier(folder.identifier)
        let item = Item(metadata: relocated, parentItemIdentifier: parent, account: account, remoteInterface: remote, dbManager: reopened)

        if mutation == .rename {
            let (moved, error) = await item.move(
                newFileName: "renamed-locally.txt",
                newParentItemIdentifier: parent,
                newParentItemRemotePath: folder.remotePath,
                progress: Progress(),
                dbManager: reopened
            )
            #expect(error == nil)
            #expect(moved?.filename == "renamed-locally.txt")
            #expect(remote.lastMoveRemotePathSource == remotePath)
            #expect(remote.lastMoveIfMatchHeader == "\"server-v2\"")
        } else {
            #expect(await item.delete(dbManager: reopened) == nil)
            #expect(reopened.itemMetadata(ocId: relocated.ocId)?.deleted == true)
            #expect(remote.lastDeleteRemotePath == remotePath)
            #expect(remote.lastDeleteIfMatchHeader == "\"server-v2\"")
        }
    }

    @Test(arguments: [Status.uploading.rawValue, Status.uploadError.rawValue], [AbandonedUploadMutation.rename, .delete])
    func abandonedUploadMutationLeavesReplacementUntouched(status: Int, mutation: AbandonedUploadMutation) async throws {
        remote.rootTrashItem = MockRemoteItem.rootTrashItem(account: account)
        let path = file.remotePath
        var current = try #require(manager.itemMetadata(ocId: file.identifier))
        current.status = status
        current.uploaded = false
        manager.addItemMetadata(current)
        file.identifier = "replacement"
        let parent = NSFileProviderItemIdentifier(folder.identifier)
        let item = Item(metadata: current, parentItemIdentifier: parent, account: account, remoteInterface: remote, dbManager: manager)

        if mutation == .rename {
            let (moved, error) = await item.move(
                newFileName: "renamed.txt",
                newParentItemIdentifier: parent,
                newParentItemRemotePath: folder.remotePath,
                progress: Progress(),
                dbManager: manager
            )
            #expect(moved == nil)
            #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        } else {
            let error = await item.delete(dbManager: manager)
            #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        }
        #expect(remote.lastDeleteRemotePath == nil)
        #expect(remote.lastMoveRemotePathSource == nil)
        #expect(manager.itemMetadata(ocId: current.ocId) == current)
        #expect(remote.item(remotePath: path, account: account.ncKitAccount)?.identifier == "replacement")
    }

    @Test func excludingAFailedEditDoesNotDeleteTheReplacement() async throws {
        remote.rootTrashItem = MockRemoteItem.rootTrashItem(account: account)
        let path = file.remotePath
        var pending = try #require(manager.itemMetadata(ocId: file.identifier))
        pending.status = Status.uploadError.rawValue
        pending.uploaded = false
        manager.addItemMetadata(pending)
        file.identifier = "replacement"
        let parent = NSFileProviderItemIdentifier(folder.identifier)
        let item = Item(metadata: pending, parentItemIdentifier: parent, account: account, remoteInterface: remote, dbManager: manager)
        var target = pending
        target.apply(fileName: "renamed.ignore")
        let targetItem = Item(metadata: target, parentItemIdentifier: parent, account: account, remoteInterface: remote, dbManager: manager)
        let ignoredFiles = IgnoredFilesMatcher(ignoreList: ["*.ignore"], log: FileProviderLogMock())

        let (modified, error) = await item.modify(
            itemTarget: targetItem,
            changedFields: [.filename],
            contents: nil,
            ignoredFiles: ignoredFiles,
            dbManager: manager
        )

        #expect(modified == nil)
        #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        #expect(remote.lastDeleteRemotePath == nil)
        #expect(manager.itemMetadata(ocId: pending.ocId) == pending)
        #expect(try !manager.excludedFromSyncMarkerExists(ocId: pending.ocId))
        #expect(remote.item(remotePath: path, account: account.ncKitAccount)?.identifier == "replacement")
    }

    @Test(arguments: AbandonedUploadMutation.allCases)
    func activeModificationBlocksACompetingMutation(mutation: AbandonedUploadMutation) async throws {
        let current = try #require(manager.itemMetadata(ocId: file.identifier))
        let parent = NSFileProviderItemIdentifier(folder.identifier)
        let item = Item(metadata: current, parentItemIdentifier: parent, account: account, remoteInterface: remote, dbManager: manager)
        if mutation == .excludedDelete {
            try #require(manager.markItemAsExcludedFromSync(ocId: current.ocId))
        }

        try #require(manager.beginItemModification(ocId: current.ocId))
        defer { manager.endItemModification(ocId: current.ocId) }
        if mutation == .rename {
            let (moved, error) = await item.move(
                newFileName: "renamed.txt",
                newParentItemIdentifier: parent,
                newParentItemRemotePath: folder.remotePath,
                progress: Progress(),
                dbManager: manager
            )
            #expect(moved == nil)
            #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        } else {
            let error = await item.delete(dbManager: manager)
            #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        }
        #expect(remote.lastDeleteRemotePath == nil)
        #expect(remote.lastMoveRemotePathSource == nil)
        #expect(manager.itemMetadata(ocId: current.ocId) == current)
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

    ///
    /// A listing whose write fails is a listing the pass could not complete, like one the server refused.
    ///
    /// The pass reports nothing for that folder and moves its anchor on. Nothing is lost by that: the
    /// folder is read again on the next pass, where the comparison with the stored rows still finds the
    /// change, whatever date the anchor carries.
    ///
    @Test func workingSetAdvancesItsAnchorAndReportsTheChangeAfterRetry() async throws {
        folder.versionIdentifier = "folder-v2"
        file.versionIdentifier = "file-v2"
        try manager.setItemMetadataWriteFailureForTesting(true)
        let anchor = Enumerator.syncAnchor(at: anchorDate, storeIdentity: manager.storeIdentity)
        let failed = try MockChangeObserver(enumerator: makeEnumerator(.workingSet))

        try await failed.enumerateChanges(from: anchor)

        #expect(failed.error == nil)
        #expect(failed.changedItems.isEmpty)
        #expect(failed.deletedItemIdentifiers.isEmpty)
        let advanced = try #require(failed.finishes.last?.anchor)
        #expect(advanced.rawValue != anchor.rawValue)
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == "file-v1")

        try manager.setItemMetadataWriteFailureForTesting(false)
        let recovered = try MockChangeObserver(enumerator: makeEnumerator(.workingSet))
        try await recovered.enumerateChanges(from: advanced)

        #expect(recovered.error == nil)
        #expect(recovered.changedItems.contains { $0.itemIdentifier.rawValue == file.identifier })
        #expect(recovered.deletedItemIdentifiers.isEmpty)
        let recoveredAnchor = try #require(recovered.finishes.last?.anchor)
        #expect(recoveredAnchor.rawValue != anchor.rawValue)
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
        let attempt = try #require(try manager.beginContentUpload(ocId: original.ocId, destinationURL: original.remotePath(), baseVersion: Data(original.etag.utf8)))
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
            account: account,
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
        let body = Data("""
        <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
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
        </d:multistatus>
        """.utf8)
        MockHTTPURLProtocol.setResponse(for: configuredURL, statusCode: 207, body: body)
        MockHTTPURLProtocol.setResponse(for: parsedURL, statusCode: 207, body: body)
        defer {
            MockHTTPURLProtocol.removeResponse(for: configuredURL)
            MockHTTPURLProtocol.removeResponse(for: parsedURL)
        }

        let remote = Self.makeParsingRemote(for: account)
        let initialRead = await remote.enumerate(remotePath: configuredURL.absoluteString, depth: .target, account: account)
        try #require(initialRead.error == .success)
        let metadata = try #require(initialRead.files.first).toItemMetadata()
        try #require(metadata.urlBase == account.serverUrl)
        try #require(metadata.remotePath() == parsedURL.absoluteString)

        let manager = DatabaseTestSuites.makeManager(account: account)
        let result = await Enumerator.readServerUrl(
            metadata.remotePath(),
            account: account,
            sourceMetadata: metadata,
            remoteInterface: remote,
            dbManager: manager,
            depth: .target,
            log: FileProviderLogMock()
        )

        #expect(MockHTTPURLProtocol.requests(for: parsedURL).map(\.httpMethod) == ["PROPFIND"])
        #expect(result.error == nil)
        #expect(result.metadatas?.map(\.ocId) == [ocId])
    }

    @Test func workingSetListsTheFilesRootAtThePathProducedByTheDAVResponseParser() async throws {
        let fixture = try await Self.changedFilesRoot(webroot: "/instance//nextcloud")
        defer { fixture.servedURLs.forEach(MockHTTPURLProtocol.removeResponse) }
        let workingSet = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: fixture.account,
            remoteInterface: fixture.remote,
            dbManager: fixture.manager,
            log: FileProviderLogMock()
        )

        let pass = await workingSet.scanMaterialisedItemsForRemoteChanges()

        #expect(pass.failedListingCount == 0)
        #expect(MockHTTPURLProtocol.requests(for: fixture.folderURL).map(\.httpMethod) == ["PROPFIND"], "The root is listed and the changed folder below it is descended into.")
        #expect(pass.updated.first { $0.ocId == "file" }?.etag == "file-v2")
        #expect(!pass.updated.contains { $0.ocId == "top" })
        #expect(pass.deleted.isEmpty)
        for ocId in ["folder", "top", "file"] {
            #expect(fixture.manager.itemMetadata(ocId: ocId)?.deleted == false)
        }
        #expect(fixture.manager.itemMetadata(ocId: "folder")?.visitedDirectory == true)
        #expect(fixture.manager.itemMetadata(ocId: "top")?.downloaded == true)
    }

    @Test(arguments: ["/instance/nextcloud", "/instance//nextcloud"])
    func workingSetReportsAChangeBelowTheFilesRootBehindAWebroot(webroot: String) async throws {
        let fixture = try await Self.changedFilesRoot(webroot: webroot)
        defer { fixture.servedURLs.forEach(MockHTTPURLProtocol.removeResponse) }
        let workingSet = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: fixture.account,
            remoteInterface: fixture.remote,
            dbManager: fixture.manager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: workingSet)

        try await observer.enumerateChanges(from: Enumerator.syncAnchor(at: anchorDate, storeIdentity: fixture.manager.storeIdentity))

        #expect(observer.error == nil)
        let changedFile = try #require(observer.changedItems.first { $0.itemIdentifier.rawValue == "file" } as? Item)
        #expect(changedFile.metadata.etag == "file-v2")
        #expect(!observer.changedItems.contains { [Self.filesRootOcId, "top"].contains($0.itemIdentifier.rawValue) })
        #expect(observer.deletedItemIdentifiers.isEmpty)
    }

    @Test func workingSetSkipsAStaleURLThatWouldReturn404() async throws {
        let previousAccount = Account(
            user: account.username,
            id: account.id,
            serverUrl: "https://previous.example.com",
            password: account.password
        )
        try await expectWorkingSetToSkip404(at: previousAccount)
    }

    @Test func workingSetSkipsAStaleURLThatMatchesTheDAVResponseRoot() async throws {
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
        try await fixture.expectWorkingSetToSkip404(at: previousAccount)
    }

    @Test func workingSetListsTheRootForRowsStoredUnderTheDAVResponseRoot() async throws {
        let currentAccount = Account(
            user: account.username,
            id: account.id,
            serverUrl: account.serverUrl + "/instance//nextcloud",
            password: account.password
        )
        let fixture = Self(account: currentAccount)
        // The response parser collapses the repeated separator, so the rows are stored below a root the configured one does not prefix.
        let responseFilesUrl = currentAccount.davFilesUrl.replacingOccurrences(of: "/instance//nextcloud", with: "/instance/nextcloud")
        var storedFolder = try #require(fixture.manager.itemMetadata(ocId: fixture.folder.identifier))
        storedFolder.serverUrl = responseFilesUrl
        fixture.manager.addItemMetadata(storedFolder)
        var storedFile = try #require(fixture.manager.itemMetadata(ocId: fixture.file.identifier))
        storedFile.serverUrl = storedFolder.remotePath()
        fixture.manager.addItemMetadata(storedFile)
        fixture.remote.rootItem?.children = []
        let observer = try MockChangeObserver(enumerator: fixture.makeEnumerator(.workingSet))

        try await observer.enumerateChanges(from: Enumerator.syncAnchor(at: fixture.anchorDate, storeIdentity: fixture.manager.storeIdentity))

        #expect(fixture.remote.readOperationCount == 1, "A materialised row is stored, so the active account's root is listed.")
    }

    private func expectWorkingSetToSkip404(at previousAccount: Account) async throws {
        try storeFolderAndFile(at: previousAccount)
        let stalePath = previousAccount.davFilesUrl + "/" + folder.name
        let storedFolder = try #require(manager.itemMetadata(ocId: folder.identifier))
        try #require(storedFolder.urlBase == previousAccount.serverUrl)
        try #require(storedFolder.remotePath() == stalePath)
        remote.enumerateErrorBySuffix[stalePath] = NKError(statusCode: 404, fallbackDescription: "File not found")
        // Only the stale rows know the folder; the active account's root does not list it.
        remote.rootItem?.children = []
        let anchor = Enumerator.syncAnchor(at: anchorDate, storeIdentity: manager.storeIdentity)
        let observer = try MockChangeObserver(enumerator: makeEnumerator(.workingSet))

        try await observer.enumerateChanges(from: anchor)

        #expect(remote.readOperationCount == 0, "Nothing of the active account is materialised, so nothing is listed.")
        #expect(observer.changedItems.isEmpty)
        #expect(observer.deletedItemIdentifiers.isEmpty)
        #expect(observer.finishes.last?.anchor.rawValue != anchor.rawValue)
        #expect(manager.itemMetadata(ocId: folder.identifier)?.deleted == false)
        #expect(manager.itemMetadata(ocId: file.identifier)?.deleted == false)
    }

    @Test func containerSkipsAStaleURLThatWouldReturnAnEmpty207() async throws {
        let previousAccount = Account(
            user: account.username,
            id: account.id + "-previous",
            serverUrl: account.serverUrl,
            password: account.password
        )
        try storeFolderAndFile(at: previousAccount)
        // The mock serves the old collection without its cached child.
        remote.injectMock(previousAccount)
        remote.rootItem?.remotePath = previousAccount.davFilesUrl
        folder.remotePath = previousAccount.davFilesUrl + "/" + folder.name
        folder.userId = previousAccount.id
        folder.children = []
        remote.enumerateResponseStatusCode = 207
        let observer = try MockChangeObserver(enumerator: makeEnumerator(.init(folder.identifier)))

        await #expect(throws: NSFileProviderError(.cannotSynchronize)) {
            try await observer.enumerateChanges(from: Enumerator.syncAnchor(at: anchorDate, storeIdentity: manager.storeIdentity))
        }

        #expect(remote.readOperationCount == 0)
        #expect(observer.changedItems.isEmpty)
        #expect(observer.deletedItemIdentifiers.isEmpty)
        #expect(manager.itemMetadata(ocId: folder.identifier)?.deleted == false)
        #expect(manager.itemMetadata(ocId: file.identifier)?.deleted == false)
    }

    @Test func workingSetReportsA404UnderTheCurrentDAVBaseAsADeletion() async throws {
        remote.enumerateErrorBySuffix = ["/folder": NKError(statusCode: 404, fallbackDescription: "File not found")]
        remote.rootItem?.children = []
        let observer = try MockChangeObserver(enumerator: makeEnumerator(.workingSet))

        try await observer.enumerateChanges(from: Enumerator.syncAnchor(at: anchorDate, storeIdentity: manager.storeIdentity))

        #expect(remote.readOperationCount == 1, "The root listing alone shows the folder is gone.")
        #expect(Set(observer.deletedItemIdentifiers) == [.init(folder.identifier), .init(file.identifier)])
    }

    private func storeFolderAndFile(at previousAccount: Account) throws {
        var storedFolder = try #require(manager.itemMetadata(ocId: folder.identifier))
        storedFolder.apply(account: previousAccount)
        storedFolder.serverUrl = previousAccount.davFilesUrl
        manager.addItemMetadata(storedFolder)

        var storedFile = try #require(manager.itemMetadata(ocId: file.identifier))
        storedFile.apply(account: previousAccount)
        storedFile.serverUrl = storedFolder.remotePath()
        manager.addItemMetadata(storedFile)
    }

    enum PageIdentity: CaseIterable {
        case sameItem
        case replacement
        case replacementLockedByAnotherUser
        case unlockedReplacement
    }

    private func readPage(_ files: [NKFile], index: Int = 0) -> [SendableItemMetadata]? {
        let page = Enumerator.handlePagedReadResults(files: files, pageIndex: index, dbManager: manager, log: FileProviderLogMock())
        #expect(page.error == nil)
        return page.metadatas
    }

    @Test(arguments: PageIdentity.allCases, [(false, false), (false, true), (true, false), (true, true)])
    func pagedLockOwnership(identity: PageIdentity, pageCase: (directory: Bool, sameETag: Bool)) throws {
        let (directory, sameETag) = pageCase
        let replaced = identity != .sameItem
        let item = directory ? folder : file
        item.permissions = directory ? "GCK" : "GW"
        item.locked = identity != .unlockedReplacement
        item.serverLock = item.locked ? makeLock(token: "files_lock/other-client") : nil
        var listed = item.toNKFile()
        var original = listed.toItemMetadata()
        original.downloaded = true
        original.keepDownloaded = true
        original.lockToken = "files_lock/previous-token"
        original.fileProviderContentVersion = "before-lock"
        try manager.insertForTesting(original)

        if replaced {
            listed.ocId = "replacement"
            listed.fileId = listed.ocId
        }
        listed.etag = sameETag ? original.etag : "new-etag"
        if identity == .replacementLockedByAnotherUser {
            listed.lockOwner = "another-user"
        }
        let page = readPage([listed], index: directory ? 0 : 1)
        let stored = try #require(manager.itemMetadata(ocId: listed.ocId))
        #expect(page == (directory ? [] : [stored]))
        #expect(manager.itemMetadata(ocId: original.ocId)?.deleted == replaced)
        #expect(stored.fileId == listed.fileId)
        #expect(stored.etag == listed.etag)
        #expect(stored.keepDownloaded)
        #expect(stored.downloaded == !replaced)
        #expect(stored.visitedDirectory == directory)
        #expect(stored.fileProviderContentVersion == (!replaced && sameETag ? original.fileProviderContentVersion : nil))
        #expect(stored.lock == item.locked)
        #expect(stored.lockOwner == listed.lockOwner)
        #expect(stored.lockOwnerType == listed.lockOwnerType)
        #expect(stored.lockToken == (replaced ? nil : original.lockToken))

        let providerItem = makeItem(stored, in: manager)
        let writable = !replaced || !listed.lock
        #expect(providerItem.capabilities.contains(.allowsWriting) == writable)
        #expect(providerItem.fileSystemFlags.contains(.userWritable) == writable)
    }

    private func makeItem(_ metadata: SendableItemMetadata, in database: FilesDatabaseManager) -> Item {
        Item(
            metadata: metadata,
            parentItemIdentifier: metadata.directory ? .rootContainer : .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: database
        )
    }

    private func createLockFile(in database: FilesDatabaseManager, using client: RemoteInterface? = nil, name: String? = nil) async -> Error? {
        let marker = SendableItemMetadata(ocId: "lock", fileName: name ?? ".~lock.\(file.name)#", account: account)
        let (_, error) = await Item.create(
            basedOn: makeItem(marker, in: database),
            contents: nil,
            account: account,
            remoteInterface: client ?? remote,
            progress: Progress(),
            dbManager: database,
            log: FileProviderLogMock()
        )
        return error
    }

    private var replacement: SendableItemMetadata? {
        manager.itemMetadata(ocId: file.identifier)
    }

    private func makeLock(type: NKLockType = .token, token: String? = "files_lock/new-token") -> NKLock {
        NKLock(
            owner: account.id,
            ownerEditor: "",
            ownerType: type,
            ownerDisplayName: account.username,
            time: nil,
            timeOut: nil,
            token: type == .user ? nil : token,
            etag: "after-lock"
        )
    }

    private func lockReplacement(type: NKLockType = .token, status: Status = .normal, succeeds: Bool = true) async throws {
        var old = try #require(manager.itemMetadata(ocId: file.identifier))
        old.keepDownloaded = true
        old.downloaded = true
        old.status = status.rawValue
        try manager.insertForTesting(old)
        file.identifier = "replacement"
        remote.lockUnlockResult = makeLock(type: type)
        let error = await createLockFile(in: manager)
        #expect((error == nil) == succeeds)
        #expect(remote.lockRequestCount == 1)
        #expect(manager.itemMetadata(ocId: old.ocId)?.lockToken == nil)
        #expect(replacement?.lockToken == (succeeds ? remote.lockUnlockResult?.token : nil))
    }

    @Test(arguments: [NKLockType.token, .user])
    func pagedReadAfterLockingReplacement(type: NKLockType) async throws {
        remote.enumerateCallHandler = { [file] path, depth, _, _, body, _, options, _ in
            #expect(file.locked)
            #expect(path == file.remotePath)
            #expect(depth == .target)
            #expect(options.customHeader?["Cache-Control"] == "no-cache")
            #expect(body == nil)
            #expect(options.createProperties == nil)
            #expect(!options.removeProperties.contains(.lockToken))
        }
        try await lockReplacement(type: type)
        let stored = try #require(replacement)
        #expect(stored.lock)
        #expect(stored.lockOwner == account.id)
        #expect(stored.lockOwnerType == type.rawValue)
        let listed = try #require(readPage([folder.toNKFile(), file.toNKFile()])?.first)
        for metadata in [stored, listed] {
            #expect(metadata.ocId == file.identifier)
            #expect(metadata.lockToken == (type == .token ? "files_lock/new-token" : nil))
            #expect(metadata.keepDownloaded)
            #expect(!metadata.downloaded)
            #expect(metadata.fileProviderContentVersion == nil)
        }
        if type == .token {
            #expect(makeItem(listed, in: manager).capabilities.contains(.allowsWriting))
        }
    }

    @Test(arguments: [NKProperties.id, .lock, .lockowner, .lockownertype, .lockToken, .getetag].map { property in
        (NKLockType.token, Set([property]), "files_lock/new-token" as String?, "after-lock")
    } + [
        (.user, [.lockownertype], nil, "after-lock"),
        (.token, [], nil, "after-lock"),
        (.token, [], "files_lock/other-client", "after-lock"),
        (.token, [], "files_lock/new-token", "new-content")
    ])
    func lockVerificationRejectsUnconfirmedOrChangedState(
        type: NKLockType,
        unconfirmed: Set<NKProperties>,
        token: String?,
        etag: String
    ) async throws {
        let listedLock = makeLock(type: type, token: token)
        file.unconfirmedLockProperties = unconfirmed
        remote.enumerateCallHandler = { [file] _, _, _, _, _, _, _, _ in
            file.serverLock = listedLock
            file.versionIdentifier = etag
        }
        try await lockReplacement(type: type, succeeds: false)
        #expect(replacement == nil)
        #expect(remote.unlockTokens == (type == .token ? ["<opaquelocktoken:files_lock/new-token>"] : []))
    }

    @Test(arguments: [("/instance/nextcloud", false), ("/instance/./nextcloud", false), ("/instance/nextcloud", true)])
    func lockVerificationRequiresOneMatchingDAVResponse(webroot: String, duplicate: Bool) async throws {
        let host = "\(UUID().uuidString.lowercased()).example.invalid"
        let base = "https://" + host + webroot
        let account = Account(user: "login", id: "user", serverUrl: base, password: "test")
        let fixture = EnumeratorPersistenceTests(account: account)
        _ = await fixture.remote.currentCapabilities(account: account)
        let properties = """
        <nc:lock>1</nc:lock><nc:lock-owner>user</nc:lock-owner>
        <nc:lock-owner-type>2</nc:lock-owner-type>
        <nc:lock-owner-displayname>User</nc:lock-owner-displayname>
        <nc:lock-time>1700000000</nc:lock-time><nc:lock-timeout>0</nc:lock-timeout>
        <nc:lock-token>files_lock/new-token</nc:lock-token>
        """
        let document = (href: "/instance/nextcloud/remote.php/dav/files/user/folder/file.txt", ocId: "replacement", etag: "after-lock", directory: false)
        let lock = """
        <d:prop xmlns:d="DAV:" xmlns:nc="http://nextcloud.org/ns">
            <d:getetag>"\(document.etag)"</d:getetag>\(properties)
        </d:prop>
        """
        let listing = Self.multistatus(duplicate ? [document, document] : [document], extraProperties: properties)
        let url = try #require(URL(string: fixture.file.remotePath))
        let methods = OSAllocatedUnfairLock(initialState: [String?]())
        MockHTTPURLProtocol.setHandlers(
            forHost: host,
            start: { http in
                #expect(http.request.url == url)
                methods.withLock { $0.append(http.request.httpMethod) }
                switch http.request.httpMethod {
                    case "LOCK": http.respond(status: 200, body: Data(lock.utf8))
                    case "PROPFIND": http.respond(status: 207, body: listing)
                    case "UNLOCK":
                        #expect(http.request.value(forHTTPHeaderField: "Lock-Token") == "<opaquelocktoken:files_lock/new-token>")
                        #expect(http.request.value(forHTTPHeaderField: "X-User-Lock") == nil)
                        #expect(http.request.value(forHTTPHeaderField: "X-User-Lock-Type") == nil)
                        http.respond(status: 204)
                    default: http.respond(status: 405)
                }
            },
            stop: { _ in }
        )
        defer { MockHTTPURLProtocol.removeHandlers(forHost: host) }

        let error = await fixture.createLockFile(in: fixture.manager, using: Self.makeParsingRemote(for: account))
        #expect(methods.withLock { $0 } == (duplicate ? ["LOCK", "PROPFIND", "UNLOCK"] : ["LOCK", "PROPFIND"]))
        let stored = fixture.manager.itemMetadata(ocId: "replacement")
        #expect((error != nil) == duplicate)
        #expect((stored == nil) == duplicate)
        #expect(fixture.manager.itemMetadata(ocId: "file")?.deleted == !duplicate)
        if !duplicate {
            #expect(stored?.remotePath() == fixture.file.remotePath)
            #expect(stored?.lockToken == "files_lock/new-token")
        }
    }

    @Test func lockVerificationDiscardsResultAfterLockFileDeletion() async throws {
        remote.enumerateCallHandler = { [manager] _, _, _, _, _, _, _, _ in
            #expect(manager.deleteItemMetadata(ocId: "lock"))
        }
        try await lockReplacement(succeeds: false)
        #expect(manager.itemMetadata(ocId: "lock")?.deleted == true)
        #expect(manager.itemMetadata(ocId: "file")?.deleted == false)
        #expect(replacement == nil)
    }

    private func failedLockVerification(readError: NKError? = nil, reopen: Bool = false) async throws -> FilesDatabaseManager {
        remote.enumerateErrorBySuffix[file.remotePath] = readError
        try await lockReplacement(succeeds: false)
        remote.enumerateCallHandler = nil
        remote.enumerateErrorBySuffix = [:]
        #expect(replacement == nil)

        let database = try reopen ? reopenDatabase() : manager
        let marker = try #require(database.itemMetadata(ocId: "lock"))
        #expect(marker.lockOwnerType == nil)
        #expect(marker.lockToken == nil)
        #expect(marker.etag.isEmpty)
        return database
    }

    @Test(arguments: [false, true])
    func lockVerificationTimeoutPreservesErrorAfterRollback(unlockFails: Bool) async {
        remote.lockUnlockResult = makeLock()
        remote.enumerateErrorBySuffix[file.remotePath] = NKError(errorCode: NSURLErrorTimedOut, errorDescription: "Timeout")
        if unlockFails {
            remote.enumerateCallHandler = { [weak remote] _, _, _, _, _, _, _, _ in
                remote?.lockUnlockError = NKError(statusCode: 403, fallbackDescription: "Unlock failed")
            }
        }

        let error = await createLockFile(in: manager)
        #expect((error as? NSFileProviderError)?.code == .serverUnreachable)
        #expect(remote.readOperationCount == 2)
        #expect(remote.unlockTokens == ["<opaquelocktoken:files_lock/new-token>"])
        #expect(file.locked == unlockFails)
        #expect(manager.itemMetadata(ocId: file.identifier)?.lockToken == nil)
    }

    @Test func lockVerificationRollbackLeavesReplacementLocked() async throws {
        let otherLock = makeLock(token: "files_lock/other-client")
        remote.lockUnlockResult = makeLock()
        remote.enumerateCallHandler = { [file] _, _, _, _, _, _, _, _ in
            file.identifier = "different-file"
            file.serverLock = otherLock
        }

        let error = await createLockFile(in: manager)
        #expect((error as? NSFileProviderError)?.code == .cannotSynchronize)
        let marker = try #require(manager.itemMetadata(ocId: "lock"))
        #expect(await makeItem(marker, in: manager).delete(dbManager: manager) == nil)
        #expect(remote.unlockTokens == ["<opaquelocktoken:files_lock/new-token>"])
        #expect(file.serverLock == otherLock)
        #expect(file.locked)
        #expect(replacement == nil)
    }

    @Test func lockVerificationKeepsAutoCADLockWhileSiblingExists() async throws {
        file.name = "drawing.dwg"
        file.remotePath = folder.remotePath + "/" + file.name
        var sibling = SendableItemMetadata(ocId: "sibling", fileName: "drawing.dwl", account: account)
        sibling.serverUrl = folder.remotePath
        sibling.isLockFileOfLocalOrigin = true
        try manager.insertForTesting(sibling)
        remote.lockUnlockResult = makeLock()
        remote.enumerateErrorBySuffix[file.remotePath] = .urlError

        #expect(await createLockFile(in: manager, name: "drawing.dwl2") != nil)
        #expect(remote.lockRequestCount == 1)
        #expect(remote.unlockTokens.isEmpty)
        #expect(file.locked)
        #expect(await makeItem(sibling, in: manager).delete(dbManager: manager) == nil)
        #expect(!file.locked)
    }

    @Test func lockVerificationRetriesTimeoutWithoutRelocking() async throws {
        let timeout = NKError(errorCode: NSURLErrorTimedOut, errorDescription: "Timeout")
        remote.enumerateCallHandler = { [weak remote] path, _, _, _, _, _, _, _ in
            guard let remote else { return }
            remote.enumerateErrorBySuffix[path] = remote.readOperationCount == 1 ? timeout : nil
        }
        try await lockReplacement()
        #expect(remote.readOperationCount == 2)
        #expect(remote.unlockTokens.isEmpty)
    }

    private func expectReacquisition(in database: FilesDatabaseManager, afterReads reads: Int) async {
        #expect(remote.readOperationCount == reads)
        remote.lockUnlockResult = makeLock(token: "files_lock/reacquired")
        #expect(await createLockFile(in: database) == nil)
        #expect(remote.lockRequestCount == 2)
        #expect(remote.readOperationCount == reads + 1)
        #expect(database.itemMetadata(ocId: "file")?.lockToken == nil)
        #expect(database.itemMetadata(ocId: file.identifier)?.lockToken == "files_lock/reacquired")
    }

    @Test(arguments: [false, true])
    func lockVerificationStartsFreshAfterTwoTimeouts(reopen: Bool) async throws {
        let timeout = NKError(errorCode: NSURLErrorTimedOut, errorDescription: "Timeout")
        let database = try await failedLockVerification(readError: timeout, reopen: reopen)
        await expectReacquisition(in: database, afterReads: 2)
    }

    @Test func lockVerificationRejectsAnUnlockedDocumentAndAllowsReacquisition() async throws {
        remote.enumerateCallHandler = { [file] _, _, _, _, _, _, _, _ in
            #expect(file.locked)
            file.locked = false
            file.serverLock = nil
        }
        let database = try await failedLockVerification()
        await expectReacquisition(in: database, afterReads: 1)
    }

    @Test func lockVerificationRetryStopsWhenAnotherClientHoldsTheLock() async throws {
        let database = try await failedLockVerification(readError: .urlError)
        #expect(remote.readOperationCount == 1)

        file.serverLock = makeLock(token: "files_lock/other-client")
        remote.lockUnlockError = NKError(statusCode: 423, fallbackDescription: "Locked")
        #expect(await createLockFile(in: database) != nil)
        #expect(remote.lockRequestCount == 2)
        #expect(remote.readOperationCount == 1)
        #expect(database.itemMetadata(ocId: "file")?.lockToken == nil)
        #expect(replacement == nil)
        #expect(file.serverLock?.token == "files_lock/other-client")
    }

    @Test(arguments: [true, false])
    func lockVerificationAcceptsConcurrentListingOnlyForSameLock(sameOwner: Bool) async throws {
        let owner = sameOwner ? account.id : "another-user"
        remote.enumerateCallHandler = { _, _, _, _, _, _, _, _ in
            var listed = file.toNKFile()
            listed.lockOwner = owner
            _ = readPage([folder.toNKFile(), listed])
        }
        defer { remote.enumerateCallHandler = nil }
        try await lockReplacement(succeeds: sameOwner)
        #expect(replacement?.lockOwner == owner)
        #expect(replacement?.fileProviderContentVersion == nil)
    }

    @Test func lockVerificationDoesNotOverwriteNewerListing() async throws {
        remote.enumerateCallHandler = { [file, manager] _, _, _, _, _, _, _, _ in
            var newer = file.toNKFile().toItemMetadata()
            newer.ocId = "newer-id"
            newer.fileId = newer.ocId
            manager.addItemMetadata(newer)
        }
        try await lockReplacement(succeeds: false)
        let newer = try #require(manager.itemMetadata(ocId: "newer-id"))
        #expect(!newer.deleted)
        #expect(newer.lockToken == nil)
        #expect(replacement == nil)
    }

    @Test func lockVerificationDoesNotDisplaceAnUpload() async throws {
        try await lockReplacement(status: .uploading, succeeds: false)
        let pending = try #require(manager.itemMetadata(ocId: "file"))
        #expect(!pending.deleted)
        #expect(pending.status == Status.uploading.rawValue)
        #expect(replacement == nil)
    }

    @Test func pagedTargetWriteFailureStopsBeforePersistingChildren() throws {
        folder.versionIdentifier = "folder-v2"
        file.versionIdentifier = "file-v2"
        try manager.setItemMetadataWriteFailureForTesting(true, ocId: folder.identifier)

        let result = Enumerator.handlePagedReadResults(
            files: [folder.toNKFile(), file.toNKFile()],
            pageIndex: 0,
            dbManager: manager,
            log: FileProviderLogMock()
        )

        #expect(result.error == .metadataDatabaseWriteFailed)
        #expect(result.metadatas == nil)
        #expect(manager.itemMetadata(ocId: folder.identifier)?.etag == "folder-v1")
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == "file-v1")
    }

    @Test(arguments: [0, 1])
    func pagedChildWriteFailureRollsBackTheWholePageAndAllowsRetry(pageIndex: Int) throws {
        var storedFolder = folder.toNKFile().toItemMetadata()
        storedFolder.visitedDirectory = pageIndex > 0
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
        let files = (pageIndex == 0 ? [folder.toNKFile()] : []) + [file.toNKFile(), newFile, failingFile]
        try manager.setItemMetadataWriteFailureForTesting(true, ocId: failingFile.ocId)

        let failed = Enumerator.handlePagedReadResults(
            files: files,
            pageIndex: pageIndex,
            dbManager: manager,
            log: FileProviderLogMock()
        )

        #expect(failed.error == .metadataDatabaseWriteFailed)
        #expect(failed.metadatas == nil)
        #expect(manager.itemMetadata(ocId: newFile.ocId) == nil)
        #expect(manager.itemMetadata(ocId: oldFile.ocId)?.deleted == false)
        #expect(manager.itemMetadata(ocId: failingFile.ocId) == nil)
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == "file-v1")
        #expect(manager.itemMetadata(ocId: file.identifier)?.keepDownloaded == true)
        #expect(manager.itemMetadata(ocId: file.identifier)?.downloaded == true)
        #expect(manager.itemMetadata(ocId: folder.identifier)?.etag == "folder-v1")
        #expect(manager.itemMetadata(ocId: folder.identifier)?.visitedDirectory == storedFolder.visitedDirectory)

        try manager.setItemMetadataWriteFailureForTesting(false)
        let recovered = Enumerator.handlePagedReadResults(
            files: files,
            pageIndex: pageIndex,
            dbManager: manager,
            log: FileProviderLogMock()
        )

        #expect(recovered.error == nil)
        #expect(recovered.metadatas?.map(\.ocId) == [file.identifier, newFile.ocId, failingFile.ocId])
        let reported = try #require(recovered.metadatas?.first { $0.ocId == file.identifier })
        #expect(reported.etag == "file-v2")
        #expect(reported.keepDownloaded)
        #expect(reported.downloaded)
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == reported.etag)
        #expect(manager.itemMetadata(ocId: file.identifier)?.keepDownloaded == reported.keepDownloaded)
        #expect(manager.itemMetadata(ocId: file.identifier)?.downloaded == reported.downloaded)
        #expect(manager.itemMetadata(ocId: newFile.ocId)?.keepDownloaded == true)
        #expect(manager.itemMetadata(ocId: newFile.ocId)?.downloaded == false)
        #expect(manager.itemMetadata(ocId: oldFile.ocId)?.deleted == true)
        #expect(manager.itemMetadata(ocId: failingFile.ocId)?.keepDownloaded == true)
        #expect(manager.itemMetadata(ocId: folder.identifier)?.etag == (pageIndex == 0 ? "folder-v2" : "folder-v1"))
        #expect(manager.itemMetadata(ocId: folder.identifier)?.visitedDirectory == true)
    }

    @Test func pagedRemoteReadPropagatesPersistenceFailure() async throws {
        file.versionIdentifier = "file-v2"
        try manager.setItemMetadataWriteFailureForTesting(true, ocId: file.identifier)

        let result = await Enumerator.readServerUrl(
            folder.remotePath,
            pageSettings: (page: nil, index: 0, size: 100),
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            depth: .targetAndDirectChildren,
            log: FileProviderLogMock()
        )

        #expect(remote.readOperationCount == 1)
        #expect(result.error == .metadataDatabaseWriteFailed)
        #expect(result.error?.fileProviderError?.code == .cannotSynchronize)
        #expect(result.metadatas == nil)
        #expect(result.changes == nil)
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == "file-v1")
    }

    @Test func failedPageDoesNotHideLockChangesFromTheWorkingSet() async throws {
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
            #expect(options.paginate)
            #expect(options.paginateOffset == 0)
            #expect(options.paginateCount == pageSize)
            #expect(options.paginateToken == nil)
        }
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(folder.identifier),
            account: account,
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
        // Change enumeration must still discover the lock before the failed item page is retried.
        let workingSet = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: account,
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
        #expect(Set(recovered.items.map(\.itemIdentifier)) == Set([file, laterFile].map { NSFileProviderItemIdentifier($0.identifier) }))
        let reportedFile = try #require(recovered.items.first { $0.itemIdentifier.rawValue == file.identifier } as? Item)
        #expect(reportedFile.metadata.lock)
        #expect(!reportedFile.capabilities.contains(.allowsWriting))
        #expect(recovered.page == nil)
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == "file-v1")
    }

    @Test(arguments: [Status.inUpload, .uploading, .uploadError].map(\.rawValue))
    func workingSetAndTargetReadsKeepPendingUpload(status: Int) async throws {
        manager.setMaterializationStates([(ocId: folder.identifier, downloaded: nil, visitedDirectory: false)])
        var pending = try #require(manager.itemMetadata(ocId: file.identifier))
        pending.status = status
        pending.uploaded = false
        pending.downloaded = true
        pending.chunkUploadId = "pending-chunks"
        pending.sessionError = status == Status.uploadError.rawValue ? "upload failed" : nil
        manager.addItemMetadata(pending)
        file.versionIdentifier = "file-v2"
        var listedPaths: [String] = []
        remote.enumerateCallHandler = { path, depth, _, _, _, _, _, _ in
            #expect(depth == .targetAndDirectChildren)
            listedPaths.append(path)
        }

        let observer = try MockChangeObserver(enumerator: makeEnumerator(.workingSet))
        let anchor = Enumerator.syncAnchor(at: anchorDate, storeIdentity: manager.storeIdentity)
        try await observer.enumerateChanges(from: anchor)

        #expect(listedPaths == [account.davFilesUrl, folder.remotePath])
        #expect(manager.itemMetadata(ocId: file.identifier) == pending)
        #expect(observer.changedItems.isEmpty)
        #expect(observer.deletedItemIdentifiers.isEmpty)

        remote.enumerateCallHandler = nil
        let target = await readFile()
        #expect(target.error == nil)
        #expect(target.metadatas == [pending])
        #expect(target.changes?.isEmpty == true)
        #expect(manager.itemMetadata(ocId: file.identifier) == pending)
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
            account: account,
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

    @Test func failedFileCacheWriteReturnsReconciledMetadata() async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        _ = try manager.set(keepDownloaded: true, for: original)
        file.versionIdentifier = "file-v2"
        try manager.setItemMetadataWriteFailureForTesting(true)

        let result = await Enumerator.readServerUrl(
            file.remotePath,
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            depth: .target,
            log: FileProviderLogMock()
        )

        #expect(result.error == nil)
        let metadata = try #require(result.metadatas?.first)
        #expect(metadata.etag == "file-v2")
        #expect(metadata.keepDownloaded)
        #expect(result.changes?.updated == [metadata])
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == original.etag)
    }

    @Test(arguments: [Status.inUpload, .uploading, .uploadError].map(\.rawValue))
    func folderReadKeepsPendingChildUpload(status: Int) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        var pending = try #require(try manager.beginContentUpload(ocId: original.ocId, destinationURL: original.remotePath(), baseVersion: Data(original.etag.utf8)))
        pending.status = status
        pending.chunkUploadId = "pending-chunks"
        pending.fileProviderContentVersion = "pending-version"
        manager.addItemMetadata(pending)

        file.versionIdentifier = "file-v2"
        let result = await readFolder()

        #expect(result.error == nil)
        #expect(manager.itemMetadata(ocId: file.identifier) == pending)
        #expect(result.changes?.isEmpty == true)
        let listing = try #require(result.metadatas)
        let listedDirectory = try #require(listing.first)
        var listedFile = try #require(listing.first { $0.ocId == file.identifier })
        #expect(listedFile.etag == "file-v2")
        listedFile.apply(fileName: "listed.txt")
        listedFile.e2eEncrypted = true
        let handedOver = Enumerator.storedRows(for: [listedDirectory, listedFile], dbManager: manager)
        let child = try #require(handedOver.first { $0.ocId == file.identifier })
        #expect(child.fileName == listedFile.fileName)
        #expect(child.e2eEncrypted)
        #expect(child.etag == pending.etag)
        #expect(child.fileProviderContentVersion == pending.fileProviderContentVersion)
        #expect(child.chunkUploadId == pending.chunkUploadId)
        #expect(child.session == pending.session)
        #expect(child.status == pending.status)
    }

    @Test(arguments: ReadKind.allCases)
    func olderReadCannotReplaceCompletedUpload(kind: ReadKind) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let pending = try #require(try manager.beginContentUpload(ocId: original.ocId, destinationURL: original.remotePath(), baseVersion: Data(original.etag.utf8)))
        let manager = manager
        remote.enumerateHandler = {
            // The in-flight read still returns file-v1 after the upload completes locally.
            let completed = manager.recordSuccessfulUpload(
                pending,
                uploadedOcId: pending.ocId,
                etag: "uploaded-etag",
                modificationDate: pending.date,
                size: pending.size
            )
            #expect(completed?.etag == "uploaded-etag")
        }

        if kind == .folderMissingChild {
            folder.children.removeAll()
        }
        let stale = await read(kind)

        #expect(stale.changes == nil)
        if kind == .folderPage {
            #expect(stale.error == nil)
            #expect(stale.metadatas?.first { $0.ocId == file.identifier }?.etag == "uploaded-etag")
        } else {
            #expect(stale.error == .staleRemoteRead)
            #expect(stale.metadatas == nil)
        }
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == "uploaded-etag")

        remote.enumerateHandler = nil
        if kind == .folderMissingChild {
            folder.children = [file]
        }
        file.versionIdentifier = "server-v3"
        let fresh = await read(kind)

        #expect(fresh.error == nil)
        #expect(fresh.metadatas?.first { $0.ocId == file.identifier }?.etag == "server-v3")
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == "server-v3")
    }

    @Test(arguments: [false, true], [false, true])
    func reconcilingARejectedEditKeepsMutationsAndFetchesBoundToItsIdentity(replaced: Bool, fetchContents: Bool) async throws {
        remote.rootTrashItem = MockRemoteItem.rootTrashItem(account: account)
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        remote.uploadError = NKError(statusCode: 412, fallbackDescription: "Precondition failed")
        let (_, error) = try await uploadEdit(
            metadata: original,
            contents: Data("Pending local edit".utf8),
            modifiedAt: Date()
        )
        #expect(error != nil)

        let listing = await readFolder()
        #expect(listing.error == nil)
        let rejected = try #require(manager.itemMetadata(ocId: original.ocId))
        try #require(rejected.status == Status.uploadError.rawValue)
        try #require(rejected.uploaded)
        try #require(rejected.uploadRecovery == nil)

        let occupant: MockRemoteItem
        if replaced {
            folder.removeChild(file)
            occupant = Self.makeConflictCopyOccupant(metadata: original, contents: Data("Replacement".utf8), account: account)
            occupant.versionIdentifier = "unrelated-server-version"
            folder.addChild(occupant)
        } else {
            occupant = file
        }
        let item = Item(
            metadata: rejected,
            parentItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager
        )
        if fetchContents {
            let (url, fetched, fetchError) = await item.fetchContents(dbManager: manager)
            defer {
                if let url {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            if replaced {
                #expect(url == nil)
                #expect(fetched == nil)
                #expect(fetchError != nil)
                #expect(remote.downloadOperationCount == 0)
            } else {
                #expect(url != nil)
                #expect(fetched?.itemIdentifier.rawValue == original.ocId)
                #expect(fetchError == nil)
                #expect(remote.lastDownloadIfMatchHeader == "\"\(rejected.etag)\"")
            }
            #expect(manager.itemMetadata(ocId: original.ocId) == rejected)
        } else {
            let deletionError = await item.delete(dbManager: manager)
            if replaced {
                #expect(deletionError != nil)
                #expect(remote.lastDeleteRemotePath == nil)
                #expect(folder.children.contains { $0.identifier == occupant.identifier })
                #expect(manager.itemMetadata(ocId: original.ocId) == rejected)
            } else {
                #expect(deletionError == nil)
                #expect(remote.lastDeleteIfMatchHeader == "\"\(rejected.etag)\"")
                #expect(manager.itemMetadata(ocId: original.ocId)?.deleted == true)
            }
        }
    }

    @Test(arguments: [false, true], [nil, "W/\"later-server-version\"", "\"later-server-version-gzip\""] as [String?])
    func aMaterializedRejectedEditFetchesOnlyItsConfirmedServerCopy(fetchParent: Bool, responseETag: String?) async throws {
        var original = try #require(manager.itemMetadata(ocId: file.identifier))
        original.downloaded = true
        manager.addItemMetadata(original)

        let serverContents = Data("Server edit".utf8)
        file.data = serverContents
        file.versionIdentifier = "later-server-version"
        remote.enforceUploadIfMatch = true
        let (_, editError) = try await uploadEdit(
            metadata: original,
            contents: Data("Local edit".utf8),
            modifiedAt: Date()
        )
        #expect((editError as? CocoaError)?.code == .fileWriteUnknown)
        #expect(remote.lastUploadIfMatchHeader == "\"\(original.etag)\"")

        let listing = await readFolder()
        try #require(listing.error == nil)
        let rejected = try #require(manager.itemMetadata(ocId: original.ocId))
        try #require(rejected.status == Status.uploadError.rawValue)
        try #require(rejected.downloaded && rejected.uploaded && rejected.etag == file.versionIdentifier)

        var requested = rejected
        if fetchParent {
            requested = try #require(manager.itemMetadata(ocId: folder.identifier))
            // The test runtime does not load the system UTI hierarchy.
            requested.contentType = UTType.directory.identifier
            manager.addItemMetadata(requested)
        }
        let item = Item(
            metadata: requested,
            parentItemIdentifier: fetchParent ? .rootContainer : .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager
        )
        // Web servers that compress the answer weaken its ETag or append the encoding to it.
        remote.conditionalDownloadETag = responseETag
        let (url, fetched, error) = await item.fetchContents(dbManager: manager)
        #expect(error == nil)
        #expect(fetched?.itemIdentifier == item.itemIdentifier)
        let fetchedURL = try #require(url)
        defer { try? FileManager.default.removeItem(at: fetchedURL) }
        let fileURL = fetchParent ? fetchedURL.appendingPathComponent(file.name) : fetchedURL
        #expect(try Data(contentsOf: fileURL) == serverContents)
        #expect(remote.lastDownloadIfMatchHeader == "\"\(rejected.etag)\"")
        #expect(manager.itemMetadata(ocId: rejected.ocId) == rejected)

        if !fetchParent {
            file.identifier = "replacement"
            let (replacementURL, replacement, replacementError) = await item.fetchContents(dbManager: manager)
            #expect(replacementURL == nil)
            #expect(replacement == nil)
            #expect((replacementError as? NSFileProviderError)?.code == .cannotSynchronize)
            #expect(remote.downloadOperationCount == 1)
            #expect(manager.itemMetadata(ocId: rejected.ocId) == rejected)
        }
    }

    @Test(arguments: [false, true])
    func aReconciledUploadRejectionDoesNotBlockAReplacement(paged: Bool) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        remote.uploadError = NKError(statusCode: 412, fallbackDescription: "Precondition failed")
        let (reported, error) = try await uploadEdit(
            metadata: original,
            contents: Data("Pending local edit".utf8),
            modifiedAt: Date()
        )
        #expect(reported == nil)
        #expect(error != nil)
        let waiting = try #require(manager.itemMetadata(ocId: original.ocId))
        #expect(waiting.status == Status.uploadAwaitingReconciliation.rawValue)
        #expect(waiting.hasPendingUpload)

        let first = await readFolder()
        #expect(first.error == nil)
        let rejected = try #require(manager.itemMetadata(ocId: original.ocId))
        #expect(rejected.status == Status.uploadError.rawValue)
        #expect(rejected.uploaded)
        #expect(!rejected.hasPendingUpload)

        remote.pagination = paged
        file.versionIdentifier = "refreshed-server-version"
        let interveningRead = await Enumerator.readServerUrl(
            paged ? folder.remotePath : original.remotePath(),
            pageSettings: paged ? (page: nil, index: 0, size: 2) : nil,
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            depth: paged ? .targetAndDirectChildren : .target,
            log: FileProviderLogMock()
        )
        #expect(interveningRead.error == nil)
        let interveningRow = try #require(manager.itemMetadata(ocId: original.ocId))
        #expect(interveningRow.etag == file.versionIdentifier)
        #expect(interveningRow.status == Status.uploadError.rawValue)
        #expect(interveningRow.sessionError == rejected.sessionError)

        let replacement = Self.makeConflictCopyOccupant(metadata: original, contents: Data("Replacement".utf8), account: account)
        if paged {
            file.move(to: folder, renamingTo: "moved.txt")
        } else {
            folder.removeChild(file)
        }
        replacement.parent = folder
        folder.children.insert(replacement, at: 0)

        let directRead = await Enumerator.readServerUrl(
            original.remotePath(),
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            depth: .target,
            log: FileProviderLogMock()
        )
        #expect(directRead.error == .staleRemoteRead)
        #expect(manager.itemMetadata(ocId: replacement.identifier) == nil)

        if paged {
            for pageIndex in 0 ... 1 {
                let page = await Enumerator.readServerUrl(
                    folder.remotePath,
                    pageSettings: (page: nil, index: pageIndex, size: 2),
                    account: account,
                    remoteInterface: remote,
                    dbManager: manager,
                    log: FileProviderLogMock()
                )
                #expect(page.error == nil)
                #expect(page.changes?.hasDeferredRemoteChanges == true)
                #expect(page.metadatas?.map(\.ocId) == (pageIndex == 0 ? [original.ocId] : []))
            }
            #expect(manager.itemMetadata(ocId: replacement.identifier) == nil)
        }

        let second = await readFolder()
        #expect(second.error == nil)
        let copy = try #require(manager.itemMetadata(ocId: original.ocId))
        #expect(copy.isPendingConflictCopy)
        #expect(copy.hasPendingUpload)
        #expect(manager.itemMetadata(ocId: replacement.identifier)?.fileName == original.fileName)
    }

    @Test func folderReadRefreshesServerCopyAfterUploadConflict() async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let pending = try #require(try manager.beginContentUpload(ocId: original.ocId, destinationURL: original.remotePath(), baseVersion: Data(original.etag.utf8)))
        manager.recordUploadFailure(
            pending,
            errorDescription: "Precondition Failed",
            staleLockToken: nil,
            serverVersionConflict: true
        )
        file.versionIdentifier = "server-after-conflict"

        let result = await readFolder()

        #expect(result.error == nil)
        #expect(result.changes?.created.isEmpty == true)
        #expect(result.changes?.updated.first?.etag == "server-after-conflict")
        #expect(manager.itemMetadata(ocId: file.identifier)?.etag == "server-after-conflict")
    }

    @Test func oldParentListingKeepsAnUnrefreshedUploadConflict() async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let pending = try #require(try manager.beginContentUpload(ocId: original.ocId, destinationURL: original.remotePath(), baseVersion: Data(original.etag.utf8)))
        manager.recordUploadFailure(
            pending,
            errorDescription: "Precondition Failed",
            staleLockToken: nil,
            serverVersionConflict: true
        )
        let destination = account.davFilesUrl + "/" + file.name
        let (_, _, moveError) = await remote.move(
            remotePathSource: file.remotePath,
            remotePathDestination: destination,
            account: account
        )
        try #require(moveError == .success)
        file.versionIdentifier = "server-after-conflict"

        let oldFolder = await readFolder()
        #expect(oldFolder.error == nil)
        #expect(oldFolder.changes?.deleted.isEmpty == true)
        #expect(manager.itemMetadata(ocId: file.identifier)?.deleted == false)
        #expect(manager.itemMetadata(ocId: file.identifier)?.status == Status.uploadError.rawValue)

        let newFolder = await Enumerator.readServerUrl(
            account.davFilesUrl,
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            depth: .targetAndDirectChildren,
            log: FileProviderLogMock()
        )
        #expect(newFolder.error == nil)
        let refreshed = try #require(newFolder.changes?.updated.first { $0.ocId == file.identifier })
        #expect(refreshed.remotePath() == destination)
        #expect(refreshed.etag == "server-after-conflict")
        #expect(manager.itemMetadata(ocId: file.identifier) == refreshed)
    }

    enum ReadKind: CaseIterable {
        case singleItem
        case folderChanges
        case folderPage
        case folderMissingChild
    }

    @Test func aReconciledRejectedEditRetriesAtTheNewServerName() async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let contents = Data("Pending local edit".utf8)
        remote.uploadError = NKError(statusCode: 412, fallbackDescription: "Precondition failed")
        let (_, rejection) = try await uploadEdit(metadata: original, contents: contents, modifiedAt: Date())
        try #require(rejection != nil)
        let first = await readFolder()
        try #require(first.error == nil)
        let rejected = try #require(manager.itemMetadata(ocId: original.ocId))
        try #require(rejected.status == Status.uploadError.rawValue)
        try #require(rejected.uploaded)

        file.move(to: folder, renamingTo: "renamed-on-server.txt")
        let second = await readFolder()
        try #require(second.error == nil)
        let relocated = try #require(manager.itemMetadata(ocId: original.ocId))
        #expect(relocated.status == Status.uploadError.rawValue)
        #expect(relocated.remotePath() == file.remotePath)
        #expect(relocated.uploaded)

        remote.uploadError = nil
        let (modified, retryError) = try await uploadEdit(
            metadata: relocated,
            contents: contents,
            modifiedAt: Date(),
            targetMetadata: original
        )
        #expect(retryError == nil)
        #expect(modified?.metadata.remotePath() == file.remotePath)
        #expect(file.data == contents)
        #expect(remote.uploadOperationCount == 2)
        #expect(remote.lastMoveRemotePathSource == nil)
    }

    @Test(arguments: DeletedFile.allCases)
    func anEditOfAFileDeletedOnTheServerUploadsAsANewFile(deletedFile: DeletedFile) async throws {
        var original = try #require(manager.itemMetadata(ocId: file.identifier))
        folder.removeChild(file)
        if deletedFile == .createdHere {
            folder.identifier = "00000007123abc"
            folder.fileId = "7"
            manager.addItemMetadata(folder.toItemMetadata(account: account))
            original.ocId = "00000042123abc"
            original.fileId = ""
            original.apply(fileName: "created.txt")
            manager.addItemMetadata(original)
        }
        let contents = Data("Pending local edit".utf8)
        let initialFailure: URLError.Code? = switch deletedFile {
            case .serverUnreachableAtFirst: .cannotConnectToHost
            case .timedOut: .timedOut
            case .connectionLost: .networkConnectionLost
            case .listed, .createdHere: nil
        }
        if let initialFailure {
            remote.uploadError = NKError(error: URLError(initialFailure))
            let (_, unreachable) = try await uploadEdit(metadata: original, contents: contents)
            #expect((unreachable as? NSFileProviderError)?.code == .serverUnreachable)
            remote.uploadError = nil
        }
        let (_, rejection) = try await uploadEdit(metadata: manager.itemMetadata(ocId: original.ocId), contents: contents)
        #expect((rejection as? CocoaError)?.code == .fileWriteUnknown)

        let (uploaded, error) = try await retryEdit(ocId: original.ocId, contents: contents)

        #expect(error == nil)
        let newFile = try #require(folder.children.first { $0.name == original.fileName })
        #expect(newFile.identifier != original.ocId)
        #expect(newFile.data == contents)
        #expect(remote.lastUploadIfNoneMatchHeader == "*")
        #expect(remote.lastSearchedFileId == (deletedFile == .createdHere ? "42" : original.fileId))
        #expect(uploaded?.itemIdentifier.rawValue == newFile.identifier)
        #expect(uploaded?.filename == original.fileName)
        #expect(uploaded?.isUploaded == true)
    }

    private func timedOutEdit(contents: Data) async throws -> SendableItemMetadata {
        remote.uploadError = NKError(error: URLError(.timedOut))
        let (_, failure) = try await uploadEdit(contents: contents)
        try #require((failure as? NSFileProviderError)?.code == .serverUnreachable)
        remote.uploadError = nil
        let pending = try #require(manager.itemMetadata(ocId: file.identifier))
        try #require(pending.awaitsUploadVerification)
        return pending
    }

    @Test(arguments: [false, true], [false, true])
    func aTimedOutEditRequiresItsOriginalFolderBeforeRecreation(usesChunks: Bool, parentReadFails: Bool) async throws {
        let contents = Data("Pending local edit".utf8)
        let pending = try await timedOutEdit(contents: contents)
        folder.removeChild(file)
        let (_, rejection) = try await uploadEdit(metadata: pending, contents: contents)
        try #require((rejection as? CocoaError)?.code == .fileWriteUnknown)
        let copy = try #require(manager.itemMetadata(ocId: pending.ocId))
        try #require(copy.isPendingConflictCopy)

        if parentReadFails {
            remote.enumerateErrorBySuffix[folder.remotePath] = NKError(error: URLError(.timedOut))
        } else {
            folder.identifier = "replacement"
        }
        let (item, error) = try await uploadEdit(metadata: copy, contents: contents, usesChunks: usesChunks)

        #expect(item == nil)
        #expect(error != nil)
        #expect(folder.children.isEmpty)
        #expect(manager.itemMetadata(ocId: pending.ocId)?.retainsLocalUpload == true)
    }

    @Test func aConflictCopyStopsIfItsParentChangesDuringChunking() async throws {
        let copy = makePendingConflictCopy()
        var replacement = folder.toItemMetadata(account: account)
        replacement.ocId = "replacement"
        remote.chunkPreparationHandler = { [manager, replacement] in
            manager.addItemMetadata(replacement)
        }

        let (item, error) = try await uploadEdit(metadata: copy, contents: Data("Pending local edit".utf8), usesChunks: true)

        #expect(item == nil)
        #expect(error != nil)
        #expect(remote.chunkUploadOperationCount == 1)
        #expect(remote.uploadOperationCount == 0)
        #expect(manager.itemMetadata(ocId: copy.ocId)?.retainsLocalUpload == true)
    }

    @Test(arguments: FileIdSearchReply.allCases)
    func aTimedOutEditStaysPendingUntilSearchConfirmsDeletion(searchReply: FileIdSearchReply) async throws {
        let contents = Data("Pending local edit".utf8)
        let pending = try await timedOutEdit(contents: contents)
        let root = try #require(folder.parent)
        file.move(to: root)
        remote.fileIdSearchStatusCode = searchReply.statusCode
        remote.fileIdSearchResponseBody = searchReply.body
        let (item, error) = try await uploadEdit(metadata: pending, contents: contents)

        #expect(item == nil)
        #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        #expect(remote.lastSearchedFileId == pending.fileId)
        #expect(manager.itemMetadata(ocId: file.identifier) == pending)
        #expect(remote.uploadOperationCount == 1)
        #expect(folder.children.isEmpty)
    }

    @Test(arguments: FileIdSearchReply.allCases)
    func aRejectedEditFollowsAFileMovedOnTheServer(searchReply: FileIdSearchReply) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let root = try #require(folder.parent)
        file.move(to: root)
        remote.fileIdSearchStatusCode = searchReply.statusCode
        remote.fileIdSearchResponseBody = searchReply.body
        let contents = Data("Pending local edit".utf8)
        let (_, rejection) = try await uploadEdit(metadata: original, contents: contents)
        #expect((rejection as? CocoaError)?.code == .fileWriteUnknown)
        let waiting = try #require(manager.itemMetadata(ocId: original.ocId))
        try #require(waiting.status == Status.uploadAwaitingReconciliation.rawValue)
        let (_, retryBeforeListing) = try await uploadEdit(metadata: waiting, contents: contents)
        #expect((retryBeforeListing as? CocoaError)?.code == .fileWriteUnknown)
        #expect(manager.itemMetadata(ocId: original.ocId) == waiting)
        #expect(remote.lastSearchedFileId == original.fileId)

        let listing = await Enumerator.readServerUrl(
            root.remotePath,
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            depth: .targetAndDirectChildren,
            log: FileProviderLogMock()
        )
        try #require(listing.error == nil)
        let moved = try #require(manager.itemMetadata(ocId: original.ocId))
        let (uploaded, retryError) = try await uploadEdit(metadata: moved, contents: contents, targetMetadata: original)

        #expect(retryError == nil)
        #expect(uploaded?.itemIdentifier.rawValue == original.ocId)
        #expect(uploaded?.metadata.remotePath() == file.remotePath)
        #expect(file.data == contents)
        #expect(folder.children.isEmpty)
    }

    @Test(arguments: ServerFileAtPath.allCases)
    func aRetryOfARejectedEditWaitsForAListingWhileTheServerHasAFileAtItsPath(serverFile: ServerFileAtPath) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        var occupant: MockRemoteItem = file
        switch serverFile {
            case .changed:
                file.versionIdentifier = "file-v2"
            case .replaced:
                folder.removeChild(file)
                occupant = Self.makeConflictCopyOccupant(metadata: original, contents: Data("Replacement".utf8), account: account)
                folder.addChild(occupant)
        }
        let serverContents = occupant.data
        let contents = Data("Pending local edit".utf8)
        let (_, rejection) = try await uploadEdit(metadata: original, contents: contents)
        #expect((rejection as? CocoaError)?.code == .fileWriteUnknown)
        let waiting = try #require(manager.itemMetadata(ocId: original.ocId))
        try #require(waiting.status == Status.uploadAwaitingReconciliation.rawValue)

        let (retried, retryError) = try await uploadEdit(metadata: waiting, contents: contents)

        #expect(retried == nil)
        #expect((retryError as? CocoaError)?.code == .fileWriteUnknown)
        #expect(manager.itemMetadata(ocId: original.ocId) == waiting)
        #expect(occupant.data == serverContents)
        #expect(remote.uploadOperationCount == 1)
    }

    @Test(arguments: [ReadKind.singleItem, .folderChanges, .folderPage])
    func remoteRenamePreservesFailedUpload(discovery: ReadKind) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let targetBeforeRename = Item(
            metadata: original,
            parentItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager
        )
        var pending = try #require(try manager.beginContentUpload(ocId: original.ocId, destinationURL: original.remotePath(), baseVersion: Data(original.etag.utf8)))
        pending.chunkUploadId = "pending-chunks"
        manager.addItemMetadata(pending)
        manager.recordUploadFailure(
            pending,
            errorDescription: "Not Found",
            staleLockToken: nil,
            serverVersionConflict: false
        )
        file.name = "renamed.txt"
        file.remotePath = folder.remotePath + "/" + file.name

        let result = await read(discovery)

        #expect(result.error == nil)
        if discovery == .folderPage {
            #expect(manager.itemMetadata(ocId: original.ocId)?.remotePath() == original.remotePath())
            let workingSet = try makeEnumerator(.workingSet)
            let changes = await workingSet.scanMaterialisedItemsForRemoteChanges()
            #expect(changes.updated.contains { $0.ocId == original.ocId && $0.remotePath() == file.remotePath })
        }
        let stored = try #require(manager.itemMetadata(ocId: file.identifier))
        #expect(stored.remotePath() == file.remotePath)
        #expect(stored.status == Status.uploadError.rawValue)
        #expect(stored.sessionError == "Not Found")
        #expect(stored.chunkUploadId == pending.chunkUploadId)
        #expect(stored.etag == original.etag)
        #expect(!stored.uploaded)
        if discovery != .folderPage {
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

    @Test(arguments: [false, true])
    func olderFolderListingKeepsRediscoveredUploadPath(paged: Bool) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let pending = try #require(try manager.beginContentUpload(ocId: original.ocId, destinationURL: original.remotePath(), baseVersion: Data(original.etag.utf8)))
        manager.recordUploadFailure(
            pending,
            errorDescription: "Not Found",
            staleLockToken: nil,
            serverVersionConflict: false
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
                    readStartedAt: Date(),
                    isCancelled: { false }
                )
            } catch {
                Issue.record(error)
            }
        }

        let result = await Enumerator.readServerUrl(
            folder.remotePath,
            pageSettings: paged ? (page: nil, index: 0, size: 10) : nil,
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            log: FileProviderLogMock()
        )

        #expect(result.error == (paged ? nil : .staleRemoteRead))
        let stored = try #require(manager.itemMetadata(ocId: file.identifier))
        #expect(stored.remotePath() == newerMetadata.remotePath())
        #expect(stored.status == Status.uploadError.rawValue)
        if paged {
            #expect(result.metadatas?.first { $0.ocId == original.ocId } == stored)
        } else {
            #expect(result.metadatas == nil)
            #expect(result.changes == nil)
        }
    }

    @Test func completedUploadUpdatesTheExistingRow() async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        var pinned = original
        pinned.keepDownloaded = true
        manager.addItemMetadata(pinned)
        remote.uploadCommittedETag = "file-v2"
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

    @Test(arguments: [nil, "", "W/\"file-v2\""] as [String?], [false, true])
    func editWithoutUsableUploadETagRecoversAfterReopening(responseETag: String?, usesChunks: Bool) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let contents = Data("Uploaded without a usable response ETag".utf8)
        remote.omitUploadETag = responseETag == nil
        remote.uploadResponseETag = responseETag
        remote.uploadCommittedETag = "file-v2"

        let modifiedAt = Date(timeIntervalSince1970: 1_700_000_000.125)
        let (reported, error) = try await uploadEdit(
            metadata: original,
            contents: contents,
            modifiedAt: modifiedAt,
            usesChunks: usesChunks
        )

        #expect(reported == nil)
        #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        #expect(remote.uploadOperationCount == 1)
        #expect(remote.downloadOperationCount == 0)
        #expect(file.data == contents)
        let stored = try #require(manager.itemMetadata(ocId: file.identifier))
        #expect(stored.etag == original.etag)
        #expect(stored.status == Status.uploadAwaitingReconciliation.rawValue)
        #expect(stored.hasPendingUpload)

        let recovered = try await retryEditAfterReopening(
            contents,
            from: original,
            modifiedAt: modifiedAt,
            usesChunks: usesChunks
        )
        #expect(remote.uploadOperationCount == 1)
        #expect(remote.chunkUploadOperationCount == (usesChunks ? 1 : 0))
        #expect(remote.downloadOperationCount == 1)
        #expect(remote.lastDownloadIfMatchHeader == "\"file-v2\"")
        #expect(recovered.etag == "file-v2")
        #expect(recovered.fileProviderContentVersion == recovered.etag)
        #expect(recovered.size == Int64(contents.count))
        #expect(recovered.date == modifiedAt)
        #expect(recovered.status == Status.normal.rawValue)
    }

    private func retryEditAfterReopening(
        _ contents: Data,
        from base: SendableItemMetadata? = nil,
        modifiedAt: Date = Date(),
        usesChunks: Bool = false
    ) async throws -> SendableItemMetadata {
        let reopened = try reopenDatabase()
        let pending = try #require(reopened.itemMetadata(ocId: file.identifier))
        try #require(pending.hasPendingUpload)
        let (item, error) = try await uploadEdit(
            metadata: base ?? pending,
            contents: contents,
            modifiedAt: modifiedAt,
            database: reopened,
            usesChunks: usesChunks
        )
        #expect(error == nil)
        let stored = try #require(reopened.itemMetadata(ocId: pending.ocId))
        #expect(item?.metadata == stored)
        #expect(!stored.hasPendingUpload)
        return stored
    }

    @discardableResult
    private func submitEditLosingReply(
        _ contents: Data,
        error: NKError,
        modifiedAt: Date = Date(),
        usesChunks: Bool
    ) async throws -> Error {
        remote.uploadCommittedETag = "file-v2"
        remote.uploadReplyError = error
        defer { remote.uploadReplyError = nil }
        let (item, failure) = try await uploadEdit(contents: contents, modifiedAt: modifiedAt, usesChunks: usesChunks)
        #expect(item == nil)
        try #require(file.data == contents)
        #expect(remote.downloadOperationCount == 0)
        return try #require(failure)
    }

    private static func checksum(of contents: Data) -> String {
        "SHA256:" + SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
    }

    @Test(arguments: [false, true], [false, true])
    func lostEditReplyUsesUploadedChecksumWithoutDownloading(usesChunks: Bool, editedAgain: Bool) async throws {
        let contents = Data("Committed edit".utf8)
        try await submitEditLosingReply(contents, error: NKError(error: URLError(.timedOut)), usesChunks: usesChunks)
        let checksum = Self.checksum(of: contents)
        if usesChunks {
            #expect(remote.lastChunkUploadChecksumHeader == nil)
            #expect(remote.lastChunkAssemblyChecksum == checksum)
        } else {
            #expect(remote.lastUploadChecksumHeader == checksum)
        }

        remote.targetChecksumsByPath[file.remotePath] = checksum.uppercased()
        remote.uploadCommittedETag = "file-v3"
        let current = editedAgain ? Data("A newer local edit".utf8) : contents
        let retried = try await retryEditAfterReopening(current, usesChunks: usesChunks)
        #expect(retried.etag == (editedAgain ? "file-v3" : "file-v2"))
        #expect(remote.downloadOperationCount == 0)
        #expect(remote.uploadOperationCount == (editedAgain ? 2 : 1))
        #expect(file.data == current)
        if editedAgain {
            #expect(remote.lastUploadIfMatchHeader == "\"file-v2\"")
            #expect((usesChunks ? remote.lastChunkAssemblyChecksum : remote.lastUploadChecksumHeader) == Self.checksum(of: current))
        }
    }

    @Test func chunkedEditRestartsForDifferentBytesInTheSameSecond() async throws {
        let first = Data("First edit".utf8)
        let second = Data("Later edit".utf8)
        remote.chunkTransferError = NKError(error: URLError(.timedOut))
        let (_, failure) = try await uploadEdit(
            contents: first,
            modifiedAt: Date(timeIntervalSince1970: 1_700_000_000.1),
            usesChunks: true
        )
        try #require(failure != nil)
        let pending = try #require(manager.itemMetadata(ocId: file.identifier))
        let staged = try #require(pending.chunkUploadId)
        try #require(manager.hasRemoteFileChunks(uploadId: staged))

        remote.chunkTransferError = nil
        remote.uploadCommittedETag = "file-v2"
        let (retried, error) = try await uploadEdit(
            metadata: pending,
            contents: second,
            modifiedAt: Date(timeIntervalSince1970: 1_700_000_000.3),
            usesChunks: true
        )

        #expect(error == nil)
        #expect(retried?.metadata.etag == "file-v2")
        #expect(remote.completedChunkTransferSize[staged] == nil)
        #expect(remote.completedChunkTransferSize.values.first == 0)
        #expect(remote.lastChunkAssemblyChecksum == Self.checksum(of: second))
        #expect(!manager.hasRemoteFileChunks(uploadId: staged))
    }

    @Test(arguments: [false, true])
    func lostEditReplyWithoutChecksumUsesMatchingSizeAndModificationTimes(usesChunks: Bool) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let contents = Data("Edit with preserved timestamp".utf8)
        try await submitEditLosingReply(
            contents,
            error: NKError(error: URLError(.networkConnectionLost)),
            modifiedAt: original.date,
            usesChunks: usesChunks
        )
        let retried = try await retryEditAfterReopening(contents, modifiedAt: original.date, usesChunks: usesChunks)
        #expect(retried.etag == "file-v2")
        #expect(retried.date == original.date)
        #expect(remote.downloadOperationCount == 0)
        #expect(remote.uploadOperationCount == 1)
    }

    @Test(arguments: [false, true])
    func uploadRetryRecognisesCurrentLocalChecksumAfterAnotherEdit(usesChunks: Bool) async throws {
        let accepted = Data("First edit".utf8)
        let pending = try await submitEditWithoutETag(accepted, usesChunks: usesChunks)
        let current = Data("Converged edit".utf8)
        file.data = current
        file.versionIdentifier = "file-v3"
        remote.targetChecksumsByPath[file.remotePath] = Self.checksum(of: current)

        let (retried, error) = try await uploadEdit(metadata: pending, contents: current, usesChunks: usesChunks)
        #expect(error == nil)
        #expect(retried?.metadata.etag == "file-v3")
        #expect(remote.downloadOperationCount == 0)
        #expect(remote.uploadOperationCount == 1)
    }

    @Test(arguments: [false, true])
    func uploadRetryWithoutChecksumComparesDownloadedBytesWithCurrentEdit(usesChunks: Bool) async throws {
        let accepted = Data("First edit".utf8)
        let pending = try await submitEditWithoutETag(accepted, usesChunks: usesChunks)
        let newer = Data("Newer edit".utf8)
        remote.omitUploadETag = false
        remote.targetPathsWithoutModificationDate.insert(file.remotePath)
        let (retried, error) = try await uploadEdit(
            metadata: pending,
            contents: newer,
            modifiedAt: pending.date,
            usesChunks: usesChunks
        )

        #expect(retried == nil)
        #expect(error != nil)
        #expect(remote.lastDownloadIfMatchHeader == "\"file-v2\"")
        #expect(remote.uploadOperationCount == 1)
        #expect(file.data == accepted)
    }

    @Test(arguments: [URLError.timedOut, URLError.networkConnectionLost], [false, true])
    func lostEditReplyVerifiesCommittedBytesAfterReopen(code: URLError.Code, usesChunks: Bool) async throws {
        let contents = Data("Committed before the connection dropped".utf8)
        let modifiedAt = Date(timeIntervalSince1970: 1_700_000_000.125)
        let failure = try await submitEditLosingReply(
            contents,
            error: NKError(error: URLError(code)),
            modifiedAt: modifiedAt,
            usesChunks: usesChunks
        )
        #expect((failure as? NSFileProviderError)?.code == .serverUnreachable)
        let retried = try await retryEditAfterReopening(contents, modifiedAt: modifiedAt, usesChunks: usesChunks)
        #expect(retried.etag == "file-v2")
        #expect(remote.uploadOperationCount == 1)
        #expect(remote.chunkUploadOperationCount == (usesChunks ? 1 : 0))
        #expect(remote.downloadOperationCount == 1)
        #expect(remote.lastDownloadIfMatchHeader == "\"file-v2\"")
    }

    private func failMetadataWrites(ocId: String) -> @Sendable () async -> Void {
        { [manager] in
            do {
                try manager.setItemMetadataWriteFailureForTesting(true, ocId: ocId)
            } catch {
                Issue.record(error)
            }
        }
    }

    @Test(arguments: [false, true], [false, true])
    func timedOutEditRetriesAgainstItsOriginalVersion(usesLock: Bool, usesChunks: Bool) async throws {
        file.data = Data("Original version".utf8)
        var original = try #require(manager.itemMetadata(ocId: file.identifier))
        original.size = file.size
        if usesLock {
            original.lock = true
            original.lockToken = "files_lock/test-token"
            original.fileProviderContentVersion = "before-lock"
        } else {
            remote.uploadHandler = failMetadataWrites(ocId: original.ocId)
        }
        manager.addItemMetadata(original)
        let contents = Data("Uncommitted edit".utf8)
        remote.uploadError = NKError(error: URLError(.timedOut))
        let (_, failure) = try await uploadEdit(contents: contents, modifiedAt: anchorDate, usesChunks: usesChunks)
        try #require(failure != nil)
        try #require(file.versionIdentifier == original.etag)
        #expect(remote.lastUploadIfMatchHeader == (usesLock ? nil : "\"file-v1\""))
        #expect((remote.lastUploadIfHeader != nil) == usesLock)

        remote.uploadError = nil
        remote.uploadHandler = nil
        if !usesLock {
            try manager.setItemMetadataWriteFailureForTesting(false)
        }
        remote.uploadCommittedETag = "file-v2"
        let retried = try await retryEditAfterReopening(contents, modifiedAt: anchorDate, usesChunks: usesChunks)
        #expect(retried.etag == "file-v2")
        #expect(remote.uploadOperationCount == 2)
        #expect(remote.lastUploadIfMatchHeader == "\"file-v1\"")
        #expect((remote.lastUploadIfHeader != nil) == usesLock)
        #expect(file.data == contents)
    }

    @Test(arguments: [false, true])
    func interruptedEditAllowsListingToPublishAReplacement(usesChunks: Bool) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let contents = Data("Committed edit".utf8)
        remote.uploadHandler = failMetadataWrites(ocId: original.ocId)
        try await submitEditLosingReply(
            contents,
            error: NKError(error: URLError(.networkConnectionLost)),
            modifiedAt: anchorDate,
            usesChunks: usesChunks
        )
        try manager.setItemMetadataWriteFailureForTesting(false)
        remote.uploadHandler = nil
        let reopened = try reopenDatabase()
        let replacement = Self.makeConflictCopyOccupant(metadata: original, contents: Data("Replacement".utf8), account: account)
        folder.removeChild(file)
        folder.addChild(replacement)

        let (_, retryError) = try await uploadEdit(
            contents: contents,
            modifiedAt: anchorDate,
            database: reopened,
            usesChunks: usesChunks
        )
        #expect(retryError != nil)
        let listing = await readFolder(database: reopened)

        #expect(listing.error == nil)
        #expect(reopened.itemMetadata(ocId: replacement.identifier)?.remotePath() == original.remotePath())
        #expect(reopened.itemMetadata(ocId: original.ocId)?.isPendingConflictCopy == true)
        #expect(remote.uploadOperationCount == 1)
    }

    @Test(arguments: [false, true])
    func timedOutNewerEditRetriesAgainstUnchangedBaseWithoutAnotherDownload(usesChunks: Bool) async throws {
        let accepted = Data("Accepted edit".utf8)
        let pending = try await submitEditWithoutETag(accepted)
        remote.targetChecksumsByPath[file.remotePath] = Self.checksum(of: accepted)
        let newer = Data("Uncommitted newer edit".utf8)
        remote.omitUploadETag = false
        remote.uploadError = NKError(error: URLError(.timedOut))
        let (_, failure) = try await uploadEdit(metadata: pending, contents: newer, usesChunks: usesChunks)
        #expect((failure as? NSFileProviderError)?.code == .serverUnreachable)
        try #require(remote.lastUploadIfMatchHeader == "\"file-v2\"")
        try #require(remote.downloadOperationCount == 0)

        remote.uploadError = nil
        remote.uploadCommittedETag = "file-v3"
        let retried = try await retryEditAfterReopening(newer, usesChunks: usesChunks)
        #expect(retried.etag == "file-v3")
        #expect(file.data == newer)
        #expect(remote.lastUploadIfMatchHeader == "\"file-v2\"")
        #expect(remote.downloadOperationCount == 0)
    }

    @Test(arguments: [false, true])
    func lostEditReplyCannotAuthorizeWritingOverAnotherVersion(usesChunks: Bool) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let contents = Data("Local edit".utf8)
        try await submitEditLosingReply(
            contents,
            error: NKError(statusCode: 504, fallbackDescription: "Gateway timeout"),
            modifiedAt: original.date,
            usesChunks: usesChunks
        )
        let other = Data("Other edit".utf8)
        file.data = other
        file.versionIdentifier = "file-v3"
        remote.targetChecksumsByPath[file.remotePath] = Self.checksum(of: other)

        let (reported, error) = try await uploadEdit(contents: contents, modifiedAt: original.date, usesChunks: usesChunks)

        #expect(reported == nil)
        #expect(error != nil)
        #expect(remote.lastDownloadIfMatchHeader == "\"file-v3\"")
        #expect(remote.uploadOperationCount == 1)
        #expect(file.data == other)
    }

    @Test(arguments: [false, true])
    func acknowledgedEditWithUnchangedETagDoesNotRepeatTheWrite(usesChunks: Bool) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let contents = Data("Identical edit".utf8)
        file.data = contents
        remote.uploadCommittedETag = original.etag
        remote.omitUploadETag = true
        let (_, firstError) = try await uploadEdit(contents: contents, usesChunks: usesChunks)
        try #require(firstError != nil)
        let (retried, retryError) = try await uploadEdit(contents: contents, usesChunks: usesChunks)

        #expect(retryError == nil)
        #expect(retried?.metadata.etag == original.etag)
        #expect(remote.uploadOperationCount == 1)
    }

    private func submitEditWithoutETag(_ contents: Data, usesChunks: Bool = false) async throws -> SendableItemMetadata {
        remote.omitUploadETag = true
        remote.uploadCommittedETag = "file-v2"
        let (reported, error) = try await uploadEdit(
            contents: contents,
            modifiedAt: Date(timeIntervalSince1970: 1_700_000_000.125),
            usesChunks: usesChunks
        )
        #expect(reported == nil)
        #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        #expect(file.data == contents)
        return try #require(manager.itemMetadata(ocId: file.identifier))
    }

    @Test(arguments: [false, true], [false, true])
    func deleteAfterEditWithoutETagVerifiesTheServerFile(usesChunks: Bool, removedBeforeRetry: Bool) async throws {
        remote.rootTrashItem = MockRemoteItem.rootTrashItem(account: account)
        let accepted = try await submitEditWithoutETag(Data("Accepted edit".utf8), usesChunks: usesChunks)
        let listing = await readFolder()
        try #require(listing.error == nil)
        let pending = try #require(manager.itemMetadata(ocId: accepted.ocId))
        let item = Item(
            metadata: pending,
            parentItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager
        )

        if removedBeforeRetry {
            remote.deleteError = NKError(statusCode: 404, fallbackDescription: "Not Found")
            #expect(await item.delete(dbManager: manager) != nil)
            #expect(manager.itemMetadata(ocId: pending.ocId) == pending)
            remote.deleteError = nil
            folder.removeChild(file)
        }

        #expect(await item.delete(dbManager: manager) == nil)
        #expect(remote.lastDeleteRemotePath == pending.remotePath())
        #expect(remote.lastDeleteIfMatchHeader == "\"file-v2\"")
        #expect(!folder.children.contains(file))
        #expect(manager.itemMetadata(ocId: pending.ocId)?.deleted == true)
    }

    enum InterruptedReadback: CaseIterable {
        case partialResponse
        case truncatedFile
        case preconditionFailed
        case cancelled
        case weakVersion
        case replacement
    }

    @Test(arguments: InterruptedReadback.allCases)
    func uploadRetryVerifiesContentsWithoutWritingAgain(interruption: InterruptedReadback) async throws {
        let contents = Data("Accepted edit".utf8)
        let pending = try await submitEditWithoutETag(contents)
        let progress = Progress()
        switch interruption {
            case .partialResponse:
                remote.conditionalDownloadStatusCode = 206
            case .truncatedFile:
                remote.downloadCompletionHandler = { [weak remote] in
                    do {
                        let destination = try #require(remote?.downloadDestinationURL)
                        try contents.dropLast().write(to: destination)
                    } catch {
                        Issue.record(error)
                    }
                }
            case .preconditionFailed:
                file.modificationDate = pending.date
                remote.targetPathsWithoutModificationDate.insert(file.remotePath)
                remote.downloadError = NKError(statusCode: 412, fallbackDescription: "Precondition failed")
            case .cancelled:
                remote.downloadCompletionHandler = { progress.cancel() }
            case .weakVersion:
                file.versionIdentifier = "W/\"file-v2\""
                remote.targetChecksumsByPath[file.remotePath] = Self.checksum(of: contents)
            case .replacement:
                file.identifier = "replacement"
                remote.targetChecksumsByPath[file.remotePath] = Self.checksum(of: contents)
        }

        let (reported, error) = try await uploadEdit(
            metadata: pending,
            contents: contents,
            modifiedAt: pending.date,
            progress: progress
        )

        #expect(reported == nil)
        #expect((error as? CocoaError)?.code == (interruption == .cancelled ? .userCancelled : .fileWriteUnknown))
        #expect(remote.downloadOperationCount == (interruption == .weakVersion || interruption == .replacement ? 0 : 1))
        #expect(manager.itemMetadata(ocId: pending.ocId)?.hasPendingUpload == true)
        remote.conditionalDownloadStatusCode = 200
        remote.downloadError = nil
        remote.downloadCompletionHandler = nil
        file.identifier = pending.ocId
        file.versionIdentifier = "file-v2"

        let retried = try await retryEditAfterReopening(contents, from: pending)
        #expect(retried.etag == "file-v2")
        #expect(remote.uploadOperationCount == 1)
    }

    @Test(arguments: ["W/\"file-v2\"", "\"file-v2-gzip\""])
    func uploadRetryVerifiesContentsDownloadedWithACompressedETag(responseETag: String) async throws {
        let contents = Data("Accepted edit".utf8)
        let pending = try await submitEditWithoutETag(contents)
        remote.conditionalDownloadETag = responseETag

        let retried = try await retryEditAfterReopening(contents, from: pending)
        #expect(retried.etag == "file-v2")
        #expect(remote.downloadOperationCount == 1)
        #expect(remote.lastDownloadIfMatchHeader == "\"file-v2\"")
        #expect(remote.uploadOperationCount == 1)
    }

    @Test(arguments: [false, true])
    func uploadRetryVerifiesAcceptedVersionBeforeSendingNewerLocalEdit(usesChunks: Bool) async throws {
        let accepted = Data("First edit".utf8)
        _ = try await submitEditWithoutETag(accepted)
        remote.targetChecksumsByPath[file.remotePath] = Self.checksum(of: accepted)
        let listing = await readFolder()
        #expect(listing.error == nil)
        let newer = Data("Later edit".utf8)
        remote.omitUploadETag = false
        remote.uploadCommittedETag = "file-v3"

        let reported = try await retryEditAfterReopening(newer, usesChunks: usesChunks)
        #expect(remote.downloadOperationCount == 0)
        #expect(remote.uploadOperationCount == 2)
        #expect(remote.lastUploadIfMatchHeader == "\"file-v2\"")
        #expect(file.data == newer)
        #expect(reported.etag == "file-v3")
    }

    @Test(arguments: [false, true])
    func acceptedEditDoesNotOverwriteDivergentBytes(rename: Bool) async throws {
        let accepted = Data("Accepted edit".utf8)
        let pending = try await submitEditWithoutETag(accepted)
        let divergent = Data("External edit".utf8)
        file.data = divergent
        file.versionIdentifier = "other-edit"
        remote.targetChecksumsByPath[file.remotePath] = Self.checksum(of: divergent)
        var target = pending
        if rename {
            target.apply(fileName: "another.txt")
        }

        let (reported, error) = try await uploadEdit(
            metadata: pending,
            contents: Data("Newer local edit".utf8),
            targetMetadata: target,
            changedFields: rename ? [.contents, .filename] : [.contents]
        )

        #expect(reported == nil)
        #expect(error != nil)
        #expect(remote.lastDownloadIfMatchHeader == "\"other-edit\"")
        #expect(remote.uploadOperationCount == 1)
        #expect(remote.lastMoveRemotePathSource == nil)
        #expect(file.data == divergent)
        let listing = await readFolder()
        #expect(listing.error == nil)
        let refreshed = try #require(manager.itemMetadata(ocId: pending.ocId))
        #expect(refreshed.etag == "other-edit")
        let staleBase = NSFileProviderItemVersion(contentVersion: Data(pending.etag.utf8), metadataVersion: Data())
        let (_, staleError) = try await uploadEdit(
            metadata: refreshed,
            contents: accepted,
            baseVersion: staleBase
        )
        #expect(staleError != nil)
        #expect(remote.uploadOperationCount == 1)
    }

    @Test(arguments: [true, false])
    func acceptedUploadRetryDoesNotReplayMoveAfterServerRelocation(retry: Bool) async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let source = Item(
            metadata: original,
            parentItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager
        )
        let contents = Data("Moved edit".utf8)
        var target = original
        target.apply(fileName: "requested.txt")
        remote.omitUploadETag = true
        remote.uploadCommittedETag = "file-v2"
        let (_, firstError) = try await uploadEdit(
            metadata: original,
            contents: contents,
            targetMetadata: target,
            changedFields: [.contents, .filename]
        )
        #expect((firstError as? CocoaError)?.code == .fileWriteUnknown)
        #expect(file.remotePath == target.remotePath())
        file.move(to: folder, renamingTo: original.fileName)
        let reopened = try reopenDatabase()
        let read = await readFile(database: reopened)
        #expect(read.error == nil)
        let current = try #require(reopened.itemMetadata(ocId: original.ocId))
        #expect(current.remotePath() == original.remotePath())

        let (reported, error) = try await uploadEdit(
            metadata: current,
            contents: contents,
            targetMetadata: target,
            changedFields: [.contents, .filename],
            database: reopened,
            baseVersion: retry ? source.itemVersion : nil
        )

        let expectedPath = retry ? original.remotePath() : target.remotePath()
        #expect(error == nil)
        #expect(remote.uploadOperationCount == 1)
        #expect(file.remotePath == expectedPath)
        #expect(reported?.metadata.remotePath() == expectedPath)
        if !retry {
            #expect(remote.lastMoveIfMatchHeader == "\"file-v2\"")
        }
    }

    @Test(arguments: [false, true])
    func failedCompletionUpdateKeepsAcceptedEditPending(duringVerification: Bool) async throws {
        let contents = Data("On the server despite a failed database write".utf8)
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let current = duringVerification ? try await submitEditWithoutETag(contents) : original
        remote.uploadCommittedETag = "file-v2"
        try await manager.rejectMetadataWriteForTesting(.update, size: Int64(contents.count))

        let (reported, error) = try await uploadEdit(metadata: current, contents: contents)

        #expect(reported == nil)
        #expect(error != nil)
        let stored = try #require(manager.itemMetadata(ocId: original.ocId))
        #expect(stored.etag == original.etag)
        #expect(stored.hasPendingUpload)
        let retried = try await retryEditAfterReopening(contents, from: stored)
        #expect(retried.etag == "file-v2")
        #expect(remote.uploadOperationCount == 1)
    }

    @Test(arguments: [false, true], [false, true])
    func identicalEditSurvivesFailedCompletionWithUnchangedETag(usesChunks: Bool, listsChecksum: Bool) async throws {
        let contents = Data("Identical contents".utf8)
        file.data = contents
        var original = try #require(manager.itemMetadata(ocId: file.identifier))
        original.size = file.size
        manager.addItemMetadata(original)
        remote.uploadCommittedETag = original.etag
        remote.uploadHandler = failMetadataWrites(ocId: original.ocId)
        let (_, firstError) = try await uploadEdit(contents: contents, modifiedAt: original.date, usesChunks: usesChunks)
        try #require(firstError != nil)
        try manager.setItemMetadataWriteFailureForTesting(false)
        remote.uploadHandler = nil
        if listsChecksum {
            remote.targetChecksumsByPath[file.remotePath] = Self.checksum(of: contents)
        }
        let reported = try await retryEditAfterReopening(contents, modifiedAt: original.date, usesChunks: usesChunks)
        #expect(reported.etag == original.etag)
        #expect(remote.uploadOperationCount == 1)
        #expect(remote.downloadOperationCount == (listsChecksum ? 0 : 1))
    }

    @Test func acceptedEditSurvivesFailedReceiptUpdate() async throws {
        let original = try #require(manager.itemMetadata(ocId: file.identifier))
        let contents = Data("Accepted before the database failed".utf8)
        remote.omitUploadETag = true
        remote.uploadCommittedETag = "file-v2"
        remote.uploadCompletionHandler = failMetadataWrites(ocId: original.ocId)
        let (_, firstError) = try await uploadEdit(contents: contents)
        #expect(firstError != nil)
        try manager.setItemMetadataWriteFailureForTesting(false)
        remote.uploadCompletionHandler = nil
        let reported = try await retryEditAfterReopening(contents)
        #expect(reported.etag == "file-v2")
        #expect(remote.uploadOperationCount == 1)
    }

    @Test func acceptedEditUsesVerifiedVersionIfServerChangesBeforeNextWrite() async throws {
        let accepted = Data("Accepted edit".utf8)
        let pending = try await submitEditWithoutETag(accepted)
        remote.targetChecksumsByPath[file.remotePath] = Self.checksum(of: accepted)
        let external = Data("Concurrent server edit".utf8)
        remote.uploadHandler = { [weak remote, account] in
            let file = remote?.item(remotePath: pending.remotePath(), account: account.ncKitAccount)
            file?.versionIdentifier = "concurrent"
            file?.data = external
        }
        let (reported, error) = try await uploadEdit(
            metadata: pending,
            contents: Data("Newer local edit".utf8)
        )

        #expect(reported == nil)
        #expect(error != nil)
        #expect(remote.uploadOperationCount == 2)
        #expect(remote.lastUploadIfMatchHeader == "\"file-v2\"")
        #expect(file.data == external)
    }

    @Test func acceptedEditDoesNotTreatRestoredBytesAsTheLatestUpload() async throws {
        let first = Data("First edit".utf8)
        let pending = try await submitEditWithoutETag(first)
        remote.targetChecksumsByPath[file.remotePath] = Self.checksum(of: first)
        remote.uploadCommittedETag = "file-v3"
        let second = Data("Second edit".utf8)
        let (_, secondError) = try await uploadEdit(metadata: pending, contents: second)
        #expect(secondError != nil)
        try #require(file.data == second)

        file.data = first
        file.versionIdentifier = "restored"
        let reopened = try reopenDatabase()
        let current = try #require(reopened.itemMetadata(ocId: pending.ocId))
        let (reported, error) = try await uploadEdit(
            metadata: current,
            contents: Data("Third edit".utf8),
            database: reopened
        )

        #expect(reported == nil)
        #expect(error != nil)
        #expect(remote.uploadOperationCount == 2)
        #expect(file.data == first)
    }

    @Test func retryOfPendingEditDoesNotWriteToReplacementWithTheSameETag() async throws {
        var pending = try #require(manager.itemMetadata(ocId: file.identifier))
        pending.status = Status.uploadError.rawValue
        pending.uploaded = false
        manager.addItemMetadata(pending)
        let replacementContents = file.data
        file.identifier = "replacement"

        let (reported, error) = try await uploadEdit(
            metadata: pending,
            contents: Data("Pending local edit".utf8),
            modifiedAt: Date()
        )

        #expect(reported == nil)
        #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        #expect(remote.uploadOperationCount == 0)
        #expect(file.data == replacementContents)
        let stored = try #require(manager.itemMetadata(ocId: pending.ocId))
        #expect(stored.status == Status.uploadAwaitingReconciliation.rawValue)
        #expect(stored.hasPendingUpload)
        #expect(manager.itemMetadata(ocId: file.identifier) == nil)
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
        remote.uploadCommittedETag = "file-v2"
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
                account: account,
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
            #expect(stored.status == Status.uploadAwaitingReconciliation.rawValue)
            #expect(reported == nil)
            #expect(stored.etag == original.etag)
            #expect(stored.size == original.size)
            #expect(stored.hasPendingUpload)
        }
    }

    @Test func aListingAfterReopeningIsNotStaleBecauseOfAStampFromTheFuture() async throws {
        try stampFileAWeekAhead(in: manager)
        file.versionIdentifier = "file-v2"

        let reopened = try reopenDatabase()
        let listing = await readFolder(database: reopened)

        #expect(listing.error == nil)
        #expect(reopened.itemMetadata(ocId: file.identifier)?.etag == "file-v2")
    }

    /// - Parameter deletedAhead: Whether the deletion was written while the clock was still ahead, rather than after it was set back.
    @Test(arguments: [false, true])
    func anAnchorHandedOutWhileTheClockWasAheadFindsALaterDeletion(deletedAhead: Bool) throws {
        var deleted = try #require(manager.itemMetadata(ocId: file.identifier))
        deleted.downloaded = true
        deleted.deleted = true
        deleted.syncTime = deletedAhead ? Date(timeIntervalSinceNow: 600) : Date()
        manager.addItemMetadata(deleted)
        let anchor = Date(timeIntervalSinceNow: 300)

        let reopened = try reopenDatabase()
        let pending = try #require(reopened.pendingWorkingSetChanges(since: anchor))

        #expect(pending.deleted.map(\.ocId).contains(file.identifier))
    }

    @Test func reopeningSetsOnlyStampsFromTheFutureToTheCurrentTime() throws {
        let folderStamp = try #require(manager.itemMetadata(ocId: folder.identifier)).syncTime
        try stampFileAWeekAhead(in: manager)

        let openedAt = Date()
        let reopened = try reopenDatabase()
        let fileStamp = try #require(reopened.itemMetadata(ocId: file.identifier)).syncTime

        #expect(reopened.itemMetadata(ocId: folder.identifier)?.syncTime == folderStamp)
        #expect(fileStamp >= openedAt && fileStamp <= Date())
    }

    @Test func aListingAfterTheClockWasSetIsNotStaleBecauseOfAStampFromTheFuture() async throws {
        let notificationCenter = NotificationCenter()
        let running = try reopenDatabase(notificationCenter: notificationCenter)
        try stampFileAWeekAhead(in: running)
        file.versionIdentifier = "file-v2"

        notificationCenter.post(name: .NSSystemClockDidChange, object: nil)
        let listing = await readFolder(database: running)

        #expect(listing.error == nil)
        #expect(running.itemMetadata(ocId: file.identifier)?.etag == "file-v2")
    }

    /// Store the file as written while the clock was a week ahead.
    private func stampFileAWeekAhead(in database: FilesDatabaseManager) throws {
        var stamped = try #require(database.itemMetadata(ocId: file.identifier))
        stamped.syncTime = Date(timeIntervalSinceNow: 7 * 24 * 60 * 60)
        database.addItemMetadata(stamped)
    }

    private func reopenDatabase(notificationCenter: NotificationCenter = .default) throws -> FilesDatabaseManager {
        let url = try #require(manager.databaseURL)
        return try FilesDatabaseManager(
            account: account,
            databaseDirectory: url.deletingLastPathComponent(),
            fileProviderDomainIdentifier: .init(url.deletingPathExtension().lastPathComponent),
            log: FileProviderLogMock(),
            defaults: DatabaseTestSuites.defaults,
            notificationCenter: notificationCenter
        )
    }

    @Test func aLastUsedDateUpdateLeavesAPendingConflictCopyAvailable() async {
        let copy = makePendingConflictCopy()
        let item = Item(
            metadata: copy,
            parentItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager
        )
        let (updated, error) = await item.modify(
            itemTarget: item,
            baseVersion: item.itemVersion,
            changedFields: .lastUsedDate,
            contents: nil,
            dbManager: manager
        )

        #expect(error == nil)
        #expect(updated?.metadata == copy)
        #expect(manager.itemMetadata(ocId: copy.ocId) == copy)
        #expect(remote.uploadOperationCount == 0)
    }

    @Test func aPendingConflictCopyRefusesRemoteMovesAndFetches() async {
        var copy = makePendingConflictCopy()
        copy.permissions = "GWNV"
        manager.addItemMetadata(copy)
        let item = Item(
            metadata: copy,
            parentItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager
        )
        #expect(item.capabilities.isDisjoint(with: [.allowsRenaming, .allowsReparenting]))

        let (renamed, renameError) = await item.modify(
            itemTarget: item,
            baseVersion: item.itemVersion,
            changedFields: [.filename, .parentItemIdentifier],
            contents: nil,
            dbManager: manager
        )
        #expect(renamed == nil)
        #expect(renameError != nil)
        let (url, fetched, fetchError) = await item.fetchContents(dbManager: manager)
        #expect(url == nil)
        #expect(fetched == nil)
        #expect(fetchError != nil)
        #expect(remote.downloadOperationCount == 0)
        #expect(manager.itemMetadata(ocId: copy.ocId) == copy)
    }

    private func makePendingConflictCopy() -> SendableItemMetadata {
        var copy = SendableItemMetadata(ocId: "pending-copy", fileName: "file (conflicted copy).txt", account: account)
        copy.serverUrl = folder.remotePath
        copy.status = Status.uploadConflictCopy.rawValue
        copy.uploaded = false
        copy.downloaded = true
        manager.addItemMetadata(copy)
        return copy
    }

    private static func makeConflictCopyOccupant(metadata: SendableItemMetadata, contents: Data, account: Account) -> MockRemoteItem {
        MockRemoteItem(
            identifier: "server-occupant",
            name: metadata.fileName,
            remotePath: metadata.remotePath(),
            data: contents,
            account: account.ncKitAccount,
            username: account.username,
            userId: account.id,
            serverUrl: account.serverUrl
        )
    }

    private func uploadEdit(
        metadata: SendableItemMetadata? = nil,
        contents: Data,
        modifiedAt: Date = Date(),
        targetMetadata: SendableItemMetadata? = nil,
        changedFields: NSFileProviderItemFields = [.contents, .contentModificationDate],
        options: NSFileProviderModifyItemOptions = [],
        database: FilesDatabaseManager? = nil,
        baseVersion: NSFileProviderItemVersion? = nil,
        usesChunks: Bool = false,
        progress: Progress = .init()
    ) async throws -> (Item?, Error?) {
        let manager = database ?? manager
        let metadata = try metadata ?? #require(manager.itemMetadata(ocId: file.identifier))
        let parent = manager.parentItemIdentifierFromMetadata(metadata) ?? .init(folder.identifier)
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
            changedFields: changedFields,
            contents: url,
            options: options,
            forcedChunkSize: usesChunks ? contents.count / 2 : nil,
            progress: progress,
            dbManager: manager
        )
    }

    /// Retry the edit with the stored metadata, as File Provider does after a retryable error, until it is accepted or `attempts` retries have failed.
    private func retryEdit(ocId: String, contents: Data, attempts: Int = 3) async throws -> (Item?, Error?) {
        var result: (Item?, Error?) = (nil, nil)
        for _ in 0 ..< attempts {
            let current = try #require(manager.itemMetadata(ocId: ocId))
            result = try await uploadEdit(metadata: current, contents: contents)
            guard (result.1 as? CocoaError)?.code == .fileWriteUnknown else { break }
        }
        return result
    }

    private func read(_ kind: ReadKind) async -> RemoteReadResult {
        switch kind {
            case .singleItem:
                await readFile()
            case .folderChanges, .folderMissingChild:
                await readFolder()
            case .folderPage:
                await Enumerator.readServerUrl(
                    folder.remotePath,
                    pageSettings: (page: nil, index: 0, size: 10),
                    account: account,
                    remoteInterface: remote,
                    dbManager: manager,
                    log: FileProviderLogMock()
                )
        }
    }

    private func readFile(database: FilesDatabaseManager? = nil) async -> RemoteReadResult {
        await Enumerator.readServerUrl(
            file.remotePath,
            account: account,
            remoteInterface: remote,
            dbManager: database ?? manager,
            depth: .target,
            log: FileProviderLogMock()
        )
    }

    private func readFolder(database: FilesDatabaseManager? = nil) async -> RemoteReadResult {
        await Enumerator.readServerUrl(
            folder.remotePath,
            account: account,
            remoteInterface: remote,
            dbManager: database ?? manager,
            depth: .targetAndDirectChildren,
            log: FileProviderLogMock()
        )
    }

    private static let filesRootOcId = "files-root"

    ///
    /// A files root behind the webroot, holding `top.txt` and `folder/file.txt`, which the server changed since it was last listed.
    ///
    /// The rows are stored as the earlier listings left them through the DAV response parser: the directories visited and only `top.txt` downloaded, so a walk reaches `folder` by its visit alone. The server then answers with new etags for `file.txt` and every directory above it. The caller removes the responses for `servedURLs`.
    ///
    private static func changedFilesRoot(webroot: String) async throws -> (account: Account, manager: FilesDatabaseManager, remote: NextcloudKit, folderURL: URL, servedURLs: [URL]) {
        let origin = "https://\(UUID().uuidString.lowercased()).example.invalid"
        let account = Account(user: "login", id: "user-id", serverUrl: origin + webroot, password: "test")
        let filesRootPath = webroot + Account.webDavFilesUrlSuffix + account.id
        let rootURL = try #require(URL(string: account.davFilesUrl))
        let folderURL = try #require(URL(string: origin + "/instance/nextcloud" + Account.webDavFilesUrlSuffix + account.id + "/folder"))

        func serve(_ version: String) {
            MockHTTPURLProtocol.setResponse(for: rootURL, statusCode: 207, body: multistatus([
                (filesRootPath + "/", filesRootOcId, "root-\(version)", true),
                (filesRootPath + "/folder/", "folder", "folder-\(version)", true),
                (filesRootPath + "/top.txt", "top", "top-v1", false)
            ]))
            MockHTTPURLProtocol.setResponse(for: folderURL, statusCode: 207, body: multistatus([
                (folderURL.path + "/", "folder", "folder-\(version)", true),
                (folderURL.path + "/file.txt", "file", "file-\(version)", false)
            ]))
        }

        serve("v1")
        let remote = makeParsingRemote(for: account)
        let manager = DatabaseTestSuites.makeManager(account: account)
        for url in [rootURL, folderURL] {
            let listing = await remote.enumerate(remotePath: url.absoluteString, depth: .targetAndDirectChildren, account: account)
            try #require(listing.error == .success)
            for file in listing.files {
                var metadata = file.toItemMetadata()
                metadata.downloaded = metadata.ocId == "top"
                metadata.visitedDirectory = metadata.directory
                metadata.syncTime = Date(timeIntervalSinceNow: -120)
                manager.addItemMetadata(metadata)
            }
        }
        serve("v2")

        return (account, manager, remote, folderURL, [rootURL, folderURL])
    }

    /// NextcloudKit with a session for the account whose requests the mock protocol answers, so listings pass the DAV response parser.
    private static func makeParsingRemote(for account: Account) -> NextcloudKit {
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

    private static func multistatus(_ responses: [(href: String, ocId: String, etag: String, directory: Bool)], extraProperties: String = "") -> Data {
        let elements = responses.map { response in
            """
            <d:response>
              <d:href>\(response.href)</d:href>
              <d:propstat>
                <d:prop>
                  <oc:id>\(response.ocId)</oc:id>
                  <oc:fileid>\(response.ocId)</oc:fileid>
                  <d:getetag>"\(response.etag)"</d:getetag>
                  <d:getlastmodified>Tue, 01 Dec 2026 10:00:00 GMT</d:getlastmodified>
                  <d:resourcetype>\(response.directory ? "<d:collection/>" : "")</d:resourcetype>
                  \(extraProperties)
                </d:prop>
                <d:status>HTTP/1.1 200 OK</d:status>
              </d:propstat>
            </d:response>
            """
        }
        return Data("""
        <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:nc="http://nextcloud.org/ns">
        \(elements.joined(separator: "\n"))
        </d:multistatus>
        """.utf8)
    }

    @Test(arguments: FirstConflictCopyAttempt.allCases)
    func interruptedFirstConflictCopyCannotCreateAgain(outcome: FirstConflictCopyAttempt) async throws {
        let contents = Data("Pending local edit".utf8)
        let cancelledBeforeWrite = outcome == .chunkStagingCancellation
        let usesChunks = outcome == .unconfirmedChunkAssembly || outcome == .chunkStagingCancellation
        let occupantContents = outcome == .liveNameCollision ? Data("Unrelated remote file".utf8) : contents
        let copy = makePendingConflictCopy()

        let occupant = Self.makeConflictCopyOccupant(metadata: copy, contents: occupantContents, account: account)
        if !cancelledBeforeWrite,
           outcome != .unconfirmedChunkAssembly,
           outcome != .ambiguousServerResponse,
           outcome != .timeoutWithoutCommit
        {
            occupant.parent = folder
            folder.children.append(occupant)
        }

        if outcome == .abandonedAfterServerMove {
            let started = try manager.beginContentUpload(
                ocId: copy.ocId,
                destinationURL: copy.remotePath(),
                baseVersion: Data(copy.etag.utf8)
            )
            let active = try #require(started)
            #expect(active.isUpload)
            #expect(active.uploadRecovery?.isConflictCopyStaging == true)
            _ = try manager.markUploadDestinationStarted(active, at: active.remotePath())
            let (_, _, error) = await remote.move(
                remotePathSource: copy.remotePath(),
                remotePathDestination: folder.remotePath + "/moved-copy.txt",
                account: account
            )
            try #require(error == .success)
        }

        let reopened = try reopenDatabase()
        let pending = try #require(reopened.itemMetadata(ocId: copy.ocId))
        if outcome == .ambiguousServerResponse || outcome == .unconfirmedChunkAssembly {
            let folderPath = folder.remotePath
            remote.uploadHandler = { [weak remote, account] in
                guard let parent = remote?.item(remotePath: folderPath, account: account.ncKitAccount) else { return }
                let accepted = Self.makeConflictCopyOccupant(metadata: copy, contents: contents, account: account)
                accepted.parent = parent
                parent.children.append(accepted)
            }
            remote.uploadError = outcome == .unconfirmedChunkAssembly
                ? .errorChunkMoveFile
                : NKError(statusCode: 500, fallbackDescription: "PUT response failed")
        } else if outcome == .timeoutWithoutCommit {
            remote.uploadError = NKError(error: URLError(.timedOut))
        } else if outcome == .chunkStagingCancellation {
            remote.chunkPreparationError = NKError(error: URLError(.cancelled))
        }
        let (reported, firstError) = try await uploadEdit(
            metadata: pending,
            contents: contents,
            modifiedAt: Date(),
            database: reopened,
            usesChunks: usesChunks
        )
        #expect(reported == nil)
        #expect(firstError != nil)
        if outcome == .timeoutWithoutCommit {
            #expect((firstError as? NSFileProviderError)?.code == .cannotSynchronize)
        }
        if outcome == .ambiguousServerResponse {
            #expect(remote.lastUploadIfNoneMatchHeader == "*")
            #expect(reopened.itemMetadata(ocId: copy.ocId)?.awaitsUploadVerification == true)
            let movedPath = folder.remotePath + "/moved-copy.txt"
            let (_, _, moveError) = await remote.move(
                remotePathSource: copy.remotePath(),
                remotePathDestination: movedPath,
                account: account
            )
            try #require(moveError == .success)
            #expect(remote.item(remotePath: movedPath, account: account.ncKitAccount)?.identifier == occupant.identifier)
        }
        remote.uploadError = nil
        remote.uploadHandler = nil
        remote.chunkPreparationError = nil
        if cancelledBeforeWrite {
            #expect(remote.uploadOperationCount == 0)
            #expect(reopened.itemMetadata(ocId: copy.ocId)?.uploadRecovery == nil)
        }

        let anchor = Enumerator.syncAnchor(at: anchorDate, storeIdentity: manager.storeIdentity)
        let scan = try MockChangeObserver(enumerator: makeEnumerator(.workingSet))
        try await scan.enumerateChanges(from: anchor)
        let retry = try #require(reopened.itemMetadata(ocId: copy.ocId))
        remote.uploadIdentifierOverride = "new-conflict-copy"
        let (completed, error) = try await uploadEdit(
            metadata: retry,
            contents: contents,
            modifiedAt: Date(),
            database: reopened,
            usesChunks: usesChunks
        )

        if outcome == .liveNameCollision {
            #expect(retry.remotePath() != copy.remotePath())
            #expect(error == nil)
            #expect(completed?.itemIdentifier.rawValue == "new-conflict-copy")
            #expect(remote.lastUploadIfNoneMatchHeader == "*")
            #expect(remote.uploadOperationCount == 2)
            #expect(folder.children.count == 3)
        } else if cancelledBeforeWrite {
            #expect(retry.remotePath() == copy.remotePath())
            #expect(error == nil)
            #expect(completed?.itemIdentifier.rawValue == "new-conflict-copy")
            if usesChunks {
                #expect(remote.lastChunkedUploadOverwrite == false)
            } else {
                #expect(remote.lastUploadIfNoneMatchHeader == "*")
            }
            #expect(remote.uploadOperationCount == 1)
            #expect(folder.children.count == 2)
        } else {
            #expect(retry.remotePath() == copy.remotePath())
            #expect(retry.awaitsUploadVerification)
            #expect(!retry.deleted)
            #expect(completed == nil)
            #expect((error as? NSFileProviderError)?.code == .cannotSynchronize)
            #expect(remote.uploadOperationCount == (outcome == .abandonedAfterServerMove ? 0 : 1))
            #expect(folder.children.count == (outcome == .timeoutWithoutCommit ? 1 : 2))
        }
        if outcome == .timeoutWithoutCommit {
            let item = Item(
                metadata: retry,
                parentItemIdentifier: .init(folder.identifier),
                account: account,
                remoteInterface: remote,
                dbManager: reopened
            )
            let uploadError = try #require(item.uploadingError as NSError?)
            #expect(uploadError.localizedDescription.contains("copy this file to a local folder that isn't synced"))
            #expect(uploadError.localizedRecoverySuggestion?.contains("already exists on the server") == true)
            #expect((error as NSError?) == uploadError)
            #expect(item.isDownloaded)
            #expect(!item.isUploading)
            #expect(item.userInfo?["displayEvict"] as? Bool == false)
            let parent = try #require(reopened.itemMetadata(ocId: folder.identifier))
            #expect(!reopened.evictableDescendantFileIdentifiers(directoryMetadata: parent).contains(item.itemIdentifier))
            #expect(remote.item(remotePath: copy.remotePath(), account: account.ncKitAccount) == nil)
        }
        if outcome == .ambiguousServerResponse {
            #expect(remote.item(remotePath: copy.remotePath(), account: account.ncKitAccount) == nil)
        }
        let retainedOccupant = folder.children.first { $0.identifier == occupant.identifier }
        let createdNoRemoteItem = cancelledBeforeWrite || outcome == .timeoutWithoutCommit
        #expect(retainedOccupant?.data == (createdNoRemoteItem ? nil : occupantContents))
    }

    @Test func conflictCopyCanRetryWhenTheProcessExitedDuringStaging() async throws {
        let bytes = Data("Local conflict copy".utf8)
        let copy = makePendingConflictCopy()

        let attempt = try manager.beginContentUpload(
            ocId: copy.ocId,
            destinationURL: copy.remotePath(),
            baseVersion: Data(copy.etag.utf8)
        )
        let started = try #require(attempt)
        #expect(started.isUpload)
        #expect(remote.uploadOperationCount == 0)

        let reopened = try reopenDatabase()
        let staged = try #require(reopened.itemMetadata(ocId: copy.ocId))
        remote.uploadIdentifierOverride = "accepted-copy"
        let (completed, error) = try await uploadEdit(metadata: staged, contents: bytes, modifiedAt: Date(), database: reopened)

        #expect(error == nil)
        #expect(completed?.itemIdentifier.rawValue == "accepted-copy")
        #expect(remote.lastUploadIfNoneMatchHeader == "*")
        #expect(remote.uploadOperationCount == 1)
        #expect(folder.children.first { $0.identifier == "accepted-copy" }?.data == bytes)
        #expect(reopened.itemMetadata(ocId: copy.ocId)?.deleted == true)
    }

    @Test func independentlyPublishedConflictCopyLeavesTheLocalEditPending() async throws {
        let contents = Data("Pending local edit".utf8)
        let copy = makePendingConflictCopy()
        let copyPath = copy.remotePath()
        let destination = folder.remotePath + "/moved-copy.txt"
        let acceptedId = "accepted-before-receipt"
        remote.uploadIdentifierOverride = acceptedId
        remote.uploadCompletionHandler = { [weak remote, account, manager] in
            guard let remote else { return }
            let (_, _, moveError) = await remote.move(
                remotePathSource: copyPath,
                remotePathDestination: destination,
                account: account
            )
            #expect(moveError == .success)
            let read = await Enumerator.readServerUrl(
                destination,
                account: account,
                remoteInterface: remote,
                dbManager: manager,
                depth: .target,
                log: FileProviderLogMock()
            )
            #expect(read.error == nil)
        }
        defer { remote.uploadCompletionHandler = nil }

        let (reported, firstError) = try await uploadEdit(metadata: copy, contents: contents, modifiedAt: Date())
        #expect(reported == nil)
        #expect(firstError != nil)
        let pending = try #require(manager.itemMetadata(ocId: copy.ocId))
        #expect(pending.uploadRecovery?.conflictCopyReceipt?.ocId == acceptedId)
        let item = Item(
            metadata: pending,
            parentItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager
        )
        #expect(item.isDownloaded)
        #expect(!item.isUploading)
        #expect((item.uploadingError as? NSFileProviderError)?.code == .cannotSynchronize)

        remote.uploadCompletionHandler = nil
        let (completed, error) = try await uploadEdit(metadata: pending, contents: contents, modifiedAt: Date())
        #expect(completed == nil)
        #expect((error as? NSFileProviderError)?.code == .cannotSynchronize)
        #expect(manager.itemMetadata(ocId: copy.ocId) == pending)
        #expect(manager.itemMetadata(ocId: acceptedId)?.remotePath() == destination)
        #expect(remote.item(remotePath: destination, account: account.ncKitAccount)?.data == contents)
        #expect(remote.uploadOperationCount == 1)
    }

    @Test(arguments: AmbiguousSupersedingCopyEdit.allCases)
    func conflictCopyRecognizesAnotherAcceptedEditAfterTheResponseFailed(outcome: AmbiguousSupersedingCopyEdit) async throws {
        let contents = Data("First local edit".utf8)
        let acceptedWithoutResponse = Data("Second local edit".utf8)
        let newerContents = Data("Third local edit".utf8)
        let copy = makePendingConflictCopy()

        let copyPath = copy.remotePath()
        let acceptedId = "accepted-copy"
        remote.uploadIdentifierOverride = acceptedId
        try manager.setItemMetadataWriteFailureForTesting(true, ocId: acceptedId)
        let (reported, firstError) = try await uploadEdit(metadata: copy, contents: contents, modifiedAt: Date())
        try manager.setItemMetadataWriteFailureForTesting(false)
        try #require(reported == nil)
        try #require(firstError != nil)
        let first = try #require(manager.itemMetadata(ocId: copy.ocId))
        try #require(first.uploadRecovery?.conflictCopyReceipt?.ocId == acceptedId)
        try #require(first.acceptedUploadDigest != nil)

        remote.enforceUploadIfMatch = true
        let originalETag = try #require(remote.item(remotePath: copyPath, account: account.ncKitAccount)?.versionIdentifier)
        let differentServerContents = Data("Unrelated server edit".utf8)
        remote.uploadHandler = { [weak remote, account] in
            guard let remote, let accepted = remote.item(remotePath: copyPath, account: account.ncKitAccount) else { return }
            #expect(remote.lastUploadIfMatchHeader == "\"\(accepted.versionIdentifier)\"")
            if outcome.committed {
                accepted.data = acceptedWithoutResponse
                accepted.versionIdentifier = "accepted-before-error"
            } else if outcome == .differentServerEdit {
                accepted.data = differentServerContents
                accepted.versionIdentifier = "another-client-etag"
            }
            let statusCode = switch outcome {
                case .rejected: 412
                case .committedWithUnavailableResponse: 503
                default: 500
            }
            remote.uploadError = NKError(statusCode: statusCode, fallbackDescription: "PUT response failed")
        }
        defer { remote.uploadHandler = nil }
        let (secondReported, secondError) = try await uploadEdit(metadata: first, contents: acceptedWithoutResponse, modifiedAt: Date())
        remote.uploadHandler = nil
        remote.uploadError = nil
        try #require(secondReported == nil)
        try #require(secondError != nil)
        try #require(remote.uploadOperationCount == 2)
        let reopened = try reopenDatabase()
        let second = try #require(reopened.itemMetadata(ocId: copy.ocId))
        #expect(second.uploadRecovery?.conflictCopyReceipt?.digest == first.acceptedUploadDigest)
        #expect((second.uploadRecovery?.conflictCopyReceipt?.attemptedDigest != nil) == (outcome != .rejected))
        let (completed, error) = try await uploadEdit(
            metadata: second,
            contents: newerContents,
            modifiedAt: Date(),
            database: reopened
        )
        if outcome == .differentServerEdit {
            #expect(completed == nil)
            #expect((error as? CocoaError)?.code == .fileWriteUnknown)
            #expect(remote.uploadOperationCount == 2)
            #expect(remote.item(remotePath: copyPath, account: account.ncKitAccount)?.data == differentServerContents)
        } else {
            #expect(error == nil)
            #expect(completed?.itemIdentifier.rawValue == acceptedId)
            #expect(remote.uploadOperationCount == 3)
            let currentETag = outcome.committed ? "accepted-before-error" : originalETag
            #expect(remote.lastUploadIfMatchHeader == "\"\(currentETag)\"")
            #expect(remote.item(remotePath: copyPath, account: account.ncKitAccount)?.data == newerContents)
        }
    }

    @Test(arguments: [false, true])
    func conflictCopyWithoutUploadETagDoesNotReadBackContents(usesChunks: Bool) async throws {
        let copy = makePendingConflictCopy()
        let contents = Data("Local conflict copy".utf8)
        let acceptedID = "accepted-copy"
        remote.uploadIdentifierOverride = acceptedID
        remote.omitUploadETag = true

        let (reported, error) = try await uploadEdit(
            metadata: copy,
            contents: contents,
            modifiedAt: Date(),
            usesChunks: usesChunks
        )

        #expect(reported == nil)
        #expect((error as? NSFileProviderError)?.code == .cannotSynchronize)
        #expect(remote.downloadOperationCount == 0)
        #expect(remote.item(remotePath: copy.remotePath(), account: account.ncKitAccount)?.data == contents)
        let listing = await readFolder()
        #expect(listing.error == nil)
        let pending = try #require(manager.itemMetadata(ocId: copy.ocId))
        #expect(pending.hasPendingUpload)
        #expect(pending.requiresExplicitConflictCopyRecovery)
        #expect(pending.uploadRecovery?.conflictCopyReceipt?.ocId == acceptedID)
        #expect(manager.itemMetadata(ocId: acceptedID) == nil)

        let (retried, retryError) = try await uploadEdit(metadata: pending, contents: contents, modifiedAt: Date())

        #expect(retried == nil)
        #expect((retryError as? NSFileProviderError)?.code == .cannotSynchronize)
        #expect(remote.uploadOperationCount == 1)
        #expect(remote.downloadOperationCount == 0)
    }

    @Test(arguments: ConflictCopyReadback.allCases)
    func acceptedConflictCopyIsNotCreatedAgain(outcome: ConflictCopyReadback) async throws {
        let isMissingIdentity = outcome == .missingIdentityWithETag
        var original = try #require(manager.itemMetadata(ocId: file.identifier))
        if isMissingIdentity {
            original.permissions = "GW"
            manager.addItemMetadata(original)
        }
        let started = try #require(try manager.beginContentUpload(ocId: original.ocId, destinationURL: original.remotePath(), baseVersion: Data(original.etag.utf8)))
        _ = try #require(manager.recordUploadFailure(
            started,
            errorDescription: "The original server item was replaced.",
            staleLockToken: nil,
            awaitingReconciliation: true
        ))
        let replacementData = Data("Unrelated server replacement".utf8)
        file.identifier = "replacement"
        file.versionIdentifier = "replacement-etag"
        file.data = replacementData
        let anchor = Enumerator.syncAnchor(at: anchorDate, storeIdentity: manager.storeIdentity)
        let firstScan = try MockChangeObserver(enumerator: makeEnumerator(.workingSet))
        try await firstScan.enumerateChanges(from: anchor)
        let copy = try #require(manager.itemMetadata(ocId: original.ocId))
        try #require(copy.isPendingConflictCopy)

        let edit = Data("The pending local edit".utf8)
        let acceptedID = "accepted-copy"
        remote.uploadIdentifierOverride = acceptedID
        if !isMissingIdentity {
            try manager.setItemMetadataWriteFailureForTesting(true, ocId: acceptedID)
        }
        if isMissingIdentity {
            remote.uploadResponseOcId = ""
        }
        let (reported, error) = try await uploadEdit(
            metadata: copy,
            contents: edit,
            modifiedAt: Date(),
            targetMetadata: original
        )
        try manager.setItemMetadataWriteFailureForTesting(false)

        let accepted = try #require(folder.children.first { $0.remotePath == copy.remotePath() })
        #expect(accepted.identifier == acceptedID)
        #expect(accepted.data == edit)
        #expect(remote.lastUploadIfNoneMatchHeader == "*")
        #expect(reported == nil)
        #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        let pending = try #require(manager.itemMetadata(ocId: copy.ocId))
        #expect(pending.awaitsUploadVerification)

        var oldNameOccupant: MockRemoteItem?
        var movedCopyDestination: MockRemoteItem?
        if outcome == .movedCopy || outcome == .movedCopyWithCachedIdentity {
            let root = try #require(folder.parent)
            let destination = MockRemoteItem(
                identifier: "unvisited-receipt-destination",
                name: "unvisited-receipt-destination",
                remotePath: root.remotePath + "/unvisited-receipt-destination",
                directory: true,
                account: account.ncKitAccount,
                username: account.username,
                userId: account.id,
                serverUrl: account.serverUrl
            )
            destination.parent = root
            root.children.append(destination)
            movedCopyDestination = destination
            let (_, _, moveError) = await remote.move(
                remotePathSource: copy.remotePath(),
                remotePathDestination: destination.remotePath + "/moved-edit.txt",
                account: account
            )
            try #require(moveError == .success)

            let occupant = MockRemoteItem(
                identifier: "new-copy-name-occupant",
                name: copy.fileName,
                remotePath: copy.remotePath(),
                data: replacementData,
                account: account.ncKitAccount,
                username: account.username,
                userId: account.id,
                serverUrl: account.serverUrl
            )
            occupant.parent = folder
            folder.children.append(occupant)
            oldNameOccupant = occupant

            let directRead = await Enumerator.readServerUrl(
                accepted.remotePath,
                account: account,
                remoteInterface: remote,
                dbManager: manager,
                depth: .target,
                log: FileProviderLogMock()
            )
            #expect(directRead.error == .staleRemoteRead)
            #expect(manager.itemMetadata(ocId: acceptedID) == nil)
            if outcome == .movedCopyWithCachedIdentity {
                let cachedCopy = accepted.toItemMetadata(account: account)
                manager.addItemMetadata(cachedCopy)
                let otherEdit = try #require(try manager.beginContentUpload(ocId: cachedCopy.ocId, destinationURL: cachedCopy.remotePath(), baseVersion: Data(cachedCopy.etag.utf8)))
                _ = try #require(manager.recordUploadFailure(
                    otherEdit,
                    errorDescription: "The cached server item has its own pending edit.",
                    staleLockToken: nil
                ))
            }
        }

        let secondScan = try MockChangeObserver(enumerator: makeEnumerator(.workingSet))
        try await secondScan.enumerateChanges(from: anchor)
        if let movedCopyDestination {
            if outcome == .movedCopy {
                let unobservedCopy = try #require(manager.itemMetadata(ocId: copy.ocId))
                #expect(unobservedCopy.remotePath() == copy.remotePath())
                #expect(unobservedCopy.session == pending.session)
                #expect(manager.itemMetadata(ocId: acceptedID) == nil)
            }

            let destinationItems = try MockEnumerationObserver(enumerator: makeEnumerator(.init(movedCopyDestination.identifier)))
            try await destinationItems.enumerateItems()
            let listedId = outcome == .movedCopy ? copy.ocId : acceptedID
            #expect(destinationItems.items.contains { $0.itemIdentifier.rawValue == listedId })

            if outcome == .movedCopy {
                let sourceItems = try MockEnumerationObserver(enumerator: makeEnumerator(.init(folder.identifier)))
                try await sourceItems.enumerateItems()
                #expect(sourceItems.items.contains { $0.itemIdentifier.rawValue == oldNameOccupant?.identifier })
            }
        }
        let reopened = try reopenDatabase()
        let persisted = try #require(reopened.itemMetadata(ocId: copy.ocId))
        if outcome == .movedCopy {
            #expect(persisted.remotePath() == accepted.remotePath)
            #expect(persisted.session != pending.session)
            #expect(persisted.awaitsUploadVerification)
            #expect(reopened.itemMetadata(ocId: acceptedID) == nil)
            #expect(reopened.itemMetadata(ocId: "new-copy-name-occupant")?.remotePath() == copy.remotePath())
        } else {
            #expect(persisted.remotePath() == copy.remotePath())
            #expect(persisted.session == pending.session)
        }

        remote.downloadError = nil
        remote.uploadIdentifierOverride = "duplicate-copy"
        if outcome == .movedCopy {
            let downloadsBeforeRetry = remote.downloadOperationCount
            let (staleCopy, error) = try await uploadEdit(
                metadata: pending,
                contents: edit,
                modifiedAt: Date(),
                database: reopened
            )
            #expect(staleCopy == nil)
            #expect((error as? CocoaError)?.code == .fileWriteUnknown)
            #expect(remote.downloadOperationCount == downloadsBeforeRetry)
            #expect(remote.uploadOperationCount == 1)
        }
        let acceptedETag = accepted.versionIdentifier
        let editedServerBytes = Data("Different server contents".utf8)
        if outcome == .replacedIdentity {
            accepted.identifier = "different-item"
        } else if outcome == .changedServerContents {
            accepted.data = editedServerBytes
            accepted.versionIdentifier = "remote-edit"
        }
        let newParentPath = account.davFilesUrl + "/relocated-folder"
        let pendingItem = Item(
            metadata: persisted,
            parentItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: reopened
        )
        if outcome == .movedParent {
            remote.downloadCompletionHandler = { [weak remote, account, parentPath = folder.remotePath] in
                guard let remote else { return }
                let (_, _, moveError) = await remote.move(
                    remotePathSource: parentPath,
                    remotePathDestination: newParentPath,
                    account: account
                )
                #expect(moveError == .success)
                let read = await Enumerator.readServerUrl(
                    account.davFilesUrl,
                    account: account,
                    remoteInterface: remote,
                    dbManager: reopened,
                    log: FileProviderLogMock()
                )
                #expect(read.error == nil)
                #expect(reopened.itemMetadata(ocId: copy.ocId)?.serverUrl == newParentPath)
            }
        } else if outcome == .reopened {
            remote.downloadCompletionHandler = {
                let error = await pendingItem.delete(dbManager: reopened)
                #expect((error as? NSFileProviderError)?.code == .cannotSynchronize)
                #expect(reopened.itemMetadata(ocId: copy.ocId)?.awaitsUploadVerification == true)
            }
        }

        defer { remote.downloadCompletionHandler = nil }
        let (retried, retryError) = try await uploadEdit(
            metadata: persisted,
            contents: edit,
            modifiedAt: Date(),
            targetMetadata: original,
            database: reopened
        )
        remote.downloadCompletionHandler = nil

        switch outcome {
            case .reopened, .movedCopy:
                #expect(retryError == nil)
                #expect(retried?.itemIdentifier.rawValue == acceptedID)
                #expect(retried?.metadata.etag == acceptedETag)
                #expect(reopened.itemMetadata(ocId: acceptedID)?.uploaded == true)
            case .replacedIdentity, .changedServerContents, .missingIdentityWithETag, .movedParent, .movedCopyWithCachedIdentity:
                #expect(retried == nil)
                if outcome == .movedCopyWithCachedIdentity {
                    #expect((retryError as? NSFileProviderError)?.code == .cannotSynchronize)
                } else {
                    #expect((retryError as? CocoaError)?.code == .fileWriteUnknown)
                }
                #expect(reopened.itemMetadata(ocId: copy.ocId)?.awaitsUploadVerification == true)
                #expect(reopened.itemMetadata(ocId: accepted.identifier)?.uploaded != true)
        }
        if outcome == .movedParent {
            let moved = try #require(reopened.itemMetadata(ocId: copy.ocId))
            let (completed, error) = try await uploadEdit(metadata: moved, contents: edit, modifiedAt: Date(), database: reopened)
            #expect(error == nil)
            #expect(completed?.itemIdentifier.rawValue == acceptedID)
            #expect(completed?.metadata.serverUrl == newParentPath)
        }
        if outcome == .movedCopy {
            #expect(retried?.metadata.remotePath() == accepted.remotePath)
            #expect(retried?.parentItemIdentifier.rawValue == "unvisited-receipt-destination")
        } else if outcome == .movedCopyWithCachedIdentity {
            let cachedCopy = try #require(reopened.itemMetadata(ocId: acceptedID))
            #expect(cachedCopy.remotePath() == accepted.remotePath)
            #expect(cachedCopy.status == Status.uploadError.rawValue)
            #expect(cachedCopy.hasPendingUpload)
        }
        if isMissingIdentity {
            #expect(persisted.permissions == "GW")
            #expect(pendingItem.capabilities.contains(.allowsDeleting))
            #expect(!pendingItem.capabilities.contains(.allowsTrashing))
            #expect(remote.downloadOperationCount == 0)
            let discardError = await pendingItem.delete(dbManager: reopened)
            #expect(discardError == nil)
            #expect(reopened.itemMetadata(ocId: copy.ocId)?.deleted == true)
            #expect(remote.lastDeleteRemotePath == nil)
            let folderItems = try MockEnumerationObserver(enumerator: makeEnumerator(.init(folder.identifier)))
            try await folderItems.enumerateItems()
            #expect(folderItems.items.contains { $0.itemIdentifier.rawValue == acceptedID })
            #expect(reopened.itemMetadata(ocId: acceptedID)?.uploaded == true)
        }
        if let oldNameOccupant {
            #expect(oldNameOccupant.data == replacementData)
        }
        #expect(accepted.data == (outcome == .changedServerContents ? editedServerBytes : edit))
        #expect(remote.uploadOperationCount == 1)
        #expect(folder.children.count == 2)
        #expect(file.data == replacementData)
    }

    private func makeEnumerator(_ identifier: NSFileProviderItemIdentifier) throws -> Enumerator {
        try Enumerator(
            enumeratedItemIdentifier: identifier,
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            log: FileProviderLogMock()
        )
    }
}
