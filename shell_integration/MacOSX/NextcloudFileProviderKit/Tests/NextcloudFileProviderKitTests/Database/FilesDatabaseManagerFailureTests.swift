//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
@testable import NextcloudFileProviderKit
import Testing

extension DatabaseTestSuites {
    ///
    /// Coverage for what the manager answers when the database cannot be read: lookups which guard a server-side action must fail closed.
    ///
    @Suite("Read failures")
    struct FilesDatabaseManagerFailureTests {
        let manager = DatabaseTestSuites.makeManager()

        @Test func theExclusionLookupThrowsInsteadOfAnsweringNotExcluded() throws {
            manager.markItemAsExcludedFromSync(itemIdentifier: "excluded")
            #expect(try manager.excludedFromSyncMarkerExists(itemIdentifier: "excluded"))

            try manager.breakTableForTesting(ExcludedFromSyncItemRecord.databaseTableName)

            #expect(throws: (any Error).self) {
                try manager.excludedFromSyncMarkerExists(itemIdentifier: "excluded")
            }
            #expect(manager.isItemExcludedFromSync(itemIdentifier: "excluded") == false, "The non-throwing form keeps answering false.")
        }

        @Test func chunksAreAssumedToRemainWhenTheLookupFails() throws {
            manager.addRemoteFileChunks([RemoteFileChunk(fileName: "1", size: 1, remoteChunkStoreFolderName: "u")])
            #expect(manager.hasRemoteFileChunks(uploadId: "other") == false)

            try manager.breakTableForTesting(RemoteFileChunkRecord.databaseTableName)

            #expect(manager.hasRemoteFileChunks(uploadId: "other"), "A failed lookup must not discard local chunks.")
        }

