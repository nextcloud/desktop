//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import Testing
import TestInterface

@Suite("Persisted DAV paths")
struct DAVPathPersistenceTests {
    private static let oldAccount = Account(
        user: "old-login",
        id: "old-id",
        serverUrl: "https://old.example.com/cloud",
        password: "password"
    )
    private static let currentAccount = Account(
        user: "new-login",
        id: "new-id",
        serverUrl: "https://new.example.com/nextcloud",
        password: "password"
    )
    private static let folderId = "team-folder-id"
    private static let folderName = "Team Re\u{0301}ports"
    private static let fileId = "report-id"
    private static let fileName = "Report #1.txt"
    private static let storedETag = "old-version"
    private static let remoteETag = "new-version"

    enum Container: CaseIterable {
        case workingSet
        case folder

        var identifier: NSFileProviderItemIdentifier {
            switch self {
                case .workingSet: .workingSet
                case .folder: .init(DAVPathPersistenceTests.folderId)
            }
        }
    }

    enum AccountChange: CaseIterable {
        case server
        case userId

        var account: Account {
            let old = DAVPathPersistenceTests.oldAccount
            let current = DAVPathPersistenceTests.currentAccount
            return Account(
                user: old.username,
                id: self == .userId ? current.id : old.id,
                serverUrl: self == .server ? current.serverUrl : old.serverUrl,
                password: old.password
            )
        }
    }

    private let directory: URL
    private let domain = NSFileProviderDomainIdentifier("dav-paths-\(UUID().uuidString)")
    private let log = FileProviderLogMock()

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(domain.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    @Test func reopeningAtTheNewDAVBasePreservesLocalState() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let identity = try seedStoreAtOldDAVBase()

        let manager = try openManager()
        let folder = try #require(manager.itemMetadata(ocId: Self.folderId))
        let file = try #require(manager.itemMetadata(ocId: Self.fileId))
        let parentUrl = Self.currentAccount.davFilesUrl + "/" + Self.folderName
        let storedFolder = try #require(try manager.storedDAVPathsForTesting(ocId: Self.folderId))
        let storedFile = try #require(try manager.storedDAVPathsForTesting(ocId: Self.fileId))

        #expect(manager.storeIdentity != identity)
        let databaseURL = try #require(manager.databaseURL)
        #expect(StoreVersionGuard.recordedVersion(at: databaseURL) == StoreVersion.current)
        #expect(storedFolder.serverUrl == "files:")
        #expect(storedFolder.path == "files:/")
        #expect(storedFile.serverUrl == "files:/" + Self.folderName)
        #expect(storedFile.normalizedServerUrl.utf8.elementsEqual(("files:/" + Self.folderName).precomposedStringWithCanonicalMapping.utf8))
        #expect(storedFile.path == "files:/" + Self.folderName + "/")
        #expect(folder.serverUrl == Self.currentAccount.davFilesUrl)
        #expect(folder.path == Self.davPath(for: Self.currentAccount) + "/")
        #expect(folder.visitedDirectory)
        #expect(file.serverUrl == parentUrl)
        #expect(file.path == Self.davPath(for: Self.currentAccount) + "/" + Self.folderName + "/")
        #expect(file.account == Self.currentAccount.ncKitAccount)
        #expect(file.user == Self.currentAccount.username)
        #expect(file.userId == Self.currentAccount.id)
        #expect(file.urlBase == Self.currentAccount.serverUrl)
        #expect(file.downloaded)
        #expect(file.keepDownloaded)
        #expect(file.etag == Self.storedETag)
        #expect(!file.deleted)
        #expect(manager.itemMetadata(account: Self.currentAccount.ncKitAccount, locatedAtRemoteUrl: parentUrl + "/" + Self.fileName)?.ocId == Self.fileId)

        let reopened = try openManager()

        #expect(reopened.storeIdentity == manager.storeIdentity)
        #expect(reopened.itemMetadata(ocId: Self.fileId)?.remotePath() == file.remotePath())
        #expect(try reopened.storedDAVPathsForTesting(ocId: Self.fileId)?.serverUrl == storedFile.serverUrl)
    }

    @Test func findsTheFilesRootByItsStoredParentPath() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = Self.currentAccount
        let manager = try openManager()
        var root = DatabaseTestSuites.makeFile(
            ocId: "server-root",
            fileName: account.id,
            serverUrl: account.davFilesUrl,
            account: account
        )
        root.directory = true
        root.path = "/nextcloud/remote.php/dav/files/"
        manager.addItemMetadata(root)

