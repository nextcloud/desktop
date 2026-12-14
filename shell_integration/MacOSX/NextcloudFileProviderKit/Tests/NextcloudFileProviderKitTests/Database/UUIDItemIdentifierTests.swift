//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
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

        func list(
            _ folder: SendableItemMetadata,
            _ children: [SendableItemMetadata],
            keptElsewhere: Set<String> = [],
            storedAtListingStart: (time: Date, paths: [String: String])? = nil,
            in manager: FilesDatabaseManager? = nil
        ) -> ChangeSet? {
            (manager ?? self.manager).depth1ReadUpdateItemMetadatas(
                account: account.ncKitAccount,
                serverUrl: folder.serverUrl + "/" + folder.fileName,
                updatedMetadatas: [folder] + children,
                keepExistingDownloadState: true,
                keptElsewhere: keptElsewhere,
                storedAtListingStart: storedAtListingStart
            )
        }

        /// The server conversion of one item shared into several folders, the same on every listing.
        func shared(_ fileName: String = "shared.png", in folder: String) -> SendableItemMetadata {
            var metadata = DatabaseTestSuites.makeFile(ocId: "shared", fileName: fileName, serverUrl: filesUrl + "/" + folder)
            metadata.uploaded = true
            metadata.date = Date(timeIntervalSinceReferenceDate: 0)
            return metadata
        }

        /// The identifier of the row of `ocId` stored in `folder`.
        func identifier(of ocId: String, in folder: String) -> String? {
            try? manager.writer.read { db in
                try String.fetchOne(db, sql: "SELECT itemIdentifier FROM itemMetadata WHERE ocId = ? AND serverUrl = ?", arguments: [ocId, filesUrl + "/" + folder])
            }
        }

        /// The item mounted in `/a` and `/b`, each mount with a row of its own.
        func mountTwice() throws -> (a: String, b: String) {
            _ = list(folder("a", "a", at: filesUrl), [shared(in: "a")])
            let a = try #require(identifier(of: "shared", in: "a"))
            _ = list(folder("b", "b", at: filesUrl), [shared(in: "b")], keptElsewhere: [a])
            return try (a, #require(identifier(of: "shared", in: "b")))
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

        @Test func anItemTheExtensionCreatedDoesNotTakeTheRowOfAnotherMount() throws {
            _ = list(folder("a", "a", at: filesUrl), [shared(in: "a")])
            let first = try #require(identifier(of: "shared", in: "a"))

            let created = try #require(manager.resolvingItemIdentifier(of: shared(in: "b")))
            manager.addItemMetadata(created)

            #expect(created.itemIdentifier != first)
            #expect(UUID(uuidString: created.itemIdentifier) != nil)
            #expect(identifier(of: "shared", in: "a") == first)
            #expect(identifier(of: "shared", in: "b") == created.itemIdentifier)
        }

        @Test func containersAndLocalLockFilesKeepTheIdentifiersTheSystemKnows() {
            let root = DatabaseTestSuites.makeFile(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue, fileName: "")
            var lockFile = DatabaseTestSuites.makeFile(ocId: "template", fileName: "~$document.docx")
            lockFile.isLockFileOfLocalOrigin = true

            #expect(manager.resolvingItemIdentifier(of: root)?.itemIdentifier == NSFileProviderItemIdentifier.rootContainer.rawValue)
            #expect(manager.resolvingItemIdentifier(of: lockFile)?.itemIdentifier == "template")
        }

        @Test func anItemListedAtASecondPathWhileTheFirstIsStillListedGetsARowOfItsOwn() throws {
            _ = list(folder("a", "a", at: filesUrl), [shared(in: "a")])
            let first = try #require(identifier(of: "shared", in: "a"))

            let mounted = try #require(list(folder("b", "b", at: filesUrl), [shared(in: "b")], keptElsewhere: [first]))

            let second = try #require(mounted.created.first { $0.ocId == "shared" }?.itemIdentifier)
            #expect(second != first)
            #expect(UUID(uuidString: second) != nil)
            #expect(!mounted.updated.contains { $0.ocId == "shared" }, "The first mount must not move.")
            #expect(manager.itemMetadata(NSFileProviderItemIdentifier(first))?.serverUrl == filesUrl + "/a")
        }

        @Test func twoMountsKeepTheirRowsAcrossListings() throws {
            let (a, b) = try mountTwice()

            let relistedA = try #require(list(folder("a", "a", at: filesUrl), [shared(in: "a")], keptElsewhere: [b]))
            let relistedB = try #require(list(folder("b", "b", at: filesUrl), [shared(in: "b")], keptElsewhere: [a]))

            #expect(try Set(storedIdentifiers(ocId: "shared")) == [a, b])
            #expect(identifier(of: "shared", in: "a") == a)
            #expect(identifier(of: "shared", in: "b") == b)
            for changes in [relistedA, relistedB] {
                #expect(!changes.createdAndUpdated.contains { $0.ocId == "shared" })
                #expect(changes.deleted.isEmpty)
            }
        }

        @Test func aMountTheServerNoLongerListsIsTheOnlyRowDeleted() throws {
            let (a, b) = try mountTwice()

            let unshared = try #require(list(folder("b", "b", at: filesUrl), []))

            #expect(unshared.deleted.map(\.itemIdentifier) == [b])
            #expect(manager.itemMetadata(NSFileProviderItemIdentifier(b))?.deleted == true)
            #expect(manager.itemMetadata(NSFileProviderItemIdentifier(a))?.deleted == false)
        }

        @Test func aMovedMountTakesItsOwnRowAndLeavesTheOtherMountInPlace() throws {
            let (a, b) = try mountTwice()

            let moved = try #require(list(folder("c", "c", at: filesUrl), [shared(in: "c")], keptElsewhere: [a]))

            #expect(moved.createdAndUpdated.filter { $0.ocId == "shared" }.map(\.itemIdentifier) == [b])
            #expect(manager.itemMetadata(NSFileProviderItemIdentifier(b))?.serverUrl == filesUrl + "/c")
            #expect(manager.itemMetadata(NSFileProviderItemIdentifier(a))?.serverUrl == filesUrl + "/a")
        }

        @Test func aMoveTakesALiveRowBeforeADeletedOne() throws {
            let (a, b) = try mountTwice()
            _ = list(folder("b", "b", at: filesUrl), [])

            _ = list(folder("c", "c", at: filesUrl), [shared(in: "c")])

            #expect(manager.itemMetadata(NSFileProviderItemIdentifier(a))?.serverUrl == filesUrl + "/c")
            #expect(manager.itemMetadata(NSFileProviderItemIdentifier(b))?.deleted == true)
        }

        @Test func twoMountsInOneFolderGetARowEachAndKeepThem() throws {
            let parent = folder("a", "a", at: filesUrl)

            _ = list(parent, [shared("first.png", in: "a"), shared("second.png", in: "a")])
            let identifiers = try Dictionary(uniqueKeysWithValues: manager.writer.read { db in
                try Row.fetchAll(db, sql: "SELECT fileName, itemIdentifier FROM itemMetadata WHERE ocId = 'shared'").map { ($0[0] as String, $0[1] as String) }
            })
            #expect(identifiers.count == 2)
            #expect(Set(identifiers.values).count == 2)

            let relisted = try #require(list(parent, [shared("second.png", in: "a"), shared("first.png", in: "a")]))

            #expect(!relisted.createdAndUpdated.contains { $0.ocId == "shared" })
            for (fileName, itemIdentifier) in identifiers {
                #expect(manager.itemMetadata(NSFileProviderItemIdentifier(itemIdentifier))?.fileName == fileName)
            }
        }

        @Test func aPageWithAnItemAtTwoPathsStoresBothMounts() throws {
            let saved = try #require(manager.persistPaginatedMetadata(target: nil, children: [shared("first.png", in: "a"), shared("second.png", in: "a")]))

            #expect(Set(saved.map(\.itemIdentifier)).count == 2)
            #expect(try storedIdentifiers(ocId: "shared").count == 2)
        }

        @Test func aPageDoesNotTakeARowStillListedElsewhere() throws {
            _ = list(folder("a", "a", at: filesUrl), [shared(in: "a")])
            let first = try #require(identifier(of: "shared", in: "a"))

            let saved = try #require(manager.persistPaginatedMetadata(target: nil, children: [shared(in: "b")], keptElsewhere: [first]))

            #expect(saved.first?.itemIdentifier != first)
            #expect(identifier(of: "shared", in: "a") == first)
        }

        @Test func aReadOfOneItemDoesNotTakeARowStillListedElsewhere() async throws {
            _ = list(folder("a", "a", at: filesUrl), [shared(in: "a")])
            let first = try #require(identifier(of: "shared", in: "a"))

            let read = try await manager.reconcileItemMetadataFromRemoteRead(shared(in: "b"), readStartedAt: Date(), keptElsewhere: [first], isCancelled: { false })

            #expect(read.metadata.itemIdentifier != first)
            #expect(identifier(of: "shared", in: "a") == first)
        }

        /// The row in `/a` stands for one another listing wrote after this one found no live row of the item.
        @Test func aPageDoesNotTakeALiveRowWrittenElsewhereAfterTheCheck() throws {
            _ = list(folder("a", "a", at: filesUrl), [shared(in: "a")])
            let first = try #require(identifier(of: "shared", in: "a"))

            let saved = try #require(manager.persistPaginatedMetadata(target: nil, children: [shared(in: "b")], listedWithoutStoredRow: ["shared"]))

            #expect(saved.first?.itemIdentifier != first)
            #expect(identifier(of: "shared", in: "a") == first)
            #expect(identifier(of: "shared", in: "b") == saved.first?.itemIdentifier)
        }

        /// The row in `/a` stands for one another listing wrote after this read found no live row of the item.
        @Test func aReadOfOneItemDoesNotTakeALiveRowWrittenElsewhereAfterTheCheck() async throws {
            _ = list(folder("a", "a", at: filesUrl), [shared(in: "a")])
            let first = try #require(identifier(of: "shared", in: "a"))

            let read = try await manager.reconcileItemMetadataFromRemoteRead(shared(in: "b"), readStartedAt: Date(), listedWithoutStoredRow: ["shared"], isCancelled: { false })

            #expect(read.metadata.itemIdentifier != first)
            #expect(identifier(of: "shared", in: "a") == first)
            #expect(identifier(of: "shared", in: "b") == read.metadata.itemIdentifier)
        }

        @Test func aListingRequestedBeforeAnotherWriteMovedItsItemWritesNothing() throws {
            _ = list(folder("parent", "parent", at: filesUrl), [DatabaseTestSuites.makeFile(ocId: "x", fileName: "x.txt", serverUrl: filesUrl + "/parent")])
            let minted = try #require(identifier(of: "x", in: "parent"))
            let storedAtListingStart = (time: Date(), paths: manager.remotePathsStored(atOrDirectlyBelow: filesUrl + "/parent") ?? [:])
            #expect(storedAtListingStart.paths[minted] == filesUrl + "/parent/x.txt")
            _ = list(folder("other", "other", at: filesUrl), [DatabaseTestSuites.makeFile(ocId: "x", fileName: "x.txt", serverUrl: filesUrl + "/other")])

            let stale = list(
                folder("parent", "parent", at: filesUrl),
                [DatabaseTestSuites.makeFile(ocId: "x", fileName: "x.txt", serverUrl: filesUrl + "/parent")],
                storedAtListingStart: storedAtListingStart
            )

            #expect(stale == nil)
            #expect(manager.itemMetadata(NSFileProviderItemIdentifier(minted))?.serverUrl == filesUrl + "/other")
        }

        @Test func aDomainIdentifiedByOcIdKeepsOneRowPerItem() {
            let ocIdManager = DatabaseTestSuites.makeManager()
            _ = list(folder("a", "a", at: filesUrl), [shared(in: "a")], in: ocIdManager)

            _ = list(folder("b", "b", at: filesUrl), [shared(in: "b")], keptElsewhere: ["shared"], in: ocIdManager)

            #expect(ocIdManager.itemMetadatas(account: account.ncKitAccount).filter { $0.ocId == "shared" }.map(\.serverUrl) == [filesUrl + "/b"])
            #expect(list(folder("a", "a", at: filesUrl), [shared("first.png", in: "a"), shared("second.png", in: "a")], in: ocIdManager) == nil)
            #expect(ocIdManager.persistPaginatedMetadata(target: nil, children: [shared("first.png", in: "a"), shared("second.png", in: "a")]) == nil)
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
