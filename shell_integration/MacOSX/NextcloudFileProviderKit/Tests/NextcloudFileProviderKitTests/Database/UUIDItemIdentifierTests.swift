//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing

extension DatabaseTestSuites {
    ///
    /// Coverage for domains which mint their own item identifiers: every server item gets one when it is first stored and keeps it across listings and moves.
    ///
    @Suite("UUID item identifiers")
    struct UUIDItemIdentifierTests {
        let manager = DatabaseTestSuites.makeManager(identifierScheme: .uuid)
        let account = DatabaseTestSuites.account
        let filesUrl = DatabaseTestSuites.account.davFilesUrl

        func folder(_ ocId: String, _ fileName: String, at serverUrl: String) -> SendableItemMetadata {
            var metadata = DatabaseTestSuites.makeFile(ocId: ocId, fileName: fileName, serverUrl: serverUrl)
            metadata.directory = true
            return metadata
        }

        func storedIdentifiers(ocId: String) throws -> [String] {
            try manager.writer.read { db in
                try String.fetchAll(db, sql: "SELECT itemIdentifier FROM itemMetadata WHERE ocId = ?", arguments: [ocId])
            }
        }

        func list(_ folder: SendableItemMetadata, _ children: [SendableItemMetadata]) -> ChangeSet? {
            manager.depth1ReadUpdateItemMetadatas(account: account.ncKitAccount, serverUrl: folder.serverUrl + "/" + folder.fileName, updatedMetadatas: [folder] + children, keepExistingDownloadState: true)
        }

        @Test func aListingIdentifiesEveryNewItemByANewUUIDAndKeepsItOnTheNextListing() throws {
            let parent = folder("parent", "parent", at: filesUrl)
            let child = DatabaseTestSuites.makeFile(ocId: "child", fileName: "child.txt", serverUrl: filesUrl + "/parent")

            let first = try #require(list(parent, [child]))
            let minted = try #require(manager.itemMetadata(ocId: "child")?.itemIdentifier)
            #expect(UUID(uuidString: minted) != nil)
            #expect(first.created.contains { $0.itemIdentifier == minted }, "The system must receive the minted identifier.")
            #expect(try UUID(uuidString: #require(manager.itemMetadata(ocId: "parent")?.itemIdentifier)) != nil)

            _ = list(parent, [child])

            #expect(try storedIdentifiers(ocId: "child") == [minted])
        }

        @Test func aMovedItemKeepsItsIdentifier() throws {
            let source = folder("source", "source", at: filesUrl)
            let destination = folder("destination", "destination", at: filesUrl)
            _ = list(source, [DatabaseTestSuites.makeFile(ocId: "moved", fileName: "moved.txt", serverUrl: filesUrl + "/source")])
            let minted = try #require(manager.itemMetadata(ocId: "moved")?.itemIdentifier)

            _ = list(destination, [DatabaseTestSuites.makeFile(ocId: "moved", fileName: "moved.txt", serverUrl: filesUrl + "/destination")])

            #expect(try storedIdentifiers(ocId: "moved") == [minted])
            #expect(manager.itemMetadata(NSFileProviderItemIdentifier(minted))?.serverUrl == filesUrl + "/destination")
        }

        @Test func aPageIdentifiesNewItemsAndKeepsTheirIdentifiers() throws {
            let child = DatabaseTestSuites.makeFile(ocId: "paged", fileName: "paged.txt")

            let first = try #require(manager.persistPaginatedMetadata(target: nil, children: [child]))
            let minted = try #require(first.first?.itemIdentifier)
            #expect(UUID(uuidString: minted) != nil)

            let second = try #require(manager.persistPaginatedMetadata(target: nil, children: [child]))
            #expect(second.first?.itemIdentifier == minted)
            #expect(try storedIdentifiers(ocId: "paged") == [minted])
        }

        @Test func aReadOfOneItemIdentifiesItAndKeepsItsIdentifier() async throws {
            let item = DatabaseTestSuites.makeFile(ocId: "read", fileName: "read.txt")

            let first = try await manager.reconcileItemMetadataFromRemoteRead(item, readStartedAt: Date(), isCancelled: { false })
            #expect(UUID(uuidString: first.metadata.itemIdentifier) != nil)

            let second = try await manager.reconcileItemMetadataFromRemoteRead(item, readStartedAt: Date(), isCancelled: { false })
            #expect(second.metadata.itemIdentifier == first.metadata.itemIdentifier)
        }

        @Test func anItemTheExtensionCreatedIsIdentifiedOnceAndAStoredOneKeepsItsIdentifier() throws {
            let created = try #require(manager.resolvingItemIdentifier(of: DatabaseTestSuites.makeFile(ocId: "created", fileName: "created.txt")))
            #expect(UUID(uuidString: created.itemIdentifier) != nil)

            var stored = DatabaseTestSuites.makeFile(ocId: "stored", fileName: "stored.txt")
            stored.itemIdentifier = "kept"
            try manager.insertForTesting(stored)
            #expect(manager.resolvingItemIdentifier(of: DatabaseTestSuites.makeFile(ocId: "stored", fileName: "stored.txt"))?.itemIdentifier == "kept")
        }

        @Test func containersAndLocalLockFilesKeepTheIdentifiersTheSystemKnows() {
            let root = DatabaseTestSuites.makeFile(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue, fileName: "")
            var lockFile = DatabaseTestSuites.makeFile(ocId: "template", fileName: "~$document.docx")
            lockFile.isLockFileOfLocalOrigin = true

            #expect(manager.resolvingItemIdentifier(of: root)?.itemIdentifier == NSFileProviderItemIdentifier.rootContainer.rawValue)
            #expect(manager.resolvingItemIdentifier(of: lockFile)?.itemIdentifier == "template")
        }

        @Test func aDomainIdentifiedByOcIdKeepsUsingOcIds() {
            let ocIdManager = DatabaseTestSuites.makeManager()
            let parent = folder("parent", "parent", at: filesUrl)
            let child = DatabaseTestSuites.makeFile(ocId: "child", fileName: "child.txt", serverUrl: filesUrl + "/parent")

            _ = ocIdManager.depth1ReadUpdateItemMetadatas(account: account.ncKitAccount, serverUrl: filesUrl + "/parent", updatedMetadatas: [parent, child], keepExistingDownloadState: true)

            #expect(ocIdManager.itemMetadata(ocId: "child")?.itemIdentifier == "child")
            #expect(ocIdManager.resolvingItemIdentifier(of: DatabaseTestSuites.makeFile(ocId: "new", fileName: "new.txt"))?.itemIdentifier == "new")
        }
    }
}