        @Test func changeDeliveryReadsReportFailureAsNil() throws {
            let rows = [DatabaseTestSuites.makeFile(ocId: "a", fileName: "a.txt"), DatabaseTestSuites.makeFile(ocId: "b", fileName: "b.txt")]
            #expect(manager.createChangeDeliverySession(sessionId: "s", containerKey: "c", anchorKey: "a0", finalAnchorRawValue: Data(), updated: rows, deleted: [], incomplete: false, hardRemoveDeleted: false))
            #expect(try manager.prepareChangeDeliveryBatch(sessionId: "s", maxItems: 1) { "a\($0)" }?.endSequence == 1)
            #expect(manager.changeDeliveryItems(sessionId: "s", fromSequence: 0, limit: 10)?.count == 2)

            try manager.breakTableForTesting(ChangeDeliveryItemRecord.databaseTableName)

            #expect(manager.changeDeliveryItems(sessionId: "s", fromSequence: 0, limit: 10) == nil, "An empty array would be taken for the last batch.")
            #expect(throws: (any Error).self, "An empty batch would be taken for the last one.") {
                try manager.prepareChangeDeliveryBatch(sessionId: "s", maxItems: 1) { "a\($0)" }
            }
            #expect(try manager.changeDeliverySession(sessionId: "s") != nil, "The session itself is still there.")
        }

        @Test func theSessionLookupsThrowInsteadOfAnsweringAbsent() throws {
            let rows = [DatabaseTestSuites.makeFile(ocId: "a", fileName: "a.txt"), DatabaseTestSuites.makeFile(ocId: "b", fileName: "b.txt")]
            #expect(manager.createChangeDeliverySession(sessionId: "s", containerKey: "c", anchorKey: "a0", finalAnchorRawValue: Data(), updated: rows, deleted: [], incomplete: false, hardRemoveDeleted: false))
            #expect(try manager.prepareChangeDeliveryBatch(sessionId: "s", maxItems: 1) { "a\($0)" }?.nextAnchorKey == "a1")
            #expect(try manager.changeDeliverySession(sessionId: "s") != nil)
            #expect(try manager.changeDeliverySession(forContinuationKey: "a0", containerKey: "c") != nil, "Found by the committed anchor.")
            #expect(try manager.changeDeliverySession(forContinuationKey: "a1", containerKey: "c") != nil, "Found by the reported batch's anchor.")
            #expect(try manager.changeDeliverySession(sessionId: "absent") == nil)
            #expect(try manager.changeDeliverySession(forContinuationKey: "absent", containerKey: "c") == nil)

            try manager.breakTableForTesting(ChangeDeliverySessionRecord.databaseTableName)

            #expect(throws: (any Error).self) { try manager.changeDeliverySession(sessionId: "s") }
            #expect(throws: (any Error).self) { try manager.changeDeliverySession(forContinuationKey: "a0", containerKey: "c") }
            #expect(throws: (any Error).self) { try manager.prepareChangeDeliveryBatch(sessionId: "s", maxItems: 1) { "a\($0)" } }
        }

        @Test func chunkListingsReportFailureAsNil() throws {
            manager.addRemoteFileChunks([RemoteFileChunk(fileName: "1", size: 1, remoteChunkStoreFolderName: "u")])
            #expect(manager.remoteFileChunks(uploadId: "u")?.count == 1)
            #expect(manager.remoteFileChunks(uploadId: "other") == [])
            #expect(manager.remoteChunkStoreFolderNames() == ["u"])

            try manager.breakTableForTesting(RemoteFileChunkRecord.databaseTableName)

            #expect(manager.remoteFileChunks(uploadId: "u") == nil, "An empty list would start the upload from scratch.")
            #expect(manager.remoteChunkStoreFolderNames() == nil)
        }

        @Test func reportedStateFailsOpen() throws {
            let row = DatabaseTestSuites.makeFile(ocId: "row", fileName: "row.txt")
            manager.addItemMetadata(row)
            manager.markReported([row])
            var previous = row
            previous.etag = "previous"
            #expect(manager.notYetReported([previous], metadata: \.self).isEmpty)

            try manager.breakTableForTesting(ItemMetadataRecord.databaseTableName)

            #expect(!manager.markReported([row]), "A failed write is reported to the caller.")
            #expect(manager.notYetReported([previous], metadata: \.self).map(\.ocId) == ["row"], "A failed read delivers the batch unfiltered.")
        }

        @Test func theAbandonedUploadDecisionIsNilWhenAnyOfItsQueriesFails() throws {
            var resumable = DatabaseTestSuites.makeFile(ocId: "resumable", fileName: "r.bin")
            resumable.chunkUploadId = "u-resumable"
            resumable.status = Status.uploading.rawValue
            manager.addItemMetadata(resumable)
            manager.addRemoteFileChunks([RemoteFileChunk(fileName: "1", size: 1, remoteChunkStoreFolderName: "u-resumable"), RemoteFileChunk(fileName: "1", size: 1, remoteChunkStoreFolderName: "u-orphan")])
            #expect(manager.abandonedChunkUploadIdentifiers() == ["u-orphan"])

            try manager.breakTableForTesting(ItemMetadataRecord.databaseTableName)

            #expect(manager.abandonedChunkUploadIdentifiers() == nil, "Chunk rows alone must not turn every upload into an abandoned one.")
        }

        @Test func aDamagedListColumnDecodesAsEmptyAndKeepsTheRow() throws {
            var row = DatabaseTestSuites.makeFile(ocId: "tagged", fileName: "tagged.txt")
            row.tags = ["keep"]
            row.shareType = [3]
            row.downloaded = true
            manager.addItemMetadata(row)
            try manager.writer.write { db in
                try db.execute(sql: "UPDATE itemMetadata SET tags = '[1]', shareType = 'not json' WHERE ocId = 'tagged'")
            }

            let stored = try #require(manager.itemMetadata(ocId: "tagged"))
            #expect(stored.tags == [])
            #expect(stored.shareType == [])
            #expect(stored.sharePermissionsCloudMesh == [])
            #expect(stored.fileName == "tagged.txt")
            #expect(manager.materialisedItemMetadatas(account: "")?.map(\.ocId) == ["tagged"])
        }

        @Test func aMistypedScalarReadsAsItsZeroValueAndKeepsTheResult() throws {
            var healthy = DatabaseTestSuites.makeFile(ocId: "healthy", fileName: "healthy.txt")
            healthy.downloaded = true
            var damaged = DatabaseTestSuites.makeFile(ocId: "damaged", fileName: "damaged.txt")
            damaged.downloaded = true
            manager.addItemMetadata(healthy)
            manager.addItemMetadata(damaged)
            try manager.writer.write { db in
                try db.execute(sql: "UPDATE itemMetadata SET creationDate = 'yesterday', size = 'big' WHERE ocId = 'damaged'")
            }

            // SQLite coerces a mistyped value to the column's zero value, so the row stays readable and the result complete.
            #expect(manager.materialisedItemMetadatas(account: "")?.map(\.ocId) == ["healthy", "damaged"])
            let stored = try #require(manager.itemMetadata(ocId: "damaged"))
            #expect(stored.creationDate == Date(timeIntervalSinceReferenceDate: 0))
            #expect(stored.size == 0)
            #expect(stored.fileName == "damaged.txt")
            #expect(manager.repairPersistedLogicalAddresses() == (0, 0))

            manager.addItemMetadata(damaged)
            #expect(manager.itemMetadata(ocId: "damaged")?.creationDate == damaged.creationDate)
        }

        @Test func materialisedItemsReportFailureAsNil() throws {
            #expect(manager.materialisedItemMetadatas(account: "") == [])

            try manager.breakTableForTesting(ItemMetadataRecord.databaseTableName)

            #expect(manager.materialisedItemMetadatas(account: "") == nil)
        }

        @Test func pendingWorkingSetChangesReportFailureAsNil() throws {
            var row = DatabaseTestSuites.makeFile(ocId: "changed", fileName: "changed.txt")
            row.downloaded = true
            manager.addItemMetadata(row)
            #expect(manager.pendingWorkingSetChanges(since: Date(timeIntervalSince1970: 0))?.updated.count == 1)

            try manager.breakTableForTesting(ItemMetadataRecord.databaseTableName)

            #expect(manager.pendingWorkingSetChanges(since: Date(timeIntervalSince1970: 0)) == nil)
            #expect(manager.itemMetadata(ocId: "changed") == nil)
            #expect(manager.itemMetadatas(account: DatabaseTestSuites.account.ncKitAccount).isEmpty)
        }
    }
}
