//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing
import TestInterface

extension DatabaseTestSuites {
    ///
    /// Coverage for rows whose item identifier differs from their server `ocId`: the system knows such an item only by its item identifier, so every identity handed to it and every lookup of the row must use that.
    ///
    @Suite("Item identifier routing")
    struct ItemIdentifierRoutingTests {
        let manager = DatabaseTestSuites.makeManager()

        /// A row identified by `local-<ocId>`.
        static func makeDistinct(ocId: String, fileName: String, serverUrl: String? = nil, directory: Bool = false) -> SendableItemMetadata {
            var metadata = DatabaseTestSuites.makeFile(ocId: ocId, fileName: fileName, serverUrl: serverUrl)
            metadata.directory = directory
            metadata.itemIdentifier = "local-" + ocId
            return metadata
        }

        @Test func lookupsByItemIdentifierAndByOcIdFindTheSameRow() throws {
            try manager.insertForTesting(Self.makeDistinct(ocId: "file", fileName: "file.txt"))

            #expect(manager.itemMetadata(NSFileProviderItemIdentifier("local-file"))?.ocId == "file")
            #expect(manager.itemMetadata(ocId: "file")?.itemIdentifier == "local-file")
            #expect(manager.itemMetadata(NSFileProviderItemIdentifier("file")) == nil, "The server identifier is not an item identifier.")
        }

        @Test func anOcIdLookupPrefersALiveRow() throws {
            var tombstone = Self.makeDistinct(ocId: "shared", fileName: "old.txt")
            tombstone.deleted = true
            var live = DatabaseTestSuites.makeFile(ocId: "shared", fileName: "new.txt")
            live.itemIdentifier = "local-live"
            try manager.insertForTesting(tombstone)
            try manager.insertForTesting(live)

            #expect(manager.itemMetadata(ocId: "shared")?.itemIdentifier == "local-live")
        }

        @Test func aParentIsIdentifiedByItsItemIdentifier() throws {
            try manager.insertForTesting(Self.makeDistinct(ocId: "folder", fileName: "Folder", directory: true))
            let file = Self.makeDistinct(ocId: "file", fileName: "file.txt", serverUrl: DatabaseTestSuites.account.davFilesUrl + "/Folder")
            try manager.insertForTesting(file)

            #expect(manager.parentItemIdentifierFromMetadata(file) == NSFileProviderItemIdentifier("local-folder"))
        }

        @Test func evictableDescendantsAreIdentifiedByTheirItemIdentifiers() throws {
            let folder = Self.makeDistinct(ocId: "folder", fileName: "Folder", directory: true)
            var file = Self.makeDistinct(ocId: "file", fileName: "file.txt", serverUrl: DatabaseTestSuites.account.davFilesUrl + "/Folder")
            file.downloaded = true
            try manager.insertForTesting(folder)
            try manager.insertForTesting(file)

            #expect(manager.evictableDescendantFileIdentifiers(directoryMetadata: folder) == [NSFileProviderItemIdentifier("local-file")])
        }

        @Test func renamingAndDeletingAddressTheRowByItemIdentifier() throws {
            try manager.insertForTesting(Self.makeDistinct(ocId: "file", fileName: "file.txt"))

            manager.renameItemMetadata(itemIdentifier: "local-file", newServerUrl: DatabaseTestSuites.account.davFilesUrl, newFileName: "renamed.txt")
            #expect(manager.itemMetadata(ocId: "file")?.fileName == "renamed.txt")

            #expect(manager.deleteItemMetadata(itemIdentifier: "local-file"))
            #expect(manager.itemMetadata(ocId: "file")?.deleted == true)
        }

        @Test func anotherRowAtTheLocationIsEvictedEvenWithTheSameOcId() throws {
            try manager.insertForTesting(Self.makeDistinct(ocId: "same", fileName: "file.txt"))
            var incoming = DatabaseTestSuites.makeFile(ocId: "same", fileName: "file.txt")
            incoming.itemIdentifier = "local-incoming"

            manager.addItemMetadata(incoming)

            #expect(manager.itemMetadata(NSFileProviderItemIdentifier("local-same"))?.deleted == true)
            #expect(manager.itemMetadata(NSFileProviderItemIdentifier("local-incoming"))?.deleted == false)
        }

        @Test func aChangeSetKeepsDistinctItemsWhichShareAnOcId() {
            let first = Self.makeDistinct(ocId: "shared", fileName: "a.txt")
            var second = DatabaseTestSuites.makeFile(ocId: "shared", fileName: "b.txt")
            second.itemIdentifier = "local-second"

            let changes = ChangeSet(mergingUpdated: [[first], [second]], deleted: [])

            #expect(Set(changes.updated.map(\.itemIdentifier)) == ["local-shared", "local-second"])
        }

        @Test func anAcknowledgedDeletionRemovesTheRowOfItsItemIdentifier() throws {
            var tombstone = Self.makeDistinct(ocId: "hard", fileName: "hard.txt")
            tombstone.deleted = true
            try manager.insertForTesting(tombstone)
            #expect(manager.createChangeDeliverySession(sessionId: "s", containerKey: "c", anchorKey: "a0", finalAnchorRawValue: Data(), updated: [], deleted: [Self.makeDistinct(ocId: "hard", fileName: "hard.txt")], incomplete: false, hardRemoveDeleted: true))
            let batch = try #require(try manager.prepareChangeDeliveryBatch(sessionId: "s", maxItems: 1) { "a\($0)" })

            #expect(manager.acknowledgeChangeDeliveryBatch(sessionId: "s", endSequence: batch.endSequence))

            #expect(manager.itemMetadata(NSFileProviderItemIdentifier("local-hard")) == nil)
        }

        @Test func anItemIsIdentifiedByItsItemIdentifier() {
            let item = Item(
                metadata: Self.makeDistinct(ocId: "file", fileName: "file.txt"),
                parentItemIdentifier: .rootContainer,
                account: DatabaseTestSuites.account,
                remoteInterface: MockRemoteInterface(account: DatabaseTestSuites.account),
                dbManager: manager
            )

            #expect(item.itemIdentifier == NSFileProviderItemIdentifier("local-file"))
        }

        @Test func anExtensionUpdateNudgesItemIdentifiersAndSkipsContainersAndDeletedRows() {
            var deleted = Self.makeDistinct(ocId: "gone", fileName: "gone.txt")
            deleted.deleted = true
            let root = DatabaseTestSuites.makeFile(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue, fileName: "")
            let trash = DatabaseTestSuites.makeFile(ocId: NSFileProviderItemIdentifier.trashContainer.rawValue, fileName: "")

            let identifiers = FileProviderExtension.cacheRefreshIdentifiers([Self.makeDistinct(ocId: "file", fileName: "file.txt"), deleted, root, trash])

            #expect(identifiers == [NSFileProviderItemIdentifier("local-file")])
        }
    }
}
