//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import Testing
import TestInterface

@Suite("DAV account changes in the metadata database")
struct LegacyDAVAccountTests {
    enum AccountChange: CaseIterable {
        case serverURL
        case backendUserID
        case login
        case unchanged

        func applying(to account: Account) -> Account {
            Account(
                user: self == .login ? "new-login" : account.username,
                id: self == .backendUserID ? "new-alice-id" : account.id,
                serverUrl: self == .serverURL ? "https://current.example.com" : account.serverUrl,
                password: account.password
            )
        }
    }

    enum DownloadInterruption: CaseIterable {
        case beforeRequest
        case oldRootReturns404
        case cancelledAfterAccountChange
    }

    private struct PausedDAVResponse {
        let requestStarted: AsyncStream<Void>
        let releaseResponse: AsyncStream<Void>.Continuation

        init(remote: MockRemoteInterface) {
            let (requestStarted, started) = AsyncStream<Void>.makeStream()
            let (released, releaseResponse) = AsyncStream<Void>.makeStream()
            self.requestStarted = requestStarted
            self.releaseResponse = releaseResponse
            remote.enumerateHandler = {
                started.yield(())
                started.finish()
                var iterator = released.makeAsyncIterator()
                _ = await iterator.next()
            }
        }
    }

    private static let previousAccount = Account(
        user: "alice",
        id: "alice-id",
        serverUrl: "https://previous.example.com",
        password: "password"
    )

    private let domain = NSFileProviderDomainIdentifier("dav-account-change-\(UUID().uuidString)")
    private let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(domain.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    @Test(arguments: AccountChange.allCases, [false, true])
    func lockTokenFollowsDAVUserAcrossURLChanges(change: AccountChange, liveReplacement: Bool) throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let previous = Self.previousAccount
        let current = change.applying(to: previous)
        var file = DatabaseTestSuites.makeFile(ocId: "locked-report", fileName: "Report.txt", account: previous)
        file.lock = true
        file.lockOwner = previous.id
        file.lockOwnerType = NKLockType.token.rawValue
        file.lockToken = "saved-dav-lock"
        file.permissions = "W"
        file.status = Status.uploading.rawValue
        file.session = "interrupted-upload"

        let manager = try openDatabase(account: previous)
        manager.addItemMetadata(file)
        try #require(manager.itemMetadata(ocId: file.ocId)?.lockToken == file.lockToken)

        let currentManager = if liveReplacement {
            try manager.replacingDAVAccount(with: current)
        } else {
            try openDatabase(account: current)
        }

        let saved = try #require(currentManager.itemMetadata(ocId: file.ocId))
        let preservesToken = change == .unchanged || change == .serverURL
        let interruptsTransfer = change != .unchanged || liveReplacement
        #expect(saved.remotePath() == current.davFilesUrl + "/" + file.fileName)
        #expect(saved.lockToken == (preservesToken ? file.lockToken : nil))
        #expect(saved.status == (interruptsTransfer ? Status.uploadError.rawValue : file.status))
        #expect(saved.session == (interruptsTransfer ? "" : file.session))
        let item = Item(
            metadata: saved,
            parentItemIdentifier: .rootContainer,
            account: current,
            remoteInterface: MockRemoteInterface(account: current),
            dbManager: currentManager
        )
        #expect(item.capabilities.contains(.allowsWriting) == preservesToken)
    }

    @Test
    func reopeningWithDifferentJSONFormattingKeepsStoreIdentity() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = Self.previousAccount
        let manager = try openDatabase(account: account)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        let binding = try encoder.encode(account.davAccountIdentity.serializedFields)
        try manager.writer.write { db in
            try db.execute(sql: "UPDATE storeIdentity SET accountBinding = ?", arguments: [binding])
        }

        let reopened = try openDatabase(account: account)

