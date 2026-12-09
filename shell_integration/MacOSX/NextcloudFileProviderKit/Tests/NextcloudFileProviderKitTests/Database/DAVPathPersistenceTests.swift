//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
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

    @Test func legacyDAVPathsMigrateWithoutLosingLocalState() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let identity = try writeLegacyStore()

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
        #expect(storedFile.serverUrl == "files:/" + Self.folderName)
        #expect(storedFile.normalizedServerUrl.utf8.elementsEqual(("files:/" + Self.folderName).precomposedStringWithCanonicalMapping.utf8))
        #expect(storedFile.path == "filesPath:/" + Self.folderName + "/")
        #expect(folder.serverUrl == Self.currentAccount.davFilesUrl)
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
        #expect(stored.path == "filesPath:/" + Self.folderName + "/")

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

    @Test(arguments: Container.allCases)
    func enumerationReadsExistingItemsAtTheCurrentDAVBase(container: Container) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try writeLegacyStore()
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
        _ = try writeLegacyStore()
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

    private func writeLegacyStore() throws -> String {
        let oldAccount = Self.oldAccount
        let oldParent = oldAccount.davFilesUrl + "/" + Self.folderName
        var folder = DatabaseTestSuites.makeFile(
            ocId: Self.folderId,
            fileName: Self.folderName,
            account: oldAccount
        )
        folder.path = oldAccount.davFilesUrl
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
        return try FilesDatabaseManager.writeVersionOneStoreForTesting(
            at: directory.appendingPathComponent(domain.rawValue).appendingPathExtension(DatabaseSchema.fileExtension),
            metadata: [folder, file]
        )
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