        #expect(try manager.storedDAVPathsForTesting(ocId: root.ocId)?.path == "filesParent:")
        let found = try #require(manager.rootItemMetadata(account: account))
        #expect(found.ocId == root.ocId)
        #expect(found.path == root.path)
    }

    @Test(arguments: AccountChange.allCases)
    func newlyWrittenMetadataUsesTheDAVBaseOfTheNextOpen(change: AccountChange) throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = try openManager(account: Self.oldAccount)
        let oldParent = Self.oldAccount.davFilesUrl + "/" + Self.folderName
        var file = DatabaseTestSuites.makeFile(
            ocId: Self.fileId,
            fileName: Self.fileName,
            serverUrl: oldParent,
            account: Self.oldAccount
        )
        file.path = Self.davPath(for: Self.oldAccount) + "/" + Self.folderName + "/"
        file.etag = Self.storedETag
        original.addItemMetadata(file)
        let staleSession = "pending-old-account-deletion"
        try #require(original.createChangeDeliverySession(
            sessionId: staleSession,
            containerKey: NSFileProviderItemIdentifier.workingSet.rawValue,
            anchorKey: "old-anchor",
            finalAnchorRawValue: Data(),
            updated: [],
            deleted: [file],
            incomplete: false,
            hardRemoveDeleted: true
        ))

        let stored = try #require(try original.storedDAVPathsForTesting(ocId: Self.fileId))
        #expect(stored.serverUrl == "files:/" + Self.folderName)
        #expect(stored.path == "files:/" + Self.folderName + "/")

        let currentAccount = change.account
        let reopened = try openManager(account: currentAccount)

        #expect(reopened.storeIdentity != original.storeIdentity)
        #expect(reopened.isForCurrentDAVAccount())
        #expect(!original.isForCurrentDAVAccount())
        #expect(try reopened.changeDeliverySession(sessionId: staleSession) == nil)
        file.etag = "late-response"
        #expect(throws: NSFileProviderError(.cannotSynchronize)) {
            try original.write(durability: .full) { db in
                try original.insertItemMetadata(file, in: db)
            }
        }
        let reopenedFile = try #require(reopened.itemMetadata(ocId: Self.fileId))
        #expect(!reopenedFile.deleted)
        #expect(reopenedFile.etag == Self.storedETag)
        #expect(reopenedFile.remotePath() == currentAccount.davFilesUrl + "/" + Self.folderName + "/" + Self.fileName)
    }

    @Test(arguments: AccountChange.allCases)
    func pendingCreateKeepsItsProofAfterDAVRebind(change: AccountChange) throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldAccount = Self.oldAccount
        let original = try openManager(account: oldAccount)
        let relativePath = Self.folderName + "/" + Self.fileName
        let attempt = PendingCreateUploadRecord(
            account: oldAccount.ncKitAccount,
            itemIdentifier: "pending-create",
            remotePath: oldAccount.davFilesUrl + "/" + relativePath,
            checksum: "SHA256:proof",
            baseOcId: Self.fileId,
            baseEtag: Self.storedETag
        )
        let outsideFilesRoot = PendingCreateUploadRecord(
            account: oldAccount.ncKitAccount,
            itemIdentifier: "unmanaged-create",
            remotePath: oldAccount.davFilesUrl + "-sibling/" + Self.fileName,
            checksum: "SHA256:unmanaged"
        )
        try #require(original.recordPendingCreateUpload(attempt))
        try #require(original.recordPendingCreateUpload(outsideFilesRoot))

        let account = change.account
        let reopened = try openManager(account: account)
        let rebased = try #require(reopened.pendingCreateUpload(itemIdentifier: attempt.itemIdentifier))
        #expect(rebased.account == account.ncKitAccount)
        #expect(rebased.remotePath.utf8.elementsEqual((account.davFilesUrl + "/" + relativePath).utf8))
        #expect(rebased.attemptIdentifier == attempt.attemptIdentifier)
        #expect(rebased.startedAt == attempt.startedAt)
        #expect(rebased.checksum == attempt.checksum)
        #expect(rebased.baseOcId == attempt.baseOcId)
        #expect(rebased.baseEtag == attempt.baseEtag)
        let unmanaged = try #require(original.pendingCreateUpload(itemIdentifier: outsideFilesRoot.itemIdentifier))
        #expect(unmanaged.remotePath == outsideFilesRoot.remotePath)
        #expect(unmanaged.attemptIdentifier == outsideFilesRoot.attemptIdentifier)
    }

    @Test func rebindingKeepsBothAttemptsWhenTheDestinationAlreadyHasProof() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldAccount = Self.oldAccount
        let currentAccount = AccountChange.server.account
        let original = try openManager(account: oldAccount)
        let oldAttempt = PendingCreateUploadRecord(
            account: oldAccount.ncKitAccount,
            itemIdentifier: "shared-item-id",
            remotePath: oldAccount.davFilesUrl + "/" + Self.fileName,
            checksum: "SHA256:old"
        )
        let currentAttempt = PendingCreateUploadRecord(
            account: currentAccount.ncKitAccount,
            itemIdentifier: oldAttempt.itemIdentifier,
            remotePath: currentAccount.davFilesUrl + "/" + Self.fileName,
            checksum: "SHA256:current"
        )
        try #require(original.recordPendingCreateUpload(oldAttempt))
        try #require(original.recordPendingCreateUpload(currentAttempt))

        let reopened = try openManager(account: currentAccount)

        #expect(reopened.pendingCreateUpload(itemIdentifier: currentAttempt.itemIdentifier)?.attemptIdentifier == currentAttempt.attemptIdentifier)
        #expect(original.pendingCreateUpload(itemIdentifier: oldAttempt.itemIdentifier)?.attemptIdentifier == oldAttempt.attemptIdentifier)
    }

    @Test(arguments: AccountChange.allCases)
    func lostCreateReplyRecoversAfterDAVRebind(change: AccountChange) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let contents = directory.appendingPathComponent(Self.fileName)
        let contentsData = Data("contents of the committed file".utf8)
        try contentsData.write(to: contents)
        let identifier = NSFileProviderItemIdentifier(domain.rawValue + "-pending-create")
        let template = MockFileProviderItem(identifier: identifier, filename: Self.fileName, isUploaded: false)

        func create(using manager: FilesDatabaseManager, remote: MockRemoteInterface) async -> (Item?, Error?) {
            await Item.create(
                basedOn: template,
                contents: contents,
                account: manager.account,
                remoteInterface: remote,
                progress: Progress(),
                dbManager: manager,
                log: log
            )
        }

        let oldAccount = Self.oldAccount
        let previous = try openManager(account: oldAccount)
        let originalRemote = MockRemoteInterface(account: oldAccount, rootItem: .rootItem(account: oldAccount))
        originalRemote.uploadError = NKError(error: URLError(.networkConnectionLost))
        originalRemote.uploadHandler = { [weak originalRemote] in
            guard let root = originalRemote?.rootItem else { return }
            let committed = MockRemoteItem(
                identifier: Self.fileId,
                versionIdentifier: Self.remoteETag,
                name: Self.fileName,
                remotePath: root.remotePath + "/" + Self.fileName,
                data: contentsData,
                account: oldAccount.ncKitAccount,
                username: oldAccount.username,
                userId: oldAccount.id,
                serverUrl: oldAccount.serverUrl
            )
            committed.parent = root
            root.children = [committed]
        }

        let (failedItem, firstError) = await create(using: previous, remote: originalRemote)
        #expect(failedItem == nil)
        #expect((firstError as? NSFileProviderError)?.code == .serverUnreachable)
        #expect(originalRemote.uploadOperationCount == 1)
        let committed = try #require(originalRemote.rootItem?.children.first)
        let attempt = try #require(previous.pendingCreateUpload(itemIdentifier: identifier.rawValue))

        let account = change.account
        let root = MockRemoteItem.rootItem(account: account)
        committed.remotePath = root.remotePath + "/" + Self.fileName
        committed.account = account.ncKitAccount
        committed.userId = account.id
        committed.serverUrl = account.serverUrl
        committed.parent = root
        root.children = [committed]
        let remote = MockRemoteInterface(account: account, rootItem: root)
        remote.targetChecksumsByPath[committed.remotePath] = attempt.checksum
        let rebound = try openManager(account: account)

        let (recoveredItem, retryError) = await create(using: rebound, remote: remote)

        #expect(retryError == nil)
        #expect(recoveredItem?.itemIdentifier.rawValue == committed.identifier)
        #expect(remote.uploadOperationCount == 0)
        #expect(rebound.pendingCreateUpload(itemIdentifier: identifier.rawValue) == nil)
    }

    @Test(arguments: Container.allCases)
    func enumerationReadsExistingItemsAtTheCurrentDAVBase(container: Container) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try seedStoreAtOldDAVBase()
        let manager = try openManager()
        let remote = makeRemote()
        let rootUrl = Self.currentAccount.davFilesUrl
        let folderUrl = rootUrl + "/" + Self.folderName
        let expectedPaths = container == .workingSet ? [rootUrl, folderUrl] : [folderUrl]
        remote.enumerateCallHandler = { path, _, _, _, _, _, _, _ in
            #expect(expectedPaths.contains(path))
        }

        let observer = try await enumerate(container, manager: manager, remote: remote)

        #expect(remote.readOperationCount > 0)
        #expect(observer.changedItems.contains { $0.itemIdentifier.rawValue == Self.fileId })
        #expect(observer.deletedItemIdentifiers.isEmpty)
        let file = try #require(manager.itemMetadata(ocId: Self.fileId))
        #expect(file.etag == Self.remoteETag)
        #expect(!file.deleted)
        #expect(file.downloaded)
        #expect(file.keepDownloaded)
    }

    @Test(arguments: Container.allCases)
    func aMissingItemAtTheCurrentDAVBaseStillReportsDeletion(container: Container) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try seedStoreAtOldDAVBase()
        let manager = try openManager()
        let remote = MockRemoteInterface(account: Self.currentAccount, rootItem: .rootItem(account: Self.currentAccount))
        let rootUrl = Self.currentAccount.davFilesUrl
        let folderUrl = rootUrl + "/" + Self.folderName
        let expectedPaths = container == .workingSet ? [rootUrl] : [folderUrl, rootUrl]
        remote.enumerateCallHandler = { path, _, _, _, _, _, _, _ in
            #expect(expectedPaths.contains(path))
        }

        let observer = try await enumerate(container, manager: manager, remote: remote)

        #expect(remote.readOperationCount > 0)
        #expect(observer.deletedItemIdentifiers.contains(.init(Self.folderId)))
    }

    private func seedStoreAtOldDAVBase() throws -> String {
        let oldAccount = Self.oldAccount
        let oldParent = oldAccount.davFilesUrl + "/" + Self.folderName
        var folder = DatabaseTestSuites.makeFile(
            ocId: Self.folderId,
            fileName: Self.folderName,
            account: oldAccount
        )
        folder.path = Self.davPath(for: oldAccount) + "/"
        folder.directory = true
        folder.uploaded = true
        folder.visitedDirectory = true
        folder.etag = Self.storedETag
        var file = DatabaseTestSuites.makeFile(
            ocId: Self.fileId,
            fileName: Self.fileName,
            serverUrl: oldParent,
            account: oldAccount
        )
        file.path = Self.davPath(for: oldAccount) + "/" + Self.folderName + "/"
        file.downloaded = true
        file.uploaded = true
        file.keepDownloaded = true
        file.etag = Self.storedETag
        let manager = try openManager(account: oldAccount)
        try manager.insertForTesting(folder)
        try manager.insertForTesting(file)
        return manager.storeIdentity
    }

    private func openManager(account: Account = Self.currentAccount) throws -> FilesDatabaseManager {
        try FilesDatabaseManager(
            account: account,
            databaseDirectory: directory,
            fileProviderDomainIdentifier: domain,
            log: log,
            defaults: DatabaseTestSuites.defaults
        )
    }

    private static func davPath(for account: Account) -> String {
        URL(string: account.serverUrl)!.path + Account.webDavFilesUrlSuffix + account.id
    }

    private func makeRemote() -> MockRemoteInterface {
        let account = Self.currentAccount
        let root = MockRemoteItem.rootItem(account: account)
        let folder = MockRemoteItem(
            identifier: Self.folderId,
            versionIdentifier: Self.remoteETag,
            name: Self.folderName,
            remotePath: account.davFilesUrl + "/" + Self.folderName,
            directory: true,
            account: account.ncKitAccount,
            username: account.username,
            userId: account.id,
            serverUrl: account.serverUrl
        )
        let file = MockRemoteItem(
            identifier: Self.fileId,
            versionIdentifier: Self.remoteETag,
            name: Self.fileName,
            remotePath: folder.remotePath + "/" + Self.fileName,
            account: account.ncKitAccount,
            username: account.username,
            userId: account.id,
            serverUrl: account.serverUrl
        )
        root.children = [folder]
        folder.parent = root
        folder.children = [file]
        file.parent = folder
        return MockRemoteInterface(account: account, rootItem: root)
    }

    private func enumerate(
        _ container: Container,
        manager: FilesDatabaseManager,
        remote: MockRemoteInterface
    ) async throws -> MockChangeObserver {
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: container.identifier,
            account: Self.currentAccount,
            remoteInterface: remote,
            dbManager: manager,
            log: log
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        let anchor = Enumerator.syncAnchor(at: Date(timeIntervalSinceNow: -60), storeIdentity: manager.storeIdentity)
        try await observer.enumerateChanges(from: anchor)
        return observer
    }
}