        #expect(reopened.storeIdentity == manager.storeIdentity)
    }

    @Test
    func replacingPasswordResetsInterruptedTransfersWithoutChangingStoreIdentity() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let previous = Self.previousAccount
        let newCredentials = Account(
            user: previous.username,
            id: previous.id,
            serverUrl: previous.serverUrl,
            password: "new-password"
        )
        let manager = try openDatabase(account: previous)
        let transfers: [(before: Status, after: Status, hasAttempt: Bool)] = [
            (.inDownload, .normal, false),
            (.downloading, .normal, false),
            (.uploading, .uploadError, true),
            (.inUpload, .inUpload, false),
            (.uploadConflictCopy, .uploadConflictCopy, true)
        ]
        for (before, _, hasAttempt) in transfers {
            var item = DatabaseTestSuites.makeFile(
                ocId: "item-\(before.rawValue)",
                fileName: "File \(before.rawValue).txt",
                account: previous
            )
            item.status = before.rawValue
            item.session = hasAttempt ? "upload-attempt" : nil
            manager.addItemMetadata(item)
        }

        let replacement = try manager.replacingDAVAccount(with: newCredentials)

        #expect(replacement.storeIdentity == manager.storeIdentity)
        for (before, after, hasAttempt) in transfers {
            let item = try #require(replacement.itemMetadata(ocId: "item-\(before.rawValue)"))
            #expect(item.status == after.rawValue)
            #expect(item.session == (hasAttempt ? "" : nil))
        }
    }

    @Test(arguments: [true, false])
    func replacingPasswordPreservesUploadRecoveryButRevokesTheInterruptedAttempt(verificationPending: Bool) throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let previous = Self.previousAccount
        let current = Account(davAccountIdentity: previous.davAccountIdentity, password: "new-password")
        let manager = try openDatabase(account: previous)
        var item = DatabaseTestSuites.makeFile(ocId: "accepted-edit", fileName: "Edited.txt", account: previous)
        item.etag = "server-version"
        let baseVersion = Data(item.etag.utf8)
        manager.addItemMetadata(item)
        let accepted = try #require(try manager.beginContentUpload(
            ocId: item.ocId,
            destinationURL: item.remotePath(),
            baseVersion: baseVersion
        ))
        let digest = String(repeating: "a", count: 64)
        let relocationID = UUID()
        let location = UploadRecovery.Location(
            filename: item.fileName,
            parentIdentifier: NSFileProviderItemIdentifier.rootContainer.rawValue,
            changesFilename: true,
            changesParent: false,
            relocationIdentifier: relocationID
        )
        let recovery: UploadRecovery = verificationPending
            ? .verification(digest: digest, location: location)
            : .conflict(needsRefresh: false)
        let pending = try #require(manager.recordUploadFailure(
            accepted,
            errorDescription: "Upload requires recovery",
            staleLockToken: nil,
            serverVersionConflict: !verificationPending,
            recovery: recovery
        ))
        let verificationSession = try #require(pending.session)
        let interrupted = try #require(try manager.beginContentUpload(
            ocId: item.ocId,
            destinationURL: item.remotePath(),
            baseVersion: baseVersion,
            replacingVerificationSession: verificationPending ? verificationSession : nil
        ))
        try #require(interrupted.status == Status.uploading.rawValue)

        let replacement = try manager.replacingDAVAccount(with: current)
        let resumed = try #require(replacement.itemMetadata(ocId: item.ocId))
        #expect(replacement === manager)
        #expect(resumed.status == Status.uploadError.rawValue)
        #expect(resumed.acceptedUploadDigest == (verificationPending ? digest : nil))
        #expect(resumed.uploadRecovery?.acceptedLocation?.relocationIdentifier == (verificationPending ? relocationID : nil))
        #expect(resumed.uploadRecovery?.conflictNeedsRefresh == (verificationPending ? nil : false))
        #expect(resumed.session != interrupted.session)
        #expect(throws: NSFileProviderError(.cannotSynchronize)) {
            _ = try replacement.recordSuccessfulUpload(
                interrupted,
                uploadedOcId: item.ocId,
                etag: "stale-attempt",
                modificationDate: item.date,
                size: item.size
            )
        }
        let freshAttempt: SendableItemMetadata
        if verificationPending {
            freshAttempt = resumed
        } else {
            freshAttempt = try #require(try replacement.beginContentUpload(
                ocId: item.ocId,
                destinationURL: item.remotePath(),
                baseVersion: baseVersion
            ))
        }
        let completed = try replacement.recordSuccessfulUpload(
            freshAttempt,
            uploadedOcId: item.ocId,
            etag: "verified-edit",
            modificationDate: item.date,
            size: item.size
        )
        #expect(completed.etag == "verified-edit")
        #expect(completed.status == Status.normal.rawValue)
        #expect(completed.acceptedUploadDigest == nil)
    }

    @Test(arguments: [AccountChange.serverURL, .backendUserID])
    func previousManagerCannotSaveADAVResponseAfterDAVAccountChange(change: AccountChange) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let previous = Self.previousAccount
        let current = change.applying(to: previous)
        var file = DatabaseTestSuites.makeFile(
            ocId: "materialized-file",
            fileName: "Report.txt",
            account: previous
        )
        file.downloaded = true
        file.keepDownloaded = true
        let previousManager = try openDatabase(account: previous)
        previousManager.addItemMetadata(file)
        try #require(previousManager.itemMetadata(ocId: file.ocId) != nil)

        let currentManager = try openDatabase(account: current)
        var delayedResponse = file
        delayedResponse.downloaded = false
        delayedResponse.keepDownloaded = false
        await #expect(throws: NSFileProviderError(.cannotSynchronize)) {
            _ = try await previousManager.reconcileItemMetadataFromRemoteRead(
                delayedResponse,
                requestedURL: delayedResponse.remotePath(),
                readStartedAt: Date(),
                isCancelled: { false }
            )
        }

        previousManager.addItemMetadata(delayedResponse)
        let retained = try #require(currentManager.itemMetadata(ocId: file.ocId))
        #expect(retained.remotePath() == current.davFilesUrl + "/" + file.fileName)
        #expect(retained.downloaded)
        #expect(retained.keepDownloaded)
    }

    @Test(arguments: [AccountChange.serverURL, .backendUserID], DownloadInterruption.allCases)
    func fetchPreservesItemWhenDAVAccountChanges(
        change: AccountChange,
        interruption: DownloadInterruption
    ) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let previous = Self.previousAccount
        let current = change.applying(to: previous)
        let previousManager = try openDatabase(account: previous)
        var file = DatabaseTestSuites.makeFile(
            ocId: "materialized-file",
            fileName: "Report.txt",
            account: previous
        )
        file.uploaded = true
        file.downloaded = true
        file.keepDownloaded = true
        previousManager.addItemMetadata(file)

        let remote = MockRemoteInterface(
            account: previous,
            rootItem: MockRemoteItem.rootItem(account: previous)
        )
        let item = try await Item.lookupItemAndFindParentIdentifier(
            identifier: .init(file.ocId),
            account: previous,
            remoteInterface: remote,
            dbManager: previousManager,
            log: FileProviderLogMock()
        )
        let (started, notifyStarted) = AsyncStream<Void>.makeStream()
        let (accountChanged, notifyAccountChanged) = AsyncStream<Void>.makeStream()
        let progress = Progress()
        let afterDownloadStarted = interruption != .beforeRequest
        if afterDownloadStarted {
            remote.downloadError = interruption == .cancelledAfterAccountChange
                ? NKError(error: URLError(.cancelled))
                : NKError(statusCode: 404, fallbackDescription: "The old DAV root has moved")
            remote.downloadHandler = {
                notifyStarted.yield(())
                notifyStarted.finish()
                var iterator = accountChanged.makeAsyncIterator()
                _ = await iterator.next()
            }
        }
        let inFlightFetch = afterDownloadStarted ? Task {
            await item.fetchContents(progress: progress, dbManager: previousManager)
        } : nil
        defer {
            notifyStarted.finish()
            notifyAccountChanged.finish()
            inFlightFetch?.cancel()
        }
        if afterDownloadStarted {
            try #require(try await nextTestValue(from: started) != nil)
        }
        let currentManager = try openDatabase(account: current)
        if interruption == .cancelledAfterAccountChange {
            progress.cancel()
        }
        notifyAccountChanged.finish()

        let (contents, fetched, error) = if let inFlightFetch {
            try await testTaskValue(of: inFlightFetch)
        } else {
            await item.fetchContents(dbManager: previousManager)
        }
        #expect(contents == nil)
        #expect(fetched == nil)
        if interruption == .cancelledAfterAccountChange {
            #expect((error as? CocoaError)?.code == .userCancelled)
        } else {
            #expect((error as? NSFileProviderError)?.code == .cannotSynchronize)
        }
        #expect(remote.downloadOperationCount == (afterDownloadStarted ? 1 : 0))
        #expect(remote.readOperationCount == 0)

        let retained = try #require(currentManager.itemMetadata(ocId: file.ocId))
        #expect(retained.remotePath() == current.davFilesUrl + "/" + file.fileName)
        #expect(!retained.deleted)
        #expect(retained.keepDownloaded)
        #expect(retained.downloaded == !afterDownloadStarted)
        #expect(retained.status == Status.normal.rawValue)

        let currentRoot = MockRemoteItem.rootItem(account: current)
        let serverFile = MockRemoteItem(
            identifier: file.ocId,
            versionIdentifier: "new-etag",
            name: file.fileName,
            remotePath: retained.remotePath(),
            data: Data("Current contents".utf8),
            account: current.ncKitAccount,
            username: current.username,
            userId: current.id,
            serverUrl: current.serverUrl
        )
        currentRoot.children = [serverFile]
        serverFile.parent = currentRoot
        let listing = await Enumerator.readServerUrl(
            current.davFilesUrl,
            remoteInterface: MockRemoteInterface(account: current, rootItem: currentRoot),
            dbManager: currentManager,
            depth: .targetAndDirectChildren,
            log: FileProviderLogMock()
        )
        #expect(listing.error == nil)
        let refreshed = try #require(currentManager.itemMetadata(ocId: file.ocId))
        #expect(refreshed.etag == serverFile.versionIdentifier)
        #expect(refreshed.keepDownloaded)
    }

    @Test(arguments: [AccountChange.serverURL, .backendUserID])
    func previousWorkingSetEnumeratorCannotReportAnEmptySnapshotAfterDAVAccountChange(change: AccountChange) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let previous = Self.previousAccount
        let previousManager = try openDatabase(account: previous)
        let (folder, remote) = cacheVisitedFolder(in: previousManager, account: previous)
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            remoteInterface: remote,
            dbManager: previousManager,
            log: FileProviderLogMock()
        )
        let currentManager = try openDatabase(account: change.applying(to: previous))

        let observer = MockEnumerationObserver(enumerator: enumerator)
        await #expect(throws: NSFileProviderError(.cannotSynchronize)) {
            try await observer.enumerateItems()
        }
        #expect(observer.items.isEmpty)
        #expect(observer.observedPages.isEmpty)
        #expect(remote.readOperationCount == 0)
        #expect(currentManager.itemMetadata(ocId: folder.ocId)?.visitedDirectory == true)
    }

    @Test(arguments: [AccountChange.serverURL, .backendUserID])
    func previousFolderEnumeratorCannotReportDeletionAfterDAVAccountChange(change: AccountChange) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let previous = Self.previousAccount
        let previousManager = try openDatabase(account: previous)
        let (folder, remote) = cacheVisitedFolder(in: previousManager, account: previous)
        remote.enumerateErrorBySuffix = ["/" + folder.fileName: NKError(statusCode: 404, fallbackDescription: "Missing folder")]
        let paused = PausedDAVResponse(remote: remote)
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(folder.ocId),
            remoteInterface: remote,
            dbManager: previousManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        let read = Task {
            do {
                try await observer.enumerateChanges()
                return nil as NSFileProviderError.Code?
            } catch let error as NSFileProviderError {
                return error.code
            } catch {
                Issue.record("Unexpected enumeration error: \(error)")
                return nil
            }
        }
        defer {
            read.cancel()
            paused.releaseResponse.finish()
        }
        try #require(try await nextTestValue(from: paused.requestStarted) != nil)
        let currentManager = try openDatabase(account: change.applying(to: previous))
        paused.releaseResponse.finish()

        #expect(try await testTaskValue(of: read) == .syncAnchorExpired)
        #expect(remote.readOperationCount == 1)
        #expect(observer.deletedItemIdentifiers.isEmpty)
        #expect(observer.finishes.isEmpty)
        #expect(currentManager.itemMetadata(ocId: folder.ocId)?.deleted == false)
    }

    @Test(arguments: [AccountChange.serverURL, .backendUserID])
    func previousSingleItemReadCannotReturnMetadataAfterDAVAccountChange(change: AccountChange) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let previous = Self.previousAccount
        let previousManager = try openDatabase(account: previous)
        let (folder, remote) = cacheVisitedFolder(in: previousManager, account: previous)
        let paused = PausedDAVResponse(remote: remote)
        let read = Task {
            await Enumerator.readServerUrl(
                folder.remotePath(),
                remoteInterface: remote,
                dbManager: previousManager,
                depth: .target,
                log: FileProviderLogMock()
            )
        }
        defer {
            read.cancel()
            paused.releaseResponse.finish()
        }
        try #require(try await nextTestValue(from: paused.requestStarted) != nil)
        let current = change.applying(to: previous)
        let currentManager = try openDatabase(account: current)
        paused.releaseResponse.finish()

        let result = try await testTaskValue(of: read)
        #expect(result.error == .davAccountChanged)
        #expect(result.metadatas == nil)
        #expect(result.changes == nil)
        #expect(remote.readOperationCount == 1)
        #expect(currentManager.itemMetadata(ocId: folder.ocId)?.remotePath() == current.davFilesUrl + "/" + folder.fileName)
    }

    private func cacheVisitedFolder(
        in manager: FilesDatabaseManager,
        account: Account
    ) -> (SendableItemMetadata, MockRemoteInterface) {
        let root = MockRemoteItem.rootItem(account: account)
        let folder = MockRemoteItem(
            identifier: "team-folder",
            name: "Team",
            remotePath: account.davFilesUrl + "/Team",
            directory: true,
            account: account.ncKitAccount,
            username: account.username,
            userId: account.id,
            serverUrl: account.serverUrl
        )
        root.children = [folder]
        folder.parent = root
        var metadata = folder.toItemMetadata(account: account)
        metadata.visitedDirectory = true
        manager.addItemMetadata(metadata)
        return (metadata, MockRemoteInterface(account: account, rootItem: root))
    }

    private func openDatabase(account: Account) throws -> FilesDatabaseManager {
        try FilesDatabaseManager(
            account: account,
            databaseDirectory: directory,
            fileProviderDomainIdentifier: domain,
            log: FileProviderLogMock(),
            pendingMaterializations: PendingMaterializationRegistry(),
            defaults: DatabaseTestSuites.defaults
        )
    }
}
