//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
@testable import NextcloudFileProviderKit
import Testing

extension DatabaseTestSuites {
    ///
    /// Coverage for what a depth-1 directory listing does to rows which are missing from it, known at another location, or below a deleted directory.
    ///
    @Suite("Directory listings")
    struct DirectoryListingTests {
        let manager = DatabaseTestSuites.makeManager()
        let account = DatabaseTestSuites.account
        let old = Date(timeIntervalSinceReferenceDate: 1000)

        private func makeDirectory(ocId: String, fileName: String, serverUrl: String? = nil) -> SendableItemMetadata {
            var directory = DatabaseTestSuites.makeFile(ocId: ocId, fileName: fileName, serverUrl: serverUrl)
            directory.directory = true
            directory.uploaded = true
            directory.syncTime = old
            return directory
        }

        private func makeChild(ocId: String, fileName: String, of directory: SendableItemMetadata) -> SendableItemMetadata {
            var child = DatabaseTestSuites.makeFile(ocId: ocId, fileName: fileName, serverUrl: directory.serverUrl + "/" + directory.fileName)
            child.uploaded = true
            child.syncTime = old
            return child
        }

        @discardableResult
        private func list(_ directory: SendableItemMetadata, children: [SendableItemMetadata]) -> ChangeSet? {
            manager.depth1ReadUpdateItemMetadatas(
                account: account.ncKitAccount,
                serverUrl: directory.serverUrl + "/" + directory.fileName,
                updatedMetadatas: [directory] + children,
                keepExistingDownloadState: true
            )
        }

        @Test func aMissingChildIsReportedUntilItsDeletionIsAcknowledged() throws {
            let directory = makeDirectory(ocId: "dir", fileName: "Dir")
            let kept = makeChild(ocId: "kept", fileName: "kept.txt", of: directory)
            let gone = makeChild(ocId: "gone", fileName: "gone.txt", of: directory)
            for row in [directory, kept, gone] {
                try manager.insertForTesting(row)
            }

            let first = try #require(list(directory, children: [kept]))
            #expect(first.deleted.map(\.ocId) == ["gone"])
            let tombstone = try #require(manager.itemMetadata(ocId: "gone"))
            #expect(tombstone.deleted)
            #expect(tombstone.syncTime > old, "The deletion is found by date should its batch be lost.")

            // The batch of the first listing is never stored, as when the extension stops right after the listing.
            let second = try #require(list(directory, children: [kept]))
            #expect(second.deleted.map(\.ocId) == ["gone"], "A deletion no delivered batch acknowledged is reported again.")
            #expect(try #require(manager.itemMetadata(ocId: "gone")).syncTime >= tombstone.syncTime)

            #expect(manager.createChangeDeliverySession(sessionId: "s", containerKey: "c", anchorKey: "a0", finalAnchorRawValue: Data(), updated: [], deleted: second.deleted, incomplete: false, hardRemoveDeleted: true))
            let batch = try #require(manager.prepareChangeDeliveryBatch(sessionId: "s", maxItems: 10) { "a\($0)" })
            #expect(manager.acknowledgeChangeDeliveryBatch(sessionId: "s", endSequence: batch.endSequence))
            #expect(manager.itemMetadata(ocId: "gone") == nil)

            let third = try #require(list(directory, children: [kept]))
            #expect(third.deleted.isEmpty, "An acknowledged deletion is not reported again.")
        }

        @Test func deletingASubtreeCanStampEveryRow() throws {
            let directory = makeDirectory(ocId: "dir", fileName: "Dir")
            let child = makeChild(ocId: "child", fileName: "child.txt", of: directory)
            var grandchildDirectory = makeDirectory(ocId: "sub", fileName: "Sub", serverUrl: directory.serverUrl + "/Dir")
            grandchildDirectory.visitedDirectory = true
            let grandchild = makeChild(ocId: "grand", fileName: "grand.txt", of: grandchildDirectory)
            for row in [directory, child, grandchildDirectory, grandchild] {
                try manager.insertForTesting(row)
            }

            let unstamped = try #require(manager.deleteDirectoryAndSubdirectoriesMetadata(ocId: "dir"))
            #expect(Set(unstamped.map(\.ocId)) == ["dir", "child", "sub", "grand"])
            #expect(manager.itemMetadata(ocId: "grand")?.syncTime == old, "The default leaves the stamps alone.")

            let stamp = Date(timeIntervalSinceReferenceDate: 5000)
            _ = manager.deleteDirectoryAndSubdirectoriesMetadata(ocId: "dir", stampingSyncTime: stamp)
            for ocId in ["dir", "child", "sub", "grand"] {
                let row = try #require(manager.itemMetadata(ocId: ocId))
                #expect(row.deleted)
                #expect(row.syncTime == stamp)
            }
        }
    }
}
