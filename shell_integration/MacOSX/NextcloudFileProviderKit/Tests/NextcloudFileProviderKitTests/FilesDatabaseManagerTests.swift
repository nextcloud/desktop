//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import os
import RealmSwift
import TestInterface
import XCTest

final class FilesDatabaseManagerTests: NextcloudFileProviderKitTestCase {
    static let account = Account(
        user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd"
    )

    static let databaseDirectory = makeDatabaseDirectory()

    static let dbManager = try! FilesDatabaseManager(account: account, databaseDirectory: databaseDirectory, fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"), log: FileProviderLogMock())
    static let changeDeliveryContainerKey = "working-set"

    override func setUp() {
        super.setUp()
        try! Self.dbManager.removeAllRowsForTesting()
    }

    func testFilesDatabaseManagerInitialization() {
        XCTAssertNotNil(Self.dbManager, "FilesDatabaseManager should be initialized")
    }

    func testCompletedChangeDeliverySessionRemovesPersistedState() throws {
        let sessionId = "completed-change-delivery-\(name)"
        let metadata = SendableItemMetadata(
            ocId: "change-delivery-item-\(name)",
            fileName: "item.txt",
            account: Self.account
        )

        XCTAssertTrue(
            Self.dbManager.createChangeDeliverySession(
                sessionId: sessionId,
                containerKey: Self.changeDeliveryContainerKey,
                anchorKey: "initial-anchor-\(name)",
                finalAnchorRawValue: Data("final-anchor".utf8),
                updated: [metadata],
                deleted: [],
                incomplete: false,
                hardRemoveDeleted: true
            )
        )

        XCTAssertNotNil(try Self.dbManager.changeDeliverySession(sessionId: sessionId))
        XCTAssertEqual(
            Self.dbManager.changeDeliveryItems(sessionId: sessionId, fromSequence: 0, limit: Int.max)?.count,
            1
        )

        let batch = try XCTUnwrap(try Self.dbManager.prepareChangeDeliveryBatch(sessionId: sessionId, maxItems: 1) { "continuation|\($0)" })
        XCTAssertEqual(batch.endSequence, 1)
        XCTAssertFalse(batch.moreComing)
        XCTAssertTrue(Self.dbManager.acknowledgeChangeDeliveryBatch(sessionId: sessionId, endSequence: 1))

        XCTAssertNil(try Self.dbManager.changeDeliverySession(sessionId: sessionId))
        XCTAssertTrue(
            try XCTUnwrap(Self.dbManager.changeDeliveryItems(sessionId: sessionId, fromSequence: 0, limit: Int.max)?.isEmpty)
        )
    }

    ///
    /// Store a change-delivery session with the given updates followed by deletions of stored items.
    ///
    private func createChangeDeliverySession(_ sessionId: String, updatedCount: Int, deletedOcIds: [String]) {
        let updated = (0 ..< updatedCount).map {
            SendableItemMetadata(ocId: "\(sessionId)-updated-\($0)", fileName: "updated.txt", account: Self.account)
        }
        let deleted = deletedOcIds.map { ocId in
            var metadata = SendableItemMetadata(ocId: ocId, fileName: "\(ocId).txt", account: Self.account)
            metadata.deleted = true
            Self.dbManager.addItemMetadata(metadata)
            return metadata
        }

        XCTAssertTrue(
            Self.dbManager.createChangeDeliverySession(
                sessionId: sessionId,
                containerKey: Self.changeDeliveryContainerKey,
                anchorKey: "initial-anchor-\(sessionId)",
                finalAnchorRawValue: Data("final-anchor-\(sessionId)".utf8),
                updated: updated,
                deleted: deleted,
                incomplete: false,
                hardRemoveDeleted: true
            )
        )
    }

    func testRemovingChangeDeliverySessionsRemovesTheirItems() {
        let sessionId = "removed-\(name)"
        XCTAssertTrue(
            Self.dbManager.createChangeDeliverySession(
                sessionId: sessionId,
                containerKey: Self.changeDeliveryContainerKey,
                anchorKey: "initial-anchor-\(name)",
                finalAnchorRawValue: Data("final-anchor".utf8),
                updated: [SendableItemMetadata(ocId: "removed-item-\(name)", fileName: "item.txt", account: Self.account)],
                deleted: [],
                incomplete: false,
                hardRemoveDeleted: true
            )
        )

        Self.dbManager.removeChangeDeliverySessions(containerKey: Self.changeDeliveryContainerKey)

        XCTAssertNil(try Self.dbManager.changeDeliverySession(sessionId: sessionId))
        XCTAssertEqual(Self.dbManager.changeDeliveryItems(sessionId: sessionId, fromSequence: 0, limit: Int.max)?.isEmpty, true)
    }

    func testSchema203MigrationBackfillsCanonicalPathKeys() throws {
        let databaseDirectory = makeDatabaseDirectory()
        let domainIdentifier = NSFileProviderDomainIdentifier("migration-test")
        let databaseURL = databaseDirectory
            .appendingPathComponent(domainIdentifier.rawValue)
            .appendingPathExtension("realm")
        let nfdServerUrl = "https://example.com/pre\u{0302}t"
        let nfdFileName = "pre\u{0302}t.pdf"

        autoreleasepool {
            let oldConfiguration = Realm.Configuration(
                fileURL: databaseURL,
                schemaVersion: LegacyRealmSchemaVersion.addedIsLockFileOfLocalOriginToRealmItemMetadata.rawValue,
                objectTypes: [LegacyRealmItemMetadata.self, LegacyRealmRemoteFileChunk.self]
            )
            let oldRealm = try! Realm(configuration: oldConfiguration)
            try! oldRealm.write {
                let metadata = LegacyRealmItemMetadata()
                metadata.ocId = "migration-item"
                metadata.account = Self.account.ncKitAccount
                metadata.serverUrl = nfdServerUrl
                metadata.fileName = nfdFileName
                oldRealm.add(metadata)
            }
        }

        let manager = try FilesDatabaseManager(
            account: Self.account,
            databaseDirectory: databaseDirectory,
            fileProviderDomainIdentifier: domainIdentifier,
            log: FileProviderLogMock()
        )

        let migrated = try XCTUnwrap(manager.itemMetadata(ocId: "migration-item"))
        XCTAssertEqual(migrated.serverUrl, nfdServerUrl)
        XCTAssertEqual(migrated.fileName, nfdFileName)

        let migratedLocation = try XCTUnwrap(manager.normalizedLocationForTesting(ocId: "migration-item"))
        XCTAssertEqual(migratedLocation.serverUrl, nfdServerUrl.precomposedStringWithCanonicalMapping)
        XCTAssertEqual(migratedLocation.fileName, nfdFileName.precomposedStringWithCanonicalMapping)
    }

    func testContainsAnyItemMetadataFileIds() throws {
        var metadata = SendableItemMetadata.rawRow(ocId: UUID().uuidString)
        metadata.fileId = "11915767"

        try Self.dbManager.insertForTesting(metadata)

        XCTAssertTrue(Self.dbManager.containsAnyItemMetadata(fileIds: ["11915767", "13347012"]))
        XCTAssertFalse(Self.dbManager.containsAnyItemMetadata(fileIds: ["13347012"]))
    }

    /// `ancestorContainerIdentifiers` returns every directory on a file's path to
    /// the root (root excluded) — the set of folders whose "Remove download"
    /// visibility must be refreshed when that file materializes (#10085).
    func testAncestorContainerIdentifiersForMaterializedFile() throws {
        var folder = SendableItemMetadata.rawRow(ocId: "folder-1")
        folder.account = Self.account.ncKitAccount
        folder.serverUrl = "https://cloud.example.com/files"
        folder.fileName = "documents"
        folder.directory = true

        var subfolder = SendableItemMetadata.rawRow(ocId: "subfolder-1")
        subfolder.account = Self.account.ncKitAccount
        subfolder.serverUrl = "https://cloud.example.com/files/documents"
        subfolder.fileName = "nested"
        subfolder.directory = true

        var deepFile = SendableItemMetadata.rawRow(ocId: "deep-file")
        deepFile.account = Self.account.ncKitAccount
        deepFile.serverUrl = "https://cloud.example.com/files/documents/nested"
        deepFile.fileName = "note.txt"

        try Self.dbManager.insertForTesting(folder)
        try Self.dbManager.insertForTesting(subfolder)
        try Self.dbManager.insertForTesting(deepFile)

        // Every directory on the deep file's path, root excluded.
        XCTAssertEqual(
            Self.dbManager.ancestorContainerIdentifiers(ofFileItemsWithOcIds: ["deep-file"]),
            [NSFileProviderItemIdentifier("subfolder-1"), NSFileProviderItemIdentifier("folder-1")]
        )

        // Directory ocIds are ignored — only a file's materialization feeds an
        // ancestor's displayEvict.
        XCTAssertTrue(
            Self.dbManager.ancestorContainerIdentifiers(ofFileItemsWithOcIds: ["subfolder-1"]).isEmpty
        )

        // Unknown ocIds are skipped without error.
        XCTAssertTrue(
            Self.dbManager.ancestorContainerIdentifiers(ofFileItemsWithOcIds: ["does-not-exist"]).isEmpty
        )
    }

    /// A file directly under the account root resolves its parent to the root
    /// container, which must be included so "Remove download" is offered on the
    /// whole file provider — symmetric with pinning it all offline (#10085).
    func testAncestorContainerIdentifiersIncludeRootContainer() throws {
        var topFile = SendableItemMetadata.rawRow(ocId: "top-file")
        topFile.account = Self.account.ncKitAccount
        topFile.serverUrl = Self.account.davFilesUrl
        topFile.urlBase = Self.account.serverUrl
        topFile.userId = Self.account.id
        topFile.fileName = "top.txt"

        try Self.dbManager.insertForTesting(topFile)

        XCTAssertEqual(
            Self.dbManager.ancestorContainerIdentifiers(ofFileItemsWithOcIds: ["top-file"]),
            [.rootContainer]
        )
    }

    /// A pinned file's ancestors are still returned, because the downloads a pin triggers are what refreshes the "Remove download" answer of the folders above the pin.
    func testAncestorContainerIdentifiersIncludePinnedFile() throws {
        var folder = SendableItemMetadata.rawRow(ocId: "pinned-folder")
        folder.account = Self.account.ncKitAccount
        folder.serverUrl = Self.account.davFilesUrl
        folder.urlBase = Self.account.serverUrl
        folder.userId = Self.account.id
        folder.fileName = "pinned"
        folder.directory = true
        folder.keepDownloaded = true

        var pinnedFile = SendableItemMetadata.rawRow(ocId: "pinned-file")
        pinnedFile.account = Self.account.ncKitAccount
        pinnedFile.serverUrl = Self.account.davFilesUrl + "/pinned"
        pinnedFile.urlBase = Self.account.serverUrl
        pinnedFile.userId = Self.account.id
        pinnedFile.fileName = "note.txt"
        pinnedFile.downloaded = true
        pinnedFile.keepDownloaded = true

        try Self.dbManager.insertForTesting(folder)
        try Self.dbManager.insertForTesting(pinnedFile)

        XCTAssertEqual(
            Self.dbManager.ancestorContainerIdentifiers(ofFileItemsWithOcIds: ["pinned-file"]),
            [NSFileProviderItemIdentifier("pinned-folder"), .rootContainer]
        )
    }

    /// `evictableDescendantFileIdentifiers` returns exactly the downloaded,
    /// non-deleted, non-pinned descendant FILES — the set the "Remove downloaded
    /// items" handler evicts individually (#10085). Pinned, dataless, tombstoned,
    /// and directory rows are excluded; deep descendants are included.
    func testEvictableDescendantFileIdentifiers() throws {
        let base = "https://cloud.example.com/files"
        let dir = base + "/documents"

        func seed(_ ocId: String, _ name: String, url: String, directory: Bool = false, downloaded: Bool = false, deleted: Bool = false, keepDownloaded: Bool = false) -> SendableItemMetadata {
            var m = SendableItemMetadata.rawRow(ocId: ocId)
            m.account = Self.account.ncKitAccount
            m.serverUrl = url
            m.fileName = name
            m.directory = directory
            m.downloaded = downloaded
            m.deleted = deleted
            m.keepDownloaded = keepDownloaded
            return m
        }

        let rows = [
            seed("folder-1", "documents", url: base, directory: true),
            seed("file-a", "a.txt", url: dir, downloaded: true), // evictable
            seed("file-b", "b.txt", url: dir, downloaded: true, keepDownloaded: true), // pinned -> excluded
            seed("file-c", "c.txt", url: dir, downloaded: false), // dataless -> excluded
            seed("file-d", "d.txt", url: dir, downloaded: true, deleted: true), // tombstone -> excluded
            seed("subfolder", "nested", url: dir, directory: true, downloaded: true), // directory -> excluded
            seed("deep-file", "deep.txt", url: dir + "/nested", downloaded: true) // evictable (deep)
        ]

        for row in rows {
            try Self.dbManager.insertForTesting(row)
        }

        let folderMeta = try XCTUnwrap(Self.dbManager.directoryMetadata(ocId: "folder-1"))
        let ids = Set(Self.dbManager.evictableDescendantFileIdentifiers(directoryMetadata: folderMeta).map(\.rawValue))
        XCTAssertEqual(ids, ["file-a", "deep-file"])
    }

    func testAnyItemMetadatasForAccount() throws {
        // Insert test data
        let expected = true
        let testAccount = "TestAccount"
        var metadata = SendableItemMetadata.rawRow(ocId: "")
        metadata.account = testAccount

        try Self.dbManager.insertForTesting(metadata)

        // Perform test
        let result = Self.dbManager.anyItemMetadatasForAccount(testAccount)
        XCTAssertEqual(
            result,
            expected,
            "anyItemMetadatasForAccount should return \(expected) for existing account"
        )
    }

    func testItemMetadataFromOcId() throws {
        let ocId = "unique-id-123"
        let metadata = SendableItemMetadata.rawRow(ocId: ocId)

        try Self.dbManager.insertForTesting(metadata)

        let fetchedMetadata = Self.dbManager.itemMetadata(ocId: ocId)
        XCTAssertNotNil(fetchedMetadata, "Should fetch metadata with the specified ocId")
        XCTAssertEqual(
            fetchedMetadata?.ocId, ocId, "Fetched metadata ocId should match the requested ocId"
        )
    }

    func testUpdateItemMetadatas() {
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")
        var metadata = SendableItemMetadata(ocId: "test", fileName: "test", account: account)
        metadata.downloaded = true
        metadata.uploaded = true

        let result = try? Self.dbManager.reconcileDepth1Read(
            account: account.ncKitAccount,
            serverUrl: account.davFilesUrl,
            updatedMetadatas: [metadata],
            keepExistingDownloadState: true,
            preserveDeletedTarget: false,
            recordVisit: true,
            listedWithoutStoredRow: [],
            storedAtListingStart: nil,
            readStartedAt: Date()
        ).changes

        XCTAssertEqual(result?.created.isEmpty, false, "Should create new metadatas")
        XCTAssertEqual(result?.updated.isEmpty, true, "No metadata should be updated")

        // Now test we are receiving the updated basic metadatas correctly.
        metadata.etag = "new and shiny"

        let result2 = try? Self.dbManager.reconcileDepth1Read(
            account: account.ncKitAccount,
            serverUrl: account.davFilesUrl,
            updatedMetadatas: [metadata],
            keepExistingDownloadState: true,
            preserveDeletedTarget: false,
            recordVisit: true,
            listedWithoutStoredRow: [],
            storedAtListingStart: nil,
            readStartedAt: Date()
        ).changes

        XCTAssertEqual(result2?.created.isEmpty, true, "Should create no new metadatas")
        XCTAssertEqual(result2?.updated.isEmpty, false, "Metadata should be updated")

        // Also check the download state is correctly kept the same.
        // We set it to false here to replicate the lack of a download state when converting from
        // the NKFiles received during remote enumeration
        metadata.downloaded = false
        metadata.etag = "new and shiny, but keeping original download state"

        let result3 = try? Self.dbManager.reconcileDepth1Read(
            account: account.ncKitAccount,
            serverUrl: account.davFilesUrl,
            updatedMetadatas: [metadata],
            keepExistingDownloadState: true,
            preserveDeletedTarget: false,
            recordVisit: true,
            listedWithoutStoredRow: [],
            storedAtListingStart: nil,
            readStartedAt: Date()
        ).changes

        XCTAssertEqual(result3?.created.isEmpty, true, "Should create no new metadatas")
        XCTAssertEqual(result3?.updated.isEmpty, false, "Metadata should be updated")
        XCTAssertEqual(result3?.updated.first?.downloaded, true)
    }

    func testUpdateRenamesDirectoryAndPropagatesToChildren() {
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")

        var rootMetadata = SendableItemMetadata(ocId: "root", fileName: "", account: Self.account)
        rootMetadata.directory = true
        Self.dbManager.addItemMetadata(rootMetadata)

        // Insert original parent directory
        var parent = SendableItemMetadata(ocId: "dir1", fileName: "oldDir", account: account)
        parent.directory = true
        parent.serverUrl = account.davFilesUrl
        parent.downloaded = true
        parent.uploaded = true
        Self.dbManager.addItemMetadata(parent)

        // Insert a child item inside that directory
        var child = SendableItemMetadata(ocId: "child1", fileName: "file.txt", account: account)
        child.serverUrl = account.davFilesUrl + "/oldDir"
        child.downloaded = true
        Self.dbManager.addItemMetadata(child)

        var newContainerFolder = SendableItemMetadata(
            ocId: "ncf", fileName: "newContainerFolder", account: account
        )
        newContainerFolder.serverUrl = account.davFilesUrl
        newContainerFolder.downloaded = true
        Self.dbManager.addItemMetadata(newContainerFolder)

        // Rename the directory
        var renamedParent = parent
        renamedParent.fileName = "newDir"
        renamedParent.serverUrl = account.davFilesUrl + "/" + newContainerFolder.fileName
        renamedParent.etag = "etag-changed"

        let result = try? Self.dbManager.reconcileDepth1Read(
            account: account.ncKitAccount,
            serverUrl: account.davFilesUrl,
            updatedMetadatas: [rootMetadata, renamedParent],
            keepExistingDownloadState: true,
            preserveDeletedTarget: false,
            recordVisit: true,
            listedWithoutStoredRow: [],
            storedAtListingStart: nil,
            readStartedAt: Date()
        ).changes

        // Ensure rename took place
        XCTAssertEqual(result?.created.isEmpty, true)
        XCTAssertEqual(result?.updated.isEmpty, false)
        XCTAssertNotNil(result?.updated.first(where: { $0.fileName == "newDir" }))

        // Ensure the child's serverUrl was updated accordingly
        let updatedChild = Self.dbManager.itemMetadata(ocId: "child1")
        XCTAssertNotNil(updatedChild)
        XCTAssertEqual(updatedChild?.serverUrl, account.davFilesUrl + "/newContainerFolder/newDir")
    }

    func testDepth1ChildReconciliationPreservesMergePolicy() throws {
        for changesPath in [false, true] {
            for unchangedEtag in [false, true] {
                let suffix = "\(changesPath)-\(unchangedEtag)"
                var folder = SendableItemMetadata(ocId: "folder-\(suffix)", fileName: "folder-\(suffix)", account: Self.account)
                folder.directory = true
                folder.visitedDirectory = true
                try Self.dbManager.insertForTesting(folder)
                var original = SendableItemMetadata(ocId: "child-\(suffix)", fileName: "child.txt", account: Self.account)
                original.serverUrl = folder.remotePath()
                original.uploaded = true
                original.downloaded = true
                original.keepDownloaded = true
                original.visitedDirectory = true
                original.lockToken = "stored-lock"
                original.etag = "stored-etag"
                original.fileProviderContentVersion = changesPath ? nil : "stored-content-version"
                try Self.dbManager.insertForTesting(original)

                var incoming = original
                incoming.apply(fileName: changesPath ? "renamed.txt" : original.fileName)
                incoming.downloaded = false
                incoming.keepDownloaded = false
                incoming.visitedDirectory = false
                incoming.lockToken = "incoming-lock"
                incoming.etag = unchangedEtag ? original.etag : "new-etag"
                incoming.fileProviderContentVersion = "incoming-content-version"
                incoming.size = original.size + 1

                let changes = try Self.dbManager.reconcileDepth1Read(
                    account: Self.account.ncKitAccount, serverUrl: folder.remotePath(),
                    updatedMetadatas: [folder, incoming], keepExistingDownloadState: true,
                    preserveDeletedTarget: false, recordVisit: true, listedWithoutStoredRow: [], storedAtListingStart: nil, readStartedAt: Date()
                ).changes

                var expected = incoming
                expected.downloaded = true
                expected.keepDownloaded = true
                expected.visitedDirectory = false
                expected.lockToken = changesPath ? nil : original.lockToken
                expected.fileProviderContentVersion = unchangedEtag ? original.fileProviderContentVersion : incoming.fileProviderContentVersion
                XCTAssertEqual(changes.updated, [expected], "Unexpected changed child for \(suffix)")
                XCTAssertTrue(changes.created.isEmpty)
                XCTAssertTrue(changes.deleted.isEmpty)
                XCTAssertEqual(Self.dbManager.itemMetadata(ocId: original.ocId), expected, "Persisted child differs for \(suffix)")
            }
        }
    }

    func testDepth1ChildReconciliationSkipsUnchangedAndNonNormalRows() throws {
        for status in [Status.normal, .uploading] {
            var folder = SendableItemMetadata(ocId: "folder-\(status.rawValue)", fileName: "folder-\(status.rawValue)", account: Self.account)
            folder.directory = true
            folder.visitedDirectory = true
            try Self.dbManager.insertForTesting(folder)
            var original = SendableItemMetadata(ocId: "child-\(status.rawValue)", fileName: "child.txt", account: Self.account)
            original.serverUrl = folder.remotePath()
            original.uploaded = status != .uploadError
            original.downloaded = true
            original.keepDownloaded = true
            original.visitedDirectory = true
            original.lockToken = "stored-lock"
            original.etag = "stored-etag"
            original.fileProviderContentVersion = "stored-content-version"
            original.status = status.rawValue
            try Self.dbManager.insertForTesting(original)
            var incoming = original
            incoming.downloaded = false
            incoming.keepDownloaded = false
            incoming.visitedDirectory = false
            incoming.lockToken = nil
            incoming.fileProviderContentVersion = "incoming-content-version"
            incoming.status = Status.normal.rawValue
            if status != .normal {
                incoming.etag = "new-etag"
            }

            let changes = try Self.dbManager.reconcileDepth1Read(
                account: Self.account.ncKitAccount, serverUrl: folder.remotePath(),
                updatedMetadatas: [folder, incoming], keepExistingDownloadState: true,
                preserveDeletedTarget: false, recordVisit: true, listedWithoutStoredRow: [], storedAtListingStart: nil, readStartedAt: Date()
            ).changes

            XCTAssertTrue(changes.updated.isEmpty)
            XCTAssertTrue(changes.created.isEmpty)
            XCTAssertTrue(changes.deleted.isEmpty)
            XCTAssertEqual(Self.dbManager.itemMetadata(ocId: original.ocId), original)
        }
    }

    func testDepth1TargetReconciliationPreservesMergePolicy() throws {
        let cases: [(
            keepDownloaded: Bool, visitedDirectory: Bool,
            unchangedEtag: Bool, contentVersion: String?, incomingLockToken: String?
        )] = [
            (false, false, false, nil, nil),
            (true, true, false, "stored-version", "incoming-lock"),
            (true, true, true, nil, "incoming-lock"),
            (false, false, true, "stored-version", nil)
        ]
        for (index, testCase) in cases.enumerated() {
            var existing = SendableItemMetadata(ocId: "target-\(index)", fileName: "target-\(index)", account: Self.account)
            existing.serverUrl = Self.account.davFilesUrl
            existing.directory = true
            existing.uploaded = true
            existing.downloaded = true
            existing.keepDownloaded = testCase.keepDownloaded
            existing.visitedDirectory = testCase.visitedDirectory
            existing.lockToken = "stored-lock"
            existing.etag = "stored-etag"
            existing.fileProviderContentVersion = testCase.contentVersion
            try Self.dbManager.insertForTesting(existing)

            var incoming = existing
            incoming.downloaded = false
            incoming.keepDownloaded = !existing.keepDownloaded
            incoming.visitedDirectory = false
            incoming.lockToken = testCase.incomingLockToken
            incoming.etag = testCase.unchangedEtag ? existing.etag : "new-etag"
            incoming.fileProviderContentVersion = "incoming-version"
            incoming.size = existing.size + 1

            let changes = try Self.dbManager.reconcileDepth1Read(
                account: Self.account.ncKitAccount, serverUrl: incoming.remotePath(),
                updatedMetadatas: [incoming], keepExistingDownloadState: true,
                preserveDeletedTarget: false, recordVisit: true, listedWithoutStoredRow: [], storedAtListingStart: nil, readStartedAt: Date()
            ).changes

            var expected = incoming
            expected.downloaded = true
            expected.keepDownloaded = existing.keepDownloaded
            expected.visitedDirectory = true
            expected.fileProviderContentVersion = testCase.unchangedEtag ? existing.fileProviderContentVersion : incoming.fileProviderContentVersion
            XCTAssertEqual(changes.updated, [expected], "Unexpected target update for case \(index)")
            XCTAssertTrue(changes.created.isEmpty)
            XCTAssertTrue(changes.deleted.isEmpty)
            XCTAssertEqual(Self.dbManager.itemMetadata(ocId: existing.ocId), expected, "Unexpected persisted target for case \(index)")
        }
    }

    func testDepth1TargetReconciliationRecordsVisitsWithoutReportingSkippedRows() throws {
        for status in [Status.normal, .uploading] {
            for alreadyVisited in [false, true] {
                let suffix = "\(status.rawValue)-\(alreadyVisited)"
                var existing = SendableItemMetadata(ocId: "target-\(suffix)", fileName: "target-\(suffix)", account: Self.account)
                existing.serverUrl = Self.account.davFilesUrl
                existing.directory = true
                existing.uploaded = true
                existing.downloaded = true
                existing.keepDownloaded = true
                existing.visitedDirectory = alreadyVisited
                existing.lockToken = "stored-lock"
                existing.etag = "stored-etag"
                existing.fileProviderContentVersion = "stored-version"
                existing.status = status.rawValue
                try Self.dbManager.insertForTesting(existing)

                var incoming = existing
                incoming.downloaded = false
                incoming.keepDownloaded = false
                incoming.visitedDirectory = false
                incoming.lockToken = alreadyVisited ? nil : "incoming-lock"
                incoming.fileProviderContentVersion = alreadyVisited ? "incoming-version" : nil
                incoming.status = Status.normal.rawValue
                if status != .normal {
                    incoming.etag = "new-etag"
                    incoming.size = existing.size + 1
                }

                let changes = try Self.dbManager.reconcileDepth1Read(
                    account: Self.account.ncKitAccount, serverUrl: incoming.remotePath(),
                    updatedMetadatas: [incoming], keepExistingDownloadState: true,
                    preserveDeletedTarget: false, recordVisit: true, listedWithoutStoredRow: [], storedAtListingStart: nil, readStartedAt: Date()
                ).changes

                var expected = existing
                expected.visitedDirectory = true
                XCTAssertTrue(changes.updated.isEmpty, "Unexpected target update for \(suffix)")
                XCTAssertTrue(changes.created.isEmpty)
                XCTAssertTrue(changes.deleted.isEmpty)
                XCTAssertEqual(Self.dbManager.itemMetadata(ocId: existing.ocId), expected, "Unexpected persisted target for \(suffix)")
            }
        }
    }

    func testDepth1TargetReconciliationCreatesVisitedTargetWithInheritedParentPin() throws {
        for parentPinned in [false, true] {
            var parent = SendableItemMetadata(ocId: "parent-\(parentPinned)", fileName: "parent-\(parentPinned)", account: Self.account)
            parent.serverUrl = Self.account.davFilesUrl
            parent.directory = true
            parent.uploaded = true
            parent.keepDownloaded = parentPinned
            try Self.dbManager.insertForTesting(parent)
            var incoming = SendableItemMetadata(ocId: "target-\(parentPinned)", fileName: "target", account: Self.account)
            incoming.serverUrl = parent.remotePath()
            incoming.directory = true
            incoming.uploaded = true
            incoming.etag = "new-etag"

            let changes = try Self.dbManager.reconcileDepth1Read(
                account: Self.account.ncKitAccount, serverUrl: incoming.remotePath(),
                updatedMetadatas: [incoming], keepExistingDownloadState: true,
                preserveDeletedTarget: false, recordVisit: true, listedWithoutStoredRow: [], storedAtListingStart: nil, readStartedAt: Date()
            ).changes

            var expected = incoming
            expected.keepDownloaded = parentPinned
            expected.visitedDirectory = true
            XCTAssertEqual(changes.created, [expected])
            XCTAssertTrue(changes.updated.isEmpty)
            XCTAssertTrue(changes.deleted.isEmpty)
            XCTAssertEqual(Self.dbManager.itemMetadata(ocId: incoming.ocId), expected)
            XCTAssertEqual(Self.dbManager.itemMetadata(ocId: parent.ocId), parent)
        }
    }

    func testTransitItemIsNotUpdated() throws {
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")

        // Simulate existing item in transit
        var transit = SendableItemMetadata(ocId: "transit1", fileName: "temp", account: account)
        transit.uploaded = true
        transit.downloaded = false
        transit.status = Status.downloading.rawValue
        transit.etag = "old-etag"
        Self.dbManager.addItemMetadata(transit)

        // Send an updated version of the same item
        var incoming = transit
        incoming.uploaded = true
        incoming.downloaded = false
        incoming.status = Status.normal.rawValue
        incoming.etag = "new-etag"

        let result = try? Self.dbManager.reconcileDepth1Read(
            account: account.ncKitAccount,
            serverUrl: account.davFilesUrl,
            updatedMetadatas: [incoming],
            keepExistingDownloadState: true,
            preserveDeletedTarget: false,
            recordVisit: true,
            listedWithoutStoredRow: [],
            storedAtListingStart: nil,
            readStartedAt: Date()
        ).changes

        XCTAssertEqual(result?.updated.isEmpty, true, "Transit items should not be updated")
        XCTAssertEqual(result?.created.isEmpty, true)
        XCTAssertEqual(result?.deleted.isEmpty, true)

        let inDb = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: transit.ocId))
        XCTAssertEqual(inDb.etag, transit.etag)
    }

    func testTransitItemIsDeleted() {
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")

        // Simulate existing item in transit
        var transit = SendableItemMetadata(ocId: "transit1", fileName: "temp", account: account)
        transit.uploaded = true
        transit.downloaded = false
        transit.status = Status.downloading.rawValue
        Self.dbManager.addItemMetadata(transit)

        let result = try? Self.dbManager.reconcileDepth1Read(
            account: account.ncKitAccount,
            serverUrl: account.davFilesUrl,
            updatedMetadatas: [],
            keepExistingDownloadState: true,
            preserveDeletedTarget: false,
            recordVisit: true,
            listedWithoutStoredRow: [],
            storedAtListingStart: nil,
            readStartedAt: Date()
        ).changes

        XCTAssertEqual(result?.updated.isEmpty, true)
        XCTAssertEqual(result?.created.isEmpty, true)
        XCTAssertEqual(result?.deleted.isEmpty, false)
        XCTAssertEqual(result?.deleted.first?.ocId, transit.ocId)
    }

    func testAddItemMetadata() {
        let metadata = SendableItemMetadata(
            ocId: "unique-id-123",
            fileName: "b",
            account: .init(user: "t", id: "t", serverUrl: "b", password: "")
        )
        Self.dbManager.addItemMetadata(metadata)

        let fetchedMetadata = Self.dbManager.itemMetadata(ocId: "unique-id-123")
        XCTAssertNotNil(fetchedMetadata, "Metadata should be added to the database")
    }

    func testDeleteItemMetadata() throws {
        let ocId = "unique-id-123"
        let metadata = SendableItemMetadata.rawRow(ocId: ocId)

        try Self.dbManager.insertForTesting(metadata)

        let result = Self.dbManager.deleteItemMetadata(ocId: ocId)
        XCTAssertTrue(result, "deleteItemMetadata should return true on successful deletion")
        XCTAssertEqual(
            Self.dbManager.itemMetadata(ocId: ocId)?.deleted,
            true,
            "Metadata should be deleted from the database"
        )
    }

    func testRenameItemMetadata() throws {
        let ocId = "unique-id-123"
        let newFileName = "newFileName.pdf"
        let newServerUrl = "https://new.example.com"
        var metadata = SendableItemMetadata.rawRow(ocId: ocId)
        metadata.serverUrl = "https://old.example.com"
        metadata.fileName = "oldFileName.pdf"

        try Self.dbManager.insertForTesting(metadata)

        Self.dbManager.renameItemMetadata(
            ocId: ocId, newServerUrl: newServerUrl, newFileName: newFileName
        )

        let updatedMetadata = Self.dbManager.itemMetadata(ocId: ocId)
        XCTAssertEqual(updatedMetadata?.fileName, newFileName, "File name should be updated")
        XCTAssertEqual(updatedMetadata?.serverUrl, newServerUrl, "Server URL should be updated")
    }

    func testDeleteItemMetadatasBasedOnUpdate() throws {
        // Existing metadata in the database
        var existingMetadata1 = SendableItemMetadata.rawRow(ocId: "id-1")
        existingMetadata1.serverUrl = "https://example.com"
        existingMetadata1.fileName = "Existing.pdf"
        existingMetadata1.account = "TestAccount"
        existingMetadata1.downloaded = true
        existingMetadata1.uploaded = true

        var existingMetadata2 = SendableItemMetadata.rawRow(ocId: "id-2")
        existingMetadata2.serverUrl = "https://example.com"
        existingMetadata2.fileName = "Existing2.pdf"
        existingMetadata2.account = "TestAccount"
        existingMetadata2.downloaded = true
        existingMetadata2.uploaded = true

        var existingMetadata3 = SendableItemMetadata.rawRow(ocId: "id-3")
        // Different child path.
        existingMetadata3.serverUrl = "https://example.com/folder"
        existingMetadata3.fileName = "Existing3.pdf"
        existingMetadata3.account = "TestAccount"
        existingMetadata3.downloaded = true
        existingMetadata3.uploaded = true

        try Self.dbManager.insertForTesting(existingMetadata1)
        try Self.dbManager.insertForTesting(existingMetadata2)
        try Self.dbManager.insertForTesting(existingMetadata3)

        // Simulate updated metadata that leads to a deletion
        let updatedMetadatas = [existingMetadata1, existingMetadata3] // Only include 2 of the 3

        _ = try Self.dbManager.reconcileDepth1Read(
            account: "TestAccount",
            serverUrl: "https://example.com",
            updatedMetadatas: updatedMetadatas,
            keepExistingDownloadState: true,
            preserveDeletedTarget: false,
            recordVisit: true,
            listedWithoutStoredRow: [],
            storedAtListingStart: nil,
            readStartedAt: Date()
        )

        let remainingMetadatas = Self.dbManager.itemMetadatas(
            account: "TestAccount", underServerUrl: "https://example.com"
        )
        XCTAssertEqual(remainingMetadatas.filter(\.deleted).count, 1)
        XCTAssertEqual(remainingMetadatas.count(where: { !$0.deleted }), 2)

        XCTAssertNotNil(remainingMetadatas.first { $0.ocId == "id-1" })
        XCTAssertNotNil(remainingMetadatas.first { $0.ocId == "id-3" })
    }

    func testProcessItemMetadatasToUpdate_NewAndUpdatedSeparation() throws {
        let account = Account(
            user: "TestAccount", id: "taid", serverUrl: "https://example.com", password: "pass"
        )

        var parent = SendableItemMetadata.rawRow(ocId: "parent")
        parent.serverUrl = "https://example.com"
        parent.fileName = "Parent"
        parent.account = "TestAccount"
        parent.directory = true
        parent.downloaded = true
        parent.uploaded = true

        // Simulate existing metadata in the database
        var existingMetadata = SendableItemMetadata.rawRow(ocId: "id-1")
        existingMetadata.serverUrl = "https://example.com/Parent"
        existingMetadata.fileName = "File.pdf"
        existingMetadata.account = "TestAccount"
        existingMetadata.downloaded = true
        existingMetadata.uploaded = true

        // Simulate updated metadata that includes changes and a new entry
        var updatedParent = SendableItemMetadata(ocId: "parent", fileName: "Parent", account: account)
        updatedParent.directory = true

        var updatedMetadata =
            SendableItemMetadata(ocId: "id-1", fileName: "UpdatedFile.pdf", account: account)
        updatedMetadata.serverUrl = "https://example.com/Parent"

        var newMetadata =
            SendableItemMetadata(ocId: "id-2", fileName: "NewFile.pdf", account: account)
        newMetadata.serverUrl = "https://example.com/Parent"

        try Self.dbManager.insertForTesting(parent)
        try Self.dbManager.insertForTesting(existingMetadata)

        let results = try? Self.dbManager.reconcileDepth1Read(
            account: "TestAccount",
            serverUrl: "https://example.com/Parent",
            updatedMetadatas: [updatedParent, updatedMetadata, newMetadata],
            keepExistingDownloadState: true,
            preserveDeletedTarget: false,
            recordVisit: true,
            listedWithoutStoredRow: [],
            storedAtListingStart: nil,
            readStartedAt: Date()
        ).changes

        XCTAssertEqual(results?.created.count, 1, "Should create one new metadata")
        XCTAssertEqual(results?.updated.count, 2, "Should update two existing metadata")
        XCTAssertEqual(
            results?.created.first?.ocId, "id-2", "New metadata ocId should be 'id-2'"
        )
        XCTAssertEqual(
            results?.updated.last?.fileName,
            "UpdatedFile.pdf",
            "Updated metadata should have the new file name"
        )
    }

    func testUnuploadedItemsAreNotDeletedDuringUpdate() throws {
        let testAccount = Self.account.ncKitAccount
        let testServerUrl = Self.account.davFilesUrl
        // 1. Item that exists locally and is marked as uploaded
        var uploadedItem = SendableItemMetadata.rawRow(ocId: "ocid-uploaded-123")
        uploadedItem.serverUrl = testServerUrl
        uploadedItem.fileName = "SyncedFile.txt"
        uploadedItem.account = testAccount
        uploadedItem.downloaded = true
        uploadedItem.uploaded = true // IMPORTANT: Marked as uploaded

        // 2. Item that exists locally but is NOT marked as uploaded (e.g., new local file)
        var unuploadedItem = SendableItemMetadata.rawRow(ocId: "ocid-local-456") // May or may not have ocId yet
        unuploadedItem.serverUrl = testServerUrl
        unuploadedItem.fileName = "NewLocalFile.txt"
        unuploadedItem.account = testAccount
        unuploadedItem.downloaded = true
        unuploadedItem.uploaded = false // IMPORTANT: Not marked as uploaded
        unuploadedItem.status = Status.normal.rawValue // Ensure it's not in a transient state if relevant

        var rootMetadata = SendableItemMetadata(ocId: "root", fileName: "", account: Self.account)
        rootMetadata.directory = true

        Self.dbManager.addItemMetadata(rootMetadata)

        try Self.dbManager.insertForTesting(uploadedItem)
        try Self.dbManager.insertForTesting(unuploadedItem)

        XCTAssertEqual(Self.dbManager.allItemMetadatasForTesting().filter {
            $0.account == testAccount && $0.serverUrl == testServerUrl
        }.count, 3)

        // Simulate an update from the server that contains NEITHER of these items.
        // This means the server thinks 'SyncedFile.txt' was deleted,
        // and it doesn't know about 'NewLocalFile.txt' yet.
        let updatedMetadatasFromServer = [rootMetadata]

        let results = try? Self.dbManager.reconcileDepth1Read(
            account: testAccount,
            serverUrl: testServerUrl,
            updatedMetadatas: updatedMetadatasFromServer,
            keepExistingDownloadState: true, // Value doesn't strictly matter for this test logic
            preserveDeletedTarget: false,
            recordVisit: true,
            listedWithoutStoredRow: [],
            storedAtListingStart: nil,
            readStartedAt: Date()
        ).changes

        // --- Assertion ---
        let remainingMetadatas = Self.dbManager.allItemMetadatasForTesting()
            .filter { $0.account == testAccount && $0.serverUrl == testServerUrl }

        // Check the returned delete list (based on the copy made before deletion)
        XCTAssertEqual(results?.deleted.count, 1, "Should identify the uploaded item as deleted.")
        XCTAssertEqual(results?.deleted.first?.ocId, "ocid-uploaded-123", "The correct uploaded item should be marked for deletion.")
        XCTAssertTrue(results?.deleted.first?.uploaded ?? false, "The item marked for deletion should have uploaded=true")

        // Check the actual database state after the write transaction
        XCTAssertEqual(remainingMetadatas.filter(\.deleted).count, 1)
        XCTAssertEqual(remainingMetadatas.count(where: { !$0.deleted }), 2)

        let survivingItem = remainingMetadatas.last { !$0.deleted && !$0.directory }
        XCTAssertNotNil(survivingItem, "An item should survive.")
        XCTAssertEqual(survivingItem?.ocId, "ocid-local-456", "The surviving item should be the unuploaded one.")
        XCTAssertEqual(survivingItem?.fileName, "NewLocalFile.txt", "Filename should match the unuploaded item.")
        XCTAssertFalse(try XCTUnwrap(survivingItem?.uploaded), "The surviving item must be the one marked uploaded = false.")

        // Check other return values are empty as expected
        XCTAssertTrue(results?.created.isEmpty ?? true, "No new items should have been created.")
        XCTAssertTrue(results?.updated.isEmpty ?? true, "No items should have been updated.")
    }

    func testDirectoryMetadataRetrieval() throws {
        let account = "TestAccount"
        let serverUrl = "https://cloud.example.com/files/documents"
        let directoryFileName = "documents"
        var metadata = SendableItemMetadata.rawRow(ocId: "dir-1")
        metadata.account = account
        metadata.serverUrl = "https://cloud.example.com/files"
        metadata.fileName = directoryFileName
        metadata.directory = true

        try Self.dbManager.insertForTesting(metadata)

        let retrievedMetadata = Self.dbManager.itemMetadata(
            account: account, locatedAtRemoteUrl: serverUrl
        )
        XCTAssertNotNil(retrievedMetadata, "Should retrieve directory metadata")
        XCTAssertEqual(
            retrievedMetadata?.fileName, directoryFileName, "Should match the directory file name"
        )
    }

    func testChildItemsForDirectory() throws {
        var directoryMetadata = SendableItemMetadata.rawRow(ocId: "dir-1")
        directoryMetadata.account = "TestAccount"
        directoryMetadata.serverUrl = "https://cloud.example.com/files"
        directoryMetadata.fileName = "documents"
        directoryMetadata.directory = true

        var childMetadata = SendableItemMetadata.rawRow(ocId: "item-1")
        childMetadata.account = "TestAccount"
        childMetadata.serverUrl = "https://cloud.example.com/files/documents"
        childMetadata.fileName = "report.pdf"

        try Self.dbManager.insertForTesting(directoryMetadata)
        try Self.dbManager.insertForTesting(childMetadata)

        let children = Self.dbManager.childItems(
            directoryMetadata: directoryMetadata
        )
        XCTAssertEqual(children.count, 1, "Should return one child item")
        XCTAssertEqual(
            children.first?.fileName, "report.pdf", "Should match the child item's file name"
        )
    }

    func testChildItemsForDirectoryMatchesCanonicalEquivalentPath() throws {
        var directoryMetadata = SendableItemMetadata.rawRow(ocId: "canonical-dir")
        directoryMetadata.account = Self.account.ncKitAccount
        directoryMetadata.serverUrl = Self.account.davFilesUrl
        directoryMetadata.fileName = "pr\u{00EA}t"
        directoryMetadata.directory = true

        var childMetadata = SendableItemMetadata.rawRow(ocId: "canonical-child")
        childMetadata.account = Self.account.ncKitAccount
        childMetadata.serverUrl = "\(Self.account.davFilesUrl)/pre\u{0302}t"
        childMetadata.fileName = "report.pdf"

        try Self.dbManager.insertForTesting(directoryMetadata)
        try Self.dbManager.insertForTesting(childMetadata)

        let children = Self.dbManager.childItems(
            directoryMetadata: directoryMetadata
        )
        XCTAssertEqual(children.map(\.ocId), ["canonical-child"])
    }

    func testTrashedItemMetadatasMatchesCanonicalEquivalentDescendantPath() throws {
        var metadata = SendableItemMetadata.rawRow(ocId: "canonical-trash-item")
        metadata.account = Self.account.ncKitAccount
        metadata.serverUrl = "\(Self.account.trashUrl)/pre\u{0302}t"
        metadata.fileName = "report.pdf"

        try Self.dbManager.insertForTesting(metadata)

        let trashedItems = Self.dbManager.trashedItemMetadatas(account: Self.account)
        XCTAssertEqual(trashedItems.map(\.ocId), ["canonical-trash-item"])
    }

    func testDeleteDirectoryAndSubdirectoriesMetadata() throws {
        var directoryMetadata = SendableItemMetadata.rawRow(ocId: "dir-1")
        directoryMetadata.account = "TestAccount"
        directoryMetadata.serverUrl = "https://cloud.example.com/files"
        directoryMetadata.fileName = "documents"
        directoryMetadata.directory = true

        var childMetadata = SendableItemMetadata.rawRow(ocId: "item-1")
        childMetadata.account = "TestAccount"
        childMetadata.serverUrl = "https://cloud.example.com/files/documents"
        childMetadata.fileName = "report.pdf"

        try Self.dbManager.insertForTesting(directoryMetadata)
        try Self.dbManager.insertForTesting(childMetadata)

        let deletedMetadatas = Self.dbManager.deleteDirectoryAndSubdirectoriesMetadata(
            ocId: "dir-1"
        )
        XCTAssertNotNil(deletedMetadatas, "Should return a list of deleted metadatas")
        XCTAssertEqual(deletedMetadatas?.count, 2, "Should delete the directory and its child")
    }

    func testRenameDirectoryAndPropagateToChildren() throws {
        var directoryMetadata = SendableItemMetadata.rawRow(ocId: "dir-1")
        directoryMetadata.account = "TestAccount"
        directoryMetadata.serverUrl = "https://cloud.example.com/files"
        directoryMetadata.fileName = "documents"
        directoryMetadata.directory = true

        var childMetadata = SendableItemMetadata.rawRow(ocId: "item-1")
        childMetadata.account = "TestAccount"
        childMetadata.serverUrl = "https://cloud.example.com/files/documents"
        childMetadata.fileName = "report.pdf"

        try Self.dbManager.insertForTesting(directoryMetadata)
        try Self.dbManager.insertForTesting(childMetadata)

        let updatedChildren = Self.dbManager.renameDirectoryAndPropagateToChildren(
            ocId: "dir-1",
            newServerUrl: "https://cloud.example.com/office",
            newFileName: "files"
        )

        XCTAssertNotNil(updatedChildren, "Should return updated children metadatas")
        XCTAssertEqual(updatedChildren?.count, 1, "Should include one child")
        XCTAssertEqual(
            updatedChildren?.first?.serverUrl,
            "https://cloud.example.com/office/files",
            "Should update serverUrl of child items"
        )
    }

    func testRenameDirectoryAndPropagateToChildrenMatchesCanonicalEquivalentPath() throws {
        var directoryMetadata = SendableItemMetadata.rawRow(ocId: "canonical-rename-dir")
        directoryMetadata.account = Self.account.ncKitAccount
        directoryMetadata.serverUrl = Self.account.davFilesUrl
        directoryMetadata.fileName = "pr\u{00EA}t"
        directoryMetadata.directory = true

        var childMetadata = SendableItemMetadata.rawRow(ocId: "canonical-rename-child")
        childMetadata.account = Self.account.ncKitAccount
        childMetadata.serverUrl = "\(Self.account.davFilesUrl)/pre\u{0302}t"
        childMetadata.fileName = "report.pdf"

        try Self.dbManager.insertForTesting(directoryMetadata)
        try Self.dbManager.insertForTesting(childMetadata)

        let updatedChildren = Self.dbManager.renameDirectoryAndPropagateToChildren(
            ocId: directoryMetadata.ocId,
            newServerUrl: Self.account.davFilesUrl,
            newFileName: "office"
        )

        XCTAssertEqual(updatedChildren?.map(\.ocId), ["canonical-rename-child"])
        XCTAssertEqual(
            Self.dbManager.itemMetadata(ocId: childMetadata.ocId)?.serverUrl,
            "\(Self.account.davFilesUrl)/office"
        )
    }

    func testErrorOnDirectoryMetadataNotFound() {
        let nonExistentServerUrl = "https://cloud.example.com/nonexistent"
        let directoryMetadata = Self.dbManager.itemMetadata(
            account: "TestAccount", locatedAtRemoteUrl: nonExistentServerUrl
        )
        XCTAssertNil(directoryMetadata, "Should return nil when directory metadata is not found")
    }

    func testChildItemsForRootDirectory() throws {
        let rootMetadata = SendableItemMetadata(
            ocId: NSFileProviderItemIdentifier.rootContainer.rawValue,
            fileName: "",
            account: Account(
                user: "TestAccount",
                id: "ta",
                serverUrl: "https://cloud.example.com/files",
                password: ""
            )
        ) // Do not write, we do not track root container

        var childMetadata = SendableItemMetadata.rawRow(ocId: "item-1")
        childMetadata.account = "TestAccount"
        childMetadata.serverUrl = rootMetadata.serverUrl
        childMetadata.fileName = "report.pdf"

        try Self.dbManager.insertForTesting(childMetadata)

        let children = Self.dbManager.childItems(directoryMetadata: rootMetadata)
        XCTAssertEqual(children.count, 1, "Should return one child item for the root directory")
        XCTAssertEqual(
            children.first?.fileName,
            "report.pdf",
            "Should match the child item's file name for root directory"
        )
    }

    func testDeleteNestedDirectoriesAndSubdirectoriesMetadata() throws {
        // Create nested directories and their child items
        var rootDirectoryMetadata = SendableItemMetadata.rawRow(ocId: "dir-1")
        rootDirectoryMetadata.account = "TestAccount"
        rootDirectoryMetadata.serverUrl = "https://cloud.example.com/files"
        rootDirectoryMetadata.fileName = "documents"
        rootDirectoryMetadata.directory = true

        var nestedDirectoryMetadata = SendableItemMetadata.rawRow(ocId: "dir-2")
        nestedDirectoryMetadata.account = "TestAccount"
        nestedDirectoryMetadata.serverUrl = "https://cloud.example.com/files/documents"
        nestedDirectoryMetadata.fileName = "projects"
        nestedDirectoryMetadata.directory = true

        var childMetadata = SendableItemMetadata.rawRow(ocId: "item-1")
        childMetadata.account = "TestAccount"
        childMetadata.serverUrl = "https://cloud.example.com/files/documents/projects"
        childMetadata.fileName = "report.pdf"

        try Self.dbManager.insertForTesting(rootDirectoryMetadata)
        try Self.dbManager.insertForTesting(nestedDirectoryMetadata)
        try Self.dbManager.insertForTesting(childMetadata)

        let deletedMetadatas = Self.dbManager.deleteDirectoryAndSubdirectoriesMetadata(
            ocId: "dir-1"
        )
        XCTAssertNotNil(deletedMetadatas, "Should return a list of deleted metadatas")
        XCTAssertEqual(
            deletedMetadatas?.count,
            3,
            "Should delete the root directory, nested directory, and its child"
        )
    }

    func testRecursiveRenameOfDirectoriesAndChildItems() throws {
        // Setup a complex directory structure
        var rootDirectoryMetadata = SendableItemMetadata.rawRow(ocId: "dir-1")
        rootDirectoryMetadata.account = "TestAccount"
        rootDirectoryMetadata.serverUrl = "https://cloud.example.com/files"
        rootDirectoryMetadata.fileName = "documents"
        rootDirectoryMetadata.directory = true

        var nestedDirectoryMetadata = SendableItemMetadata.rawRow(ocId: "dir-2")
        nestedDirectoryMetadata.account = "TestAccount"
        nestedDirectoryMetadata.serverUrl = "https://cloud.example.com/files/documents"
        nestedDirectoryMetadata.fileName = "projects"
        nestedDirectoryMetadata.directory = true

        var childMetadata = SendableItemMetadata.rawRow(ocId: "item-1")
        childMetadata.account = "TestAccount"
        childMetadata.serverUrl = "https://cloud.example.com/files/documents/projects"
        childMetadata.fileName = "report.pdf"

        try Self.dbManager.insertForTesting(rootDirectoryMetadata)
        try Self.dbManager.insertForTesting(nestedDirectoryMetadata)
        try Self.dbManager.insertForTesting(childMetadata)

        let updatedChildren = Self.dbManager.renameDirectoryAndPropagateToChildren(
            ocId: "dir-1",
            newServerUrl: "https://cloud.example.com/storage",
            newFileName: "files"
        )

        XCTAssertNotNil(updatedChildren, "Should return updated children metadatas")
        XCTAssertEqual(updatedChildren?.count, 2, "Should include the nested directory and child item")
        XCTAssertTrue(
            updatedChildren?.contains { $0.serverUrl.contains("/storage/files/") } ?? false,
            "Should update serverUrl of all child items to reflect new directory path"
        )
    }

    func testDeletingDirectoryWithNoChildren() throws {
        var directoryMetadata = SendableItemMetadata.rawRow(ocId: "dir-1")
        directoryMetadata.account = "TestAccount"
        directoryMetadata.serverUrl = "https://cloud.example.com/files"
        directoryMetadata.fileName = "empty"
        directoryMetadata.directory = true

        try Self.dbManager.insertForTesting(directoryMetadata)

        let deletedMetadatas = Self.dbManager.deleteDirectoryAndSubdirectoriesMetadata(
            ocId: "dir-1"
        )
        XCTAssertNotNil(
            deletedMetadatas,
            "Should return a list of deleted metadatas even if the directory has no children"
        )
        XCTAssertEqual(
            deletedMetadatas?.count,
            1,
            "Should only delete the directory itself as there are no children"
        )
    }

    func testRenamingDirectoryWithComplexNestedStructure() throws {
        // Create a complex nested directory structure
        var rootDirectoryMetadata = SendableItemMetadata.rawRow(ocId: "dir-1")
        rootDirectoryMetadata.account = "TestAccount"
        rootDirectoryMetadata.serverUrl = "https://cloud.example.com/files"
        rootDirectoryMetadata.fileName = "dir-1"
        rootDirectoryMetadata.directory = true

        var nestedDirectoryMetadata = SendableItemMetadata.rawRow(ocId: "dir-2")
        nestedDirectoryMetadata.account = "TestAccount"
        nestedDirectoryMetadata.serverUrl = "https://cloud.example.com/files/dir-1"
        nestedDirectoryMetadata.fileName = "dir-2"
        nestedDirectoryMetadata.directory = true

        var deepNestedDirectoryMetadata = SendableItemMetadata.rawRow(ocId: "dir-3")
        deepNestedDirectoryMetadata.account = "TestAccount"
        deepNestedDirectoryMetadata.serverUrl = "https://cloud.example.com/files/dir-1/dir-2"
        deepNestedDirectoryMetadata.fileName = "dir-3"
        deepNestedDirectoryMetadata.directory = true

        try Self.dbManager.insertForTesting(rootDirectoryMetadata)
        try Self.dbManager.insertForTesting(nestedDirectoryMetadata)
        try Self.dbManager.insertForTesting(deepNestedDirectoryMetadata)

        let updatedChildren = Self.dbManager.renameDirectoryAndPropagateToChildren(
            ocId: "dir-1",
            newServerUrl: "https://cloud.example.com/storage",
            newFileName: "archives"
        )

        XCTAssertNotNil(updatedChildren, "Should return updated children metadatas")
        XCTAssertEqual(updatedChildren?.count, 2, "Should include both nested directories")
        XCTAssertTrue(
            updatedChildren?.allSatisfy { $0.serverUrl.contains("/storage/archives") } ?? false,
            "All children should have their serverUrl updated correctly"
        )
    }

    func testFindingItemBasedOnRemotePath() throws {
        let account = "TestAccount"
        let filename = "super duper new file"
        let parentUrl = "https://cloud.example.com/files/my great and incredible dir/dir-2"
        let fullUrl = parentUrl + "/" + filename

        var deepNestedDirectoryMetadata = SendableItemMetadata.rawRow(ocId: filename)
        deepNestedDirectoryMetadata.account = account
        deepNestedDirectoryMetadata.serverUrl = parentUrl
        deepNestedDirectoryMetadata.fileName = filename
        deepNestedDirectoryMetadata.directory = true

        try Self.dbManager.insertForTesting(deepNestedDirectoryMetadata)

        XCTAssertNotNil(Self.dbManager.itemMetadata(account: account, locatedAtRemoteUrl: fullUrl))
    }

    func testFindingItemBasedOnRemotePathInDirectoryWithHashtagInName() throws {
        let account = "TestAccount"
        let filename = "super duper new file"
        let parentUrl = "https://cloud.example.com/files/my great and # dir/dir-2"
        let fullUrl = parentUrl + "/" + filename

        var deepNestedDirectoryMetadata = SendableItemMetadata.rawRow(ocId: filename)
        deepNestedDirectoryMetadata.account = account
        deepNestedDirectoryMetadata.serverUrl = parentUrl
        deepNestedDirectoryMetadata.fileName = filename
        deepNestedDirectoryMetadata.directory = true

        try Self.dbManager.insertForTesting(deepNestedDirectoryMetadata)

        XCTAssertNotNil(Self.dbManager.itemMetadata(account: account, locatedAtRemoteUrl: fullUrl))
    }

    func testFindingItemBasedOnRemotePathInDirectoryWithQuestionMarkInName() throws {
        let account = "TestAccount"
        let filename = "super duper new file"
        let parentUrl = "https://cloud.example.com/files/my great and incredible dir ?/dir-2"
        let fullUrl = parentUrl + "/" + filename

        var deepNestedDirectoryMetadata = SendableItemMetadata.rawRow(ocId: filename)
        deepNestedDirectoryMetadata.account = account
        deepNestedDirectoryMetadata.serverUrl = parentUrl
        deepNestedDirectoryMetadata.fileName = filename
        deepNestedDirectoryMetadata.directory = true

        try Self.dbManager.insertForTesting(deepNestedDirectoryMetadata)

        XCTAssertNotNil(Self.dbManager.itemMetadata(account: account, locatedAtRemoteUrl: fullUrl))
    }

    func testFindingItemBasedOnCanonicallyEquivalentRemotePath() {
        let account = "TestAccount"
        let parentUrl = "https://cloud.example.com/files"
        let nfcFileName = "pr\u{00EA}t.pdf"
        let nfdFileName = "pre\u{0302}t.pdf"
        var metadata = SendableItemMetadata(ocId: "nfc-item", fileName: nfcFileName, account: Self.account)
        metadata.account = account
        metadata.serverUrl = parentUrl

        Self.dbManager.addItemMetadata(metadata)

        let result = Self.dbManager.itemMetadata(
            account: account,
            locatedAtRemoteUrl: parentUrl + "/" + nfdFileName
        )

        XCTAssertEqual(result?.ocId, metadata.ocId)
        XCTAssertEqual(result?.fileName, nfcFileName)
    }

    func testCanonicalPathDeduplicationPreservesIncomingRemoteSpelling() {
        let account = "TestAccount"
        let parentUrl = "https://cloud.example.com/files"
        let nfcFileName = "pr\u{00EA}t.pdf"
        let nfdFileName = "pre\u{0302}t.pdf"
        var existing = SendableItemMetadata(ocId: "nfc-item", fileName: nfcFileName, account: Self.account)
        existing.account = account
        existing.serverUrl = parentUrl
        existing.syncTime = Date(timeIntervalSince1970: 1)
        Self.dbManager.addItemMetadata(existing)

        var incoming = existing
        incoming.ocId = "nfd-item"
        incoming.fileName = nfdFileName
        incoming.fileNameView = nfdFileName
        incoming.syncTime = Date(timeIntervalSince1970: 2)
        Self.dbManager.addItemMetadata(incoming)

        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: "nfc-item")?.deleted, true)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: "nfd-item")?.fileName, nfdFileName)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: "nfd-item")?.remotePath(), parentUrl + "/" + nfdFileName)
    }

    func testKeepDownloadedSetting() throws {
        var existingMetadata = SendableItemMetadata.rawRow(ocId: "id-1")
        existingMetadata.fileName = "File.pdf"
        existingMetadata.account = "TestAccount"
        existingMetadata.serverUrl = "https://example.com"
        XCTAssertFalse(existingMetadata.keepDownloaded)

        try Self.dbManager.insertForTesting(existingMetadata)

        let sendable = existingMetadata
        var updatedMetadata =
            try XCTUnwrap(Self.dbManager.set(keepDownloaded: true, for: sendable))
        XCTAssertTrue(updatedMetadata.keepDownloaded)

        updatedMetadata.keepDownloaded = false
        let finalMetadata =
            try XCTUnwrap(Self.dbManager.set(keepDownloaded: false, for: updatedMetadata))
        XCTAssertFalse(finalMetadata.keepDownloaded)
    }

    func testKeepDownloadedRetainedDuringDepth1ReadUpdate() throws {
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")

        // Create initial metadata with keepDownloaded = true
        var initialMetadata = SendableItemMetadata(ocId: "test-keep-downloaded", fileName: "test.txt", account: account)
        initialMetadata.downloaded = true
        initialMetadata.uploaded = true
        initialMetadata.keepDownloaded = true
        initialMetadata.etag = "old-etag"

        Self.dbManager.addItemMetadata(initialMetadata)

        // Verify initial state
        let storedMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "test-keep-downloaded"))
        XCTAssertTrue(storedMetadata.keepDownloaded, "Initial keepDownloaded should be true")
        XCTAssertTrue(storedMetadata.downloaded, "Initial downloaded should be true")

        // Update metadata with new etag (simulating server update)
        var updatedMetadata = initialMetadata
        updatedMetadata.etag = "new-etag"
        updatedMetadata.keepDownloaded = false // This would be the case when converting from NKFile

        let result = try? Self.dbManager.reconcileDepth1Read(
            account: account.ncKitAccount,
            serverUrl: account.davFilesUrl,
            updatedMetadatas: [updatedMetadata],
            keepExistingDownloadState: true,
            preserveDeletedTarget: false,
            recordVisit: true,
            listedWithoutStoredRow: [],
            storedAtListingStart: nil,
            readStartedAt: Date()
        ).changes

        XCTAssertEqual(result?.created.isEmpty, true, "Should create no new metadatas")
        XCTAssertEqual(result?.updated.isEmpty, false, "Should update existing metadata")

        // Verify keepDownloaded is retained
        let finalMetadata = try XCTUnwrap(result?.updated.first)
        XCTAssertTrue(finalMetadata.keepDownloaded, "keepDownloaded should be retained during update")
        XCTAssertTrue(finalMetadata.downloaded, "downloaded should be retained during update")
        XCTAssertEqual(finalMetadata.etag, "new-etag", "etag should be updated")

        // Verify in database
        let dbMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "test-keep-downloaded"))
        XCTAssertTrue(dbMetadata.keepDownloaded, "keepDownloaded should be retained in database")
    }

    func testKeepDownloadedRetainedWithKeepExistingDownloadStateFalse() throws {
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")

        // Create initial metadata with keepDownloaded = true
        var initialMetadata = SendableItemMetadata(ocId: "test-keep-downloaded-false", fileName: "test.txt", account: account)
        initialMetadata.downloaded = true
        initialMetadata.uploaded = true
        initialMetadata.keepDownloaded = true
        initialMetadata.etag = "old-etag"

        Self.dbManager.addItemMetadata(initialMetadata)

        // Update metadata with new etag
        var updatedMetadata = initialMetadata
        updatedMetadata.etag = "new-etag"
        updatedMetadata.keepDownloaded = false // This would be the case when converting from NKFile
        updatedMetadata.downloaded = false // Set to false to test keepDownloaded retention

        let result = try? Self.dbManager.reconcileDepth1Read(
            account: account.ncKitAccount,
            serverUrl: account.davFilesUrl,
            updatedMetadatas: [updatedMetadata],
            keepExistingDownloadState: false, // Even when not keeping download state
            preserveDeletedTarget: false,
            recordVisit: true,
            listedWithoutStoredRow: [],
            storedAtListingStart: nil,
            readStartedAt: Date()
        ).changes

        XCTAssertEqual(result?.updated.isEmpty, false, "Should update existing metadata")

        // Verify keepDownloaded is still retained even when keepExistingDownloadState is false
        let finalMetadata = try XCTUnwrap(result?.updated.first)
        XCTAssertTrue(finalMetadata.keepDownloaded, "keepDownloaded should be retained regardless of keepExistingDownloadState")
        XCTAssertEqual(finalMetadata.downloaded, false, "downloaded should not be retained when keepExistingDownloadState is false")
    }

    func testKeepDownloadedRetainedInReadTargetMetadata() throws {
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")

        // Create existing metadata with keepDownloaded = true
        var existingMetadata = SendableItemMetadata(ocId: "read-target-test", fileName: "target.txt", account: account)
        existingMetadata.keepDownloaded = true
        existingMetadata.downloaded = true
        existingMetadata.status = Status.normal.rawValue

        Self.dbManager.addItemMetadata(existingMetadata)

        // Create new read target metadata (simulating reading from server)
        var readTargetMetadata = SendableItemMetadata(ocId: "read-target-test", fileName: "target.txt", account: account)
        readTargetMetadata.etag = "new-etag"
        readTargetMetadata.keepDownloaded = false // Would be false when created from NKFile
        readTargetMetadata.downloaded = false

        // This simulates the path in reconcileDepth1Read where readTargetMetadata
        // is processed and existing properties should be retained
        let result = try? Self.dbManager.reconcileDepth1Read(
            account: account.ncKitAccount,
            serverUrl: account.davFilesUrl,
            updatedMetadatas: [readTargetMetadata],
            keepExistingDownloadState: true,
            preserveDeletedTarget: false,
            recordVisit: true,
            listedWithoutStoredRow: [],
            storedAtListingStart: nil,
            readStartedAt: Date()
        ).changes

        let updatedMetadata = try XCTUnwrap(result?.updated.first)
        XCTAssertTrue(updatedMetadata.keepDownloaded, "keepDownloaded should be retained in read target metadata")
        XCTAssertTrue(updatedMetadata.downloaded, "downloaded should be retained when keepExistingDownloadState is true")
    }

    func testKeepDownloadedNotInheritedWhenNoPinnedAncestor() throws {
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")

        // Create completely new metadata (not existing in database) with no
        // pinned ancestor: neither a parent row nor a pinned root container.
        var newMetadata = SendableItemMetadata(ocId: "new-item", fileName: "new.txt", account: account)
        newMetadata.etag = "initial-etag"
        newMetadata.keepDownloaded = false

        let result = try? Self.dbManager.reconcileDepth1Read(
            account: account.ncKitAccount,
            serverUrl: account.davFilesUrl,
            updatedMetadatas: [newMetadata],
            keepExistingDownloadState: true,
            preserveDeletedTarget: false,
            recordVisit: true,
            listedWithoutStoredRow: [],
            storedAtListingStart: nil,
            readStartedAt: Date()
        ).changes

        XCTAssertEqual(result?.created.isEmpty, false, "Should create new metadata")
        XCTAssertEqual(result?.updated.isEmpty, true, "Should not update any metadata")

        let createdMetadata = try XCTUnwrap(result?.created.first)
        XCTAssertFalse(createdMetadata.keepDownloaded, "keepDownloaded should remain false when no pinned ancestor exists")

        // Verify in database
        let dbMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "new-item"))
        XCTAssertFalse(dbMetadata.keepDownloaded, "keepDownloaded should be false in database when no pinned ancestor exists")
    }

    func testKeepDownloadedInheritedFromPinnedParentForNewMetadata() throws {
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")

        // Parent folder under the user's home, pinned.
        var parentFolder = SendableItemMetadata(ocId: "pinned-parent", fileName: "pinned", account: account)
        parentFolder.directory = true
        parentFolder.uploaded = true
        parentFolder.keepDownloaded = true
        parentFolder.etag = "parent-etag"

        Self.dbManager.addItemMetadata(parentFolder)

        // New child appearing remotely inside the pinned folder. Its
        // `serverUrl` is the parent's full path. `keepDownloaded` starts
        // `false`, mirroring what `NKFile.toItemMetadata()` produces.
        let parentRemotePath = account.davFilesUrl + "/pinned"
        var newChild = SendableItemMetadata(ocId: "fresh-child", fileName: "child.txt", account: account)
        newChild.serverUrl = parentRemotePath
        newChild.etag = "child-etag"
        newChild.keepDownloaded = false

        let result = try? Self.dbManager.reconcileDepth1Read(
            account: account.ncKitAccount,
            serverUrl: parentRemotePath,
            updatedMetadatas: [parentFolder, newChild],
            keepExistingDownloadState: true,
            preserveDeletedTarget: false,
            recordVisit: true,
            listedWithoutStoredRow: [],
            storedAtListingStart: nil,
            readStartedAt: Date()
        ).changes

        let createdChild = try XCTUnwrap(result?.created.first(where: { $0.ocId == "fresh-child" }))
        XCTAssertTrue(createdChild.keepDownloaded, "keepDownloaded should be inherited from pinned parent for new items")

        let dbChild = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "fresh-child"))
        XCTAssertTrue(dbChild.keepDownloaded, "Inherited keepDownloaded should be persisted to the database")
    }

    func testPaginatedMetadataInheritsPinnedParentForNewItem() throws {
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")

        // Pinned parent folder.
        var parentFolder = SendableItemMetadata(ocId: "preserving-parent", fileName: "pinned", account: account)
        parentFolder.directory = true
        parentFolder.uploaded = true
        parentFolder.keepDownloaded = true

        Self.dbManager.addItemMetadata(parentFolder)

        // Fresh child inside the pinned folder, exactly as it would arrive
        // from `NKFile.toItemMetadata()` (keepDownloaded = false).
        var freshChild = SendableItemMetadata(ocId: "preserving-child", fileName: "child.txt", account: account)
        freshChild.serverUrl = account.davFilesUrl + "/pinned"
        freshChild.keepDownloaded = false

        let page = try XCTUnwrap(Self.dbManager.persistPaginatedMetadata(target: nil, children: [freshChild]))
        XCTAssertEqual(page.count, 1)
        let written = try XCTUnwrap(page.first)

        XCTAssertTrue(written.keepDownloaded, "keepDownloaded should be inherited from pinned parent on first insert")

        let dbChild = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "preserving-child"))
        XCTAssertTrue(dbChild.keepDownloaded, "Inherited keepDownloaded should be persisted to the database")
    }

    func testPaginatedMetadataDoesNotInheritFromUnpinnedParent() throws {
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")

        // Unpinned parent folder.
        var parentFolder = SendableItemMetadata(ocId: "unpinned-parent", fileName: "regular", account: account)
        parentFolder.directory = true
        parentFolder.uploaded = true
        parentFolder.keepDownloaded = false

        Self.dbManager.addItemMetadata(parentFolder)

        var freshChild = SendableItemMetadata(ocId: "unpinned-child", fileName: "child.txt", account: account)
        freshChild.serverUrl = account.davFilesUrl + "/regular"
        freshChild.keepDownloaded = false

        let page = try XCTUnwrap(Self.dbManager.persistPaginatedMetadata(target: nil, children: [freshChild]))
        XCTAssertEqual(page.count, 1)
        let written = try XCTUnwrap(page.first)

        XCTAssertFalse(written.keepDownloaded, "keepDownloaded should remain false when parent is not pinned")

        let dbChild = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "unpinned-child"))
        XCTAssertFalse(dbChild.keepDownloaded, "Unpinned parent must not flip the child's keepDownloaded in the database")
    }

    func testKeepDownloadedRetainedWithMultipleItems() throws {
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")

        var parentFolder = SendableItemMetadata(ocId: "pf", fileName: "pf", account: account)
        parentFolder.uploaded = true
        parentFolder.etag = "old-pf"

        // Create multiple items with different keepDownloaded states
        var item1 = SendableItemMetadata(ocId: "multi-1", fileName: "file1.txt", account: account)
        item1.keepDownloaded = true
        item1.downloaded = true
        item1.uploaded = true
        item1.etag = "old-1"
        item1.serverUrl = account.davFilesUrl.appending("/pf")

        var item2 = SendableItemMetadata(ocId: "multi-2", fileName: "file2.txt", account: account)
        item2.keepDownloaded = false
        item2.downloaded = false
        item2.uploaded = true
        item2.etag = "old-2"
        item2.serverUrl = account.davFilesUrl.appending("/pf")

        var item3 = SendableItemMetadata(ocId: "multi-3", fileName: "file3.txt", account: account)
        item3.keepDownloaded = true
        item3.downloaded = false
        item3.uploaded = true
        item3.etag = "old-3"
        item3.serverUrl = account.davFilesUrl.appending("/pf")

        Self.dbManager.addItemMetadata(parentFolder)
        Self.dbManager.addItemMetadata(item1)
        Self.dbManager.addItemMetadata(item2)
        Self.dbManager.addItemMetadata(item3)

        // Update all items with new etags
        var updatedParentFolder = parentFolder
        updatedParentFolder.etag = "new-pf"

        var updatedItem1 = item1
        updatedItem1.etag = "new-1"
        updatedItem1.keepDownloaded = false // Would be reset when converting from NKFile

        var updatedItem2 = item2
        updatedItem2.etag = "new-2"
        updatedItem2.keepDownloaded = false

        var updatedItem3 = item3
        updatedItem3.etag = "new-3"
        updatedItem3.keepDownloaded = false

        let result = try? Self.dbManager.reconcileDepth1Read(
            account: account.ncKitAccount,
            serverUrl: account.davFilesUrl.appending("/pf"),
            updatedMetadatas: [updatedParentFolder, updatedItem1, updatedItem2, updatedItem3],
            keepExistingDownloadState: true,
            preserveDeletedTarget: false,
            recordVisit: true,
            listedWithoutStoredRow: [],
            storedAtListingStart: nil,
            readStartedAt: Date()
        ).changes

        XCTAssertEqual(result?.updated.count, 4, "Should update all four items")

        // Verify each item's keepDownloaded state is correctly retained
        let updatedMetadatas = try XCTUnwrap(result?.updated)

        let finalItem1 = try XCTUnwrap(updatedMetadatas.first { $0.ocId == "multi-1" })
        XCTAssertTrue(finalItem1.keepDownloaded, "Item 1 should retain keepDownloaded = true")

        let finalItem2 = try XCTUnwrap(updatedMetadatas.first { $0.ocId == "multi-2" })
        XCTAssertFalse(finalItem2.keepDownloaded, "Item 2 should retain keepDownloaded = false")

        let finalItem3 = try XCTUnwrap(updatedMetadatas.first { $0.ocId == "multi-3" })
        XCTAssertTrue(finalItem3.keepDownloaded, "Item 3 should retain keepDownloaded = true")
    }

    func testParentItemIdentifierWithRemoteFallback() async throws {
        let rootItem = MockRemoteItem.rootItem(account: Self.account)

        let remoteFolder = MockRemoteItem(
            identifier: "folder",
            versionIdentifier: "NEW",
            name: "folder",
            remotePath: Self.account.davFilesUrl + "/folder",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )

        let remoteItem = MockRemoteItem(
            identifier: "item",
            versionIdentifier: "NEW",
            name: "item",
            remotePath: Self.account.davFilesUrl + "/folder/item",
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )

        rootItem.children = [remoteFolder]
        remoteFolder.parent = rootItem
        remoteFolder.children = [remoteItem]
        remoteItem.parent = remoteFolder

        let remoteItemMetadata = remoteItem.toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(remoteItemMetadata)
        XCTAssertNil(Self.dbManager.parentItemIdentifierFromMetadata(remoteItemMetadata))

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.injectMock(Self.account)

        let retrievedParentIdentifier = await Self.dbManager.parentItemIdentifierWithRemoteFallback(
            fromMetadata: remoteItemMetadata,
            remoteInterface: remoteInterface,
            account: Self.account
        )

        let unwrappedParentIdentifier = try XCTUnwrap(retrievedParentIdentifier)
        XCTAssertEqual(unwrappedParentIdentifier.rawValue, remoteFolder.identifier)
    }

    func testMaterialisedFiles() throws {
        var itemA = SendableItemMetadata.rawRow(ocId: "itemA")
        var itemB = SendableItemMetadata.rawRow(ocId: "itemB")
        var folderA = SendableItemMetadata.rawRow(ocId: "folderA")
        var folderB = SendableItemMetadata.rawRow(ocId: "folderB")
        var notFolderA = SendableItemMetadata.rawRow(ocId: "notFolderA")

        folderA.directory = true
        folderB.directory = true

        itemA.account = Self.account.ncKitAccount
        itemB.account = Self.account.ncKitAccount
        folderA.account = Self.account.ncKitAccount
        folderB.account = Self.account.ncKitAccount
        notFolderA.account = Self.account.ncKitAccount

        itemA.downloaded = true
        itemB.downloaded = false
        folderA.visitedDirectory = true
        folderB.visitedDirectory = false
        notFolderA.visitedDirectory = true

        try Self.dbManager.insertForTesting(itemA)
        try Self.dbManager.insertForTesting(itemB)
        try Self.dbManager.insertForTesting(folderA)
        try Self.dbManager.insertForTesting(folderB)

        // Test with addItemMetadata too
        var sItemA = SendableItemMetadata(ocId: "sItemA", fileName: "sItemA", account: Self.account)
        sItemA.downloaded = true

        var sItemB = SendableItemMetadata(ocId: "sItemB", fileName: "sItemB", account: Self.account)
        sItemB.downloaded = false

        var sItemC = SendableItemMetadata(ocId: "sItemC", fileName: "sItemC", account: Self.account)
        sItemC.downloaded = true

        var sDirD = SendableItemMetadata(ocId: "sDirD", fileName: "sDirD", account: Self.account)
        sDirD.directory = true
        sDirD.visitedDirectory = true

        Self.dbManager.addItemMetadata(sItemA)
        Self.dbManager.addItemMetadata(sItemB)
        Self.dbManager.addItemMetadata(sItemC)
        Self.dbManager.addItemMetadata(sDirD)

        let materialized =
            try XCTUnwrap(Self.dbManager.materialisedItemMetadatas(account: Self.account.ncKitAccount))
        XCTAssertEqual(materialized.count, 5)

        let materialisedOcIds = materialized.map(\.ocId)
        XCTAssertTrue(materialisedOcIds.contains(itemA.ocId))
        XCTAssertTrue(materialisedOcIds.contains(folderA.ocId))
        XCTAssertTrue(materialisedOcIds.contains(sItemA.ocId))
        XCTAssertTrue(materialisedOcIds.contains(sItemC.ocId))
        XCTAssertTrue(materialisedOcIds.contains(sDirD.ocId))
    }

    func testKeepDownloadedRetainedDuringUpdate() throws {
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")

        // Create initial metadata with keepDownloaded = true
        var initialMetadata = SendableItemMetadata(ocId: "test-keep-downloaded", fileName: "test.txt", account: account)
        initialMetadata.downloaded = true
        initialMetadata.uploaded = true
        initialMetadata.keepDownloaded = true
        initialMetadata.etag = "old-etag"

        Self.dbManager.addItemMetadata(initialMetadata)

        // Verify initial state
        let storedMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "test-keep-downloaded"))
        XCTAssertTrue(storedMetadata.keepDownloaded, "Initial keepDownloaded should be true")
        XCTAssertTrue(storedMetadata.downloaded, "Initial downloaded should be true")

        // Update metadata with new etag (simulating server update)
        var updatedMetadata = initialMetadata
        updatedMetadata.etag = "new-etag"
        updatedMetadata.keepDownloaded = false // This would be the case when converting from NKFile

        let result = try? Self.dbManager.reconcileDepth1Read(
            account: account.ncKitAccount,
            serverUrl: account.davFilesUrl,
            updatedMetadatas: [updatedMetadata],
            keepExistingDownloadState: true,
            preserveDeletedTarget: false,
            recordVisit: true,
            listedWithoutStoredRow: [],
            storedAtListingStart: nil,
            readStartedAt: Date()
        ).changes

        XCTAssertEqual(result?.created.isEmpty, true, "Should create no new metadatas")
        XCTAssertEqual(result?.updated.isEmpty, false, "Should update existing metadata")

        // Verify keepDownloaded is retained
        let finalMetadata = try XCTUnwrap(result?.updated.first)
        XCTAssertTrue(finalMetadata.keepDownloaded, "keepDownloaded should be retained during update")
        XCTAssertTrue(finalMetadata.downloaded, "downloaded should be retained during update")
        XCTAssertEqual(finalMetadata.etag, "new-etag", "etag should be updated")

        // Verify in database
        let dbMetadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "test-keep-downloaded"))
        XCTAssertTrue(dbMetadata.keepDownloaded, "keepDownloaded should be retained in database")
    }

    func testPendingWorkingSetChanges() throws {
        // 1. Arrange
        let anchorDate = Date().addingTimeInterval(-300) // 5 minutes ago
        let oldSyncDate = Date().addingTimeInterval(-600) // 10 minutes ago (before anchor)
        let recentSyncDate = Date() // Now (after anchor)

        // --- Multi-level file structure to test the full scope ---

        // LEVEL 1: Root level materialized folder updated recently
        var updatedDir = SendableItemMetadata(ocId: "updatedDir", fileName: "UpdatedDir", account: Self.account)
        updatedDir.directory = true
        updatedDir.visitedDirectory = true // Materialised
        updatedDir.syncTime = recentSyncDate
        Self.dbManager.addItemMetadata(updatedDir)

        // LEVEL 2: Child of updated folder with OLD sync time - should NOT be included
        var childOfUpdatedDirOld = SendableItemMetadata(ocId: "childOfUpdatedOld", fileName: "childOld.txt", account: Self.account)
        childOfUpdatedDirOld.serverUrl = Self.account.davFilesUrl + "/UpdatedDir"
        childOfUpdatedDirOld.syncTime = oldSyncDate // Old sync time
        childOfUpdatedDirOld.downloaded = true // Materialised
        Self.dbManager.addItemMetadata(childOfUpdatedDirOld)

        // LEVEL 2: Child of updated folder with RECENT sync time - should be included (regardless of materialisation)
        var childOfUpdatedDirRecent = SendableItemMetadata(ocId: "childOfUpdatedRecent", fileName: "childRecent.txt", account: Self.account)
        childOfUpdatedDirRecent.serverUrl = Self.account.davFilesUrl + "/UpdatedDir"
        childOfUpdatedDirRecent.syncTime = recentSyncDate // Recent sync time
        childOfUpdatedDirRecent.downloaded = false // NOT materialized - but should still be included
        Self.dbManager.addItemMetadata(childOfUpdatedDirRecent)

        // LEVEL 2: Child folder of updated folder with recent sync time
        var childFolderOfUpdated = SendableItemMetadata(ocId: "childFolderOfUpdated", fileName: "ChildFolder", account: Self.account)
        childFolderOfUpdated.directory = true
        childFolderOfUpdated.visitedDirectory = false // Not materialised
        childFolderOfUpdated.serverUrl = Self.account.davFilesUrl + "/UpdatedDir"
        childFolderOfUpdated.syncTime = recentSyncDate
        Self.dbManager.addItemMetadata(childFolderOfUpdated)

        // LEVEL 3: Grandchild with recent sync time - should not be included
        var grandchildOfUpdated = SendableItemMetadata(ocId: "grandchildOfUpdated", fileName: "grandchild.txt", account: Self.account)
        grandchildOfUpdated.serverUrl = Self.account.davFilesUrl + "/UpdatedDir/ChildFolder"
        grandchildOfUpdated.syncTime = recentSyncDate
        grandchildOfUpdated.downloaded = false // Not materialised
        Self.dbManager.addItemMetadata(grandchildOfUpdated)

        // DELETED STRUCTURE: Root level materialized folder deleted recently
        var deletedDir = SendableItemMetadata(ocId: "deletedDir", fileName: "DeletedDir", account: Self.account)
        deletedDir.directory = true
        deletedDir.visitedDirectory = true // Materialised
        deletedDir.deleted = true
        deletedDir.syncTime = recentSyncDate
        Self.dbManager.addItemMetadata(deletedDir)

        // Child of deleted folder with OLD sync time - should NOT be included
        var childOfDeletedDirOld = SendableItemMetadata(ocId: "childOfDeletedOld", fileName: "childDelOld.txt", account: Self.account)
        childOfDeletedDirOld.serverUrl = Self.account.davFilesUrl + "/DeletedDir"
        childOfDeletedDirOld.syncTime = oldSyncDate // Old sync time
        childOfDeletedDirOld.downloaded = true
        Self.dbManager.addItemMetadata(childOfDeletedDirOld)

        // Child of deleted folder tombstoned with it, with RECENT sync time - should be included in deleted
        var childOfDeletedDirRecent = SendableItemMetadata(ocId: "childOfDeletedRecent", fileName: "childDelRecent.txt", account: Self.account)
        childOfDeletedDirRecent.serverUrl = Self.account.davFilesUrl + "/DeletedDir"
        childOfDeletedDirRecent.deleted = true
        childOfDeletedDirRecent.syncTime = recentSyncDate
        childOfDeletedDirRecent.downloaded = false // Not materialised
        Self.dbManager.addItemMetadata(childOfDeletedDirRecent)

        // Nested structure under deleted folder
        var nestedFolderInDeleted = SendableItemMetadata(ocId: "nestedFolderInDeleted", fileName: "NestedFolder", account: Self.account)
        nestedFolderInDeleted.directory = true
        nestedFolderInDeleted.visitedDirectory = false
        nestedFolderInDeleted.serverUrl = Self.account.davFilesUrl + "/DeletedDir"
        nestedFolderInDeleted.deleted = true
        nestedFolderInDeleted.syncTime = recentSyncDate
        Self.dbManager.addItemMetadata(nestedFolderInDeleted)

        // Deep nested item under deleted structure
        var deepNestedInDeleted = SendableItemMetadata(ocId: "deepNestedInDeleted", fileName: "deepNested.txt", account: Self.account)
        deepNestedInDeleted.serverUrl = Self.account.davFilesUrl + "/DeletedDir/NestedFolder"
        deepNestedInDeleted.deleted = true
        deepNestedInDeleted.syncTime = recentSyncDate
        deepNestedInDeleted.downloaded = false
        Self.dbManager.addItemMetadata(deepNestedInDeleted)

        // STANDALONE ITEMS: materialized file synced recently - should be returned
        var standaloneUpdatedFile = SendableItemMetadata(ocId: "standaloneUpdated", fileName: "standalone.txt", account: Self.account)
        standaloneUpdatedFile.downloaded = true // Materialised
        standaloneUpdatedFile.syncTime = recentSyncDate
        Self.dbManager.addItemMetadata(standaloneUpdatedFile)

        // materialized file synced too long ago - should NOT be returned
        var standaloneOldFile = SendableItemMetadata(ocId: "standaloneOld", fileName: "old.txt", account: Self.account)
        standaloneOldFile.downloaded = true // Materialised
        standaloneOldFile.syncTime = oldSyncDate
        Self.dbManager.addItemMetadata(standaloneOldFile)

        // Non-materialised item synced recently - should NOT be returned (not in initial materialized set)
        var nonMaterialisedFile = SendableItemMetadata(ocId: "nonMaterialised", fileName: "non-mat.txt", account: Self.account)
        nonMaterialisedFile.downloaded = false
        nonMaterialisedFile.syncTime = recentSyncDate
        Self.dbManager.addItemMetadata(nonMaterialisedFile)

        // MIXED MATERIALISATION: Another materialized folder to test child inclusion
        var anotherMaterialisedDir = SendableItemMetadata(ocId: "anotherMatDir", fileName: "AnotherMatDir", account: Self.account)
        anotherMaterialisedDir.directory = true
        anotherMaterialisedDir.visitedDirectory = true
        anotherMaterialisedDir.syncTime = recentSyncDate
        Self.dbManager.addItemMetadata(anotherMaterialisedDir)

        // Child with recent sync but NOT materialized - should still be included due to recent sync
        var nonMatChildRecent = SendableItemMetadata(ocId: "nonMatChildRecent", fileName: "nonMatChild.txt", account: Self.account)
        nonMatChildRecent.serverUrl = Self.account.davFilesUrl + "/AnotherMatDir"
        nonMatChildRecent.syncTime = recentSyncDate
        nonMatChildRecent.downloaded = false // Not materialised
        Self.dbManager.addItemMetadata(nonMatChildRecent)

        // 2. Act
        let result = try XCTUnwrap(Self.dbManager.pendingWorkingSetChanges(since: anchorDate))

        // 3. Assert - Updated items
        let updatedIds = Set(result.updated.map(\.ocId))

        // Should include materialized items with recent sync
        XCTAssertTrue(updatedIds.contains("updatedDir"), "Updated materialized directory should be included")
        XCTAssertTrue(updatedIds.contains("standaloneUpdated"), "Updated materialized file should be included")
        XCTAssertTrue(updatedIds.contains("anotherMatDir"), "Another materialized directory should be included")

        // Should include children with recent sync regardless of materialisation
        XCTAssertTrue(updatedIds.contains("childOfUpdatedRecent"), "Child with recent sync should be included regardless of materialisation")
        XCTAssertTrue(updatedIds.contains("childFolderOfUpdated"), "Child folder with recent sync should be included")
        XCTAssertTrue(updatedIds.contains("nonMatChildRecent"), "Non-materialised child with recent sync should be included")

        // Should NOT include items with old sync times
        XCTAssertFalse(updatedIds.contains("childOfUpdatedOld"), "Child with old sync time should NOT be included")
        XCTAssertFalse(updatedIds.contains("standaloneOld"), "Materialised file with old sync should NOT be included")

        // Should NOT include non-materialised items not under a recently updated path
        XCTAssertFalse(updatedIds.contains("nonMaterialised"), "Standalone non-materialised item should NOT be included")

        // 4. Assert - Deleted items
        let deletedIds = Set(result.deleted.map(\.ocId))

        // Should include the deleted materialized directory
        XCTAssertTrue(deletedIds.contains("deletedDir"), "Deleted materialized directory should be included")

        // Should include tombstoned children/descendants with recent sync under deleted paths
        XCTAssertTrue(deletedIds.contains("childOfDeletedRecent"), "Child of deleted dir with recent sync should be included")
        XCTAssertTrue(deletedIds.contains("nestedFolderInDeleted"), "Nested folder under deleted dir should be included")
        XCTAssertTrue(deletedIds.contains("deepNestedInDeleted"), "Deep nested item under deleted structure should be included")

        // Should NOT include children with old sync times
        XCTAssertFalse(deletedIds.contains("childOfDeletedOld"), "Child of deleted dir with old sync should NOT be included")

        // 5. Verify expected counts
        let expectedUpdatedCount = 6 // updatedDir, standaloneUpdated, anotherMatDir, childOfUpdatedRecent, childFolderOfUpdated, nonMatChildRecent
        let expectedDeletedCount = 4 // deletedDir, childOfDeletedRecent, nestedFolderInDeleted, deepNestedInDeleted

        XCTAssertEqual(updatedIds.count, expectedUpdatedCount, "Should have \(expectedUpdatedCount) updated items, got \(updatedIds.count): \(updatedIds)")
        XCTAssertEqual(deletedIds.count, expectedDeletedCount, "Should have \(expectedDeletedCount) deleted items, got \(deletedIds.count): \(deletedIds)")
    }

    // MARK: - Logical-address deduplication

    func testAddItemMetadataEvictsLogicalDuplicateWithDifferentOcId() throws {
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")

        var rowA = SendableItemMetadata(ocId: "A", fileName: "shared.txt", account: account)
        rowA.syncTime = Date(timeIntervalSince1970: 1000)
        Self.dbManager.addItemMetadata(rowA)

        var rowB = SendableItemMetadata(ocId: "B", fileName: "shared.txt", account: account)
        rowB.syncTime = Date(timeIntervalSince1970: 2000)
        Self.dbManager.addItemMetadata(rowB)

        let storedA = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "A"))
        XCTAssertTrue(storedA.deleted, "Logical duplicate with different ocId should be soft-deleted")
        XCTAssertGreaterThan(storedA.syncTime, rowA.syncTime, "Eviction should bump syncTime")

        let storedB = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "B"))
        XCTAssertFalse(storedB.deleted, "Newly added row should not be deleted")
    }

    func testDeletedIncomingDoesNotEvictLiveLogicalSibling() throws {
        // Regression for ticket 96101301: an app "safe save" (create -> delete ->
        // recreate) rotates the ocId, leaving a stale tombstone beside the live,
        // server-confirmed row at the same logical path. Persisting that tombstone
        // must NOT soft-delete the live sibling, or the freshly recreated file
        // vanishes from Finder.
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")

        // The live, server-confirmed row for the recreated file.
        var live = SendableItemMetadata(ocId: "104", fileName: "TEST 1.pdf", account: account)
        live.syncTime = Date(timeIntervalSince1970: 1000)
        Self.dbManager.addItemMetadata(live)

        // The tombstone of the stale ocId at the same logical address, being
        // persisted by the working-set scan's deletion path with a bumped syncTime.
        var tombstone = SendableItemMetadata(ocId: "99", fileName: "TEST 1.pdf", account: account)
        tombstone.deleted = true
        tombstone.syncTime = Date(timeIntervalSince1970: 2000)
        Self.dbManager.addItemMetadata(tombstone)

        let storedLive = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "104"))
        XCTAssertFalse(storedLive.deleted, "A tombstone incoming must not soft-delete the live sibling")

        let storedTombstone = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "99"))
        XCTAssertTrue(storedTombstone.deleted, "The tombstone itself should remain recorded as deleted")
    }

    func testAddItemMetadataSameOcIdSameLogicalPathIsNormalUpsert() throws {
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")

        var rowA = SendableItemMetadata(ocId: "A", fileName: "shared.txt", account: account)
        rowA.etag = "v1"
        Self.dbManager.addItemMetadata(rowA)

        rowA.etag = "v2"
        Self.dbManager.addItemMetadata(rowA)

        let stored = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "A"))
        XCTAssertFalse(stored.deleted, "Same-ocId upsert should not soft-delete the row")
        XCTAssertEqual(stored.etag, "v2", "etag should be updated by the upsert")
    }

    func testDepth1ReadEvictsStaleLogicalSiblingOnFreshOcId() throws {
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")

        var rootMetadata = SendableItemMetadata(ocId: "root", fileName: "", account: account)
        rootMetadata.directory = true
        rootMetadata.uploaded = true
        Self.dbManager.addItemMetadata(rootMetadata)

        // Seed an existing row at the target logical path with `uploaded == false`
        // so the depth-1-read delete-on-update path will not consider it; only
        // the new eviction code can remove it.
        var oldRow = SendableItemMetadata.rawRow(ocId: "oldOcId")
        oldRow.account = account.ncKitAccount
        oldRow.serverUrl = account.davFilesUrl
        oldRow.fileName = "TOOLS and WORKFLOWS"
        oldRow.directory = true
        oldRow.uploaded = false
        oldRow.syncTime = Date(timeIntervalSince1970: 1000)
        try Self.dbManager.insertForTesting(oldRow)

        var freshDir = SendableItemMetadata(ocId: "freshOcId", fileName: "TOOLS and WORKFLOWS", account: account)
        freshDir.directory = true
        freshDir.uploaded = true

        _ = try Self.dbManager.reconcileDepth1Read(
            account: account.ncKitAccount,
            serverUrl: account.davFilesUrl,
            updatedMetadatas: [rootMetadata, freshDir],
            keepExistingDownloadState: true,
            preserveDeletedTarget: false,
            recordVisit: true,
            listedWithoutStoredRow: [],
            storedAtListingStart: nil,
            readStartedAt: Date()
        )

        let storedOld = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "oldOcId"))
        XCTAssertTrue(storedOld.deleted, "Stale logical sibling should be soft-deleted by eviction")

        let storedFresh = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "freshOcId"))
        XCTAssertFalse(storedFresh.deleted, "Fresh ocId row should be persisted")
    }

    func testDepth1ReadDoesNotEvictInFlightSibling() throws {
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")

        var rootMetadata = SendableItemMetadata(ocId: "root", fileName: "", account: account)
        rootMetadata.directory = true
        rootMetadata.uploaded = true
        Self.dbManager.addItemMetadata(rootMetadata)

        var inFlightRow = SendableItemMetadata.rawRow(ocId: "uploading")
        inFlightRow.account = account.ncKitAccount
        inFlightRow.serverUrl = account.davFilesUrl
        inFlightRow.fileName = "upload-in-progress.bin"
        inFlightRow.uploaded = false
        inFlightRow.status = Status.uploading.rawValue
        try Self.dbManager.insertForTesting(inFlightRow)

        var fresh = SendableItemMetadata(ocId: "freshOcId", fileName: "upload-in-progress.bin", account: account)
        fresh.uploaded = true

        let changes = try? Self.dbManager.reconcileDepth1Read(
            account: account.ncKitAccount,
            serverUrl: account.davFilesUrl,
            updatedMetadatas: [rootMetadata, fresh],
            keepExistingDownloadState: true,
            preserveDeletedTarget: false,
            recordVisit: true,
            listedWithoutStoredRow: [],
            storedAtListingStart: nil,
            readStartedAt: Date()
        ).changes

        let storedInFlight = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "uploading"))
        XCTAssertFalse(storedInFlight.deleted)
        XCTAssertEqual(storedInFlight.status, Status.uploading.rawValue)
        XCTAssertFalse(storedInFlight.uploaded)
        XCTAssertTrue(try XCTUnwrap(changes).hasDeferredRemoteChanges)
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: "freshOcId"))
    }

    func testStartupCleanupDeduplicatesSeededDuplicate() throws {
        let testAccount = "TestAccount"
        let testServerUrl = "https://example.com"
        let fileName = "dup.txt"

        var older = SendableItemMetadata.rawRow(ocId: "older")
        older.account = testAccount
        older.serverUrl = testServerUrl
        older.fileName = fileName
        older.syncTime = Date(timeIntervalSince1970: 1000)
        try Self.dbManager.insertForTesting(
            older,
            normalizedServerUrl: testServerUrl.precomposedStringWithCanonicalMapping,
            normalizedFileName: fileName.precomposedStringWithCanonicalMapping
        )

        var newer = SendableItemMetadata.rawRow(ocId: "newer")
        newer.account = testAccount
        newer.serverUrl = testServerUrl
        newer.fileName = fileName
        newer.syncTime = Date(timeIntervalSince1970: 2000)
        try Self.dbManager.insertForTesting(
            newer,
            normalizedServerUrl: testServerUrl.precomposedStringWithCanonicalMapping,
            normalizedFileName: fileName.precomposedStringWithCanonicalMapping
        )

        let manager = try FilesDatabaseManager(
            account: Self.account,
            databaseDirectory: Self.databaseDirectory,
            fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"),
            log: FileProviderLogMock()
        )

        let storedOlder = try XCTUnwrap(manager.itemMetadata(ocId: "older"))
        XCTAssertTrue(storedOlder.deleted, "Older duplicate should be soft-deleted at startup")

        let storedNewer = try XCTUnwrap(manager.itemMetadata(ocId: "newer"))
        XCTAssertFalse(storedNewer.deleted, "Newer duplicate should be kept")
    }

    func testStartupCleanupDeduplicatesCanonicallyEquivalentPaths() throws {
        let testAccount = "TestAccount"
        let nfcName = "pr\u{00EA}t.pdf"
        let nfdName = "pre\u{0302}t.pdf"
        let serverUrl = "https://example.com"

        var older = SendableItemMetadata.rawRow(ocId: "older-canonical")
        older.account = testAccount
        older.serverUrl = serverUrl
        older.fileName = nfdName
        older.syncTime = Date(timeIntervalSince1970: 1000)
        try Self.dbManager.insertForTesting(older)

        var newer = SendableItemMetadata.rawRow(ocId: "newer-canonical")
        newer.account = testAccount
        newer.serverUrl = serverUrl
        newer.fileName = nfcName
        newer.syncTime = Date(timeIntervalSince1970: 2000)
        try Self.dbManager.insertForTesting(newer)

        let manager = try FilesDatabaseManager(
            account: Self.account,
            databaseDirectory: Self.databaseDirectory,
            fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"),
            log: FileProviderLogMock()
        )

        XCTAssertTrue(try XCTUnwrap(manager.itemMetadata(ocId: "older-canonical")).deleted)
        XCTAssertFalse(try XCTUnwrap(manager.itemMetadata(ocId: "newer-canonical")).deleted)
    }

    func testStartupCleanupTiebreakOnEqualSyncTime() throws {
        let testAccount = "TestAccount"
        let testServerUrl = "https://example.com"
        let fileName = "tie.txt"
        let sameTime = Date(timeIntervalSince1970: 5000)

        var a = SendableItemMetadata.rawRow(ocId: "aa")
        a.account = testAccount
        a.serverUrl = testServerUrl
        a.fileName = fileName
        a.syncTime = sameTime
        try Self.dbManager.insertForTesting(
            a,
            normalizedServerUrl: testServerUrl.precomposedStringWithCanonicalMapping,
            normalizedFileName: fileName.precomposedStringWithCanonicalMapping
        )

        var b = SendableItemMetadata.rawRow(ocId: "bb")
        b.account = testAccount
        b.serverUrl = testServerUrl
        b.fileName = fileName
        b.syncTime = sameTime
        try Self.dbManager.insertForTesting(
            b,
            normalizedServerUrl: testServerUrl.precomposedStringWithCanonicalMapping,
            normalizedFileName: fileName.precomposedStringWithCanonicalMapping
        )

        let manager = try FilesDatabaseManager(
            account: Self.account,
            databaseDirectory: Self.databaseDirectory,
            fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"),
            log: FileProviderLogMock()
        )

        let storedA = try XCTUnwrap(manager.itemMetadata(ocId: "aa"))
        XCTAssertTrue(storedA.deleted, "Lexicographically smaller ocId loses the tiebreak")

        let storedB = try XCTUnwrap(manager.itemMetadata(ocId: "bb"))
        XCTAssertFalse(storedB.deleted, "Lexicographically greater ocId wins the tiebreak")
    }

    func testStartupCleanupNoOpWhenNoDuplicates() throws {
        let testAccount = "TestAccount"

        var a = SendableItemMetadata.rawRow(ocId: "one")
        a.account = testAccount
        a.serverUrl = "https://example.com"
        a.fileName = "one.txt"
        try Self.dbManager.insertForTesting(
            a,
            normalizedServerUrl: a.serverUrl.precomposedStringWithCanonicalMapping,
            normalizedFileName: a.fileName.precomposedStringWithCanonicalMapping
        )

        var b = SendableItemMetadata.rawRow(ocId: "two")
        b.account = testAccount
        b.serverUrl = "https://example.com"
        b.fileName = "two.txt"
        try Self.dbManager.insertForTesting(
            b,
            normalizedServerUrl: b.serverUrl.precomposedStringWithCanonicalMapping,
            normalizedFileName: b.fileName.precomposedStringWithCanonicalMapping
        )

        // Same fileName but different serverUrl — not a logical duplicate.
        var c = SendableItemMetadata.rawRow(ocId: "three")
        c.account = testAccount
        c.serverUrl = "https://example.com/folder"
        c.fileName = "one.txt"
        try Self.dbManager.insertForTesting(
            c,
            normalizedServerUrl: c.serverUrl.precomposedStringWithCanonicalMapping,
            normalizedFileName: c.fileName.precomposedStringWithCanonicalMapping
        )

        let manager = try FilesDatabaseManager(
            account: Self.account,
            databaseDirectory: Self.databaseDirectory,
            fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"),
            log: FileProviderLogMock()
        )

        XCTAssertFalse(try XCTUnwrap(manager.itemMetadata(ocId: "one")).deleted)
        XCTAssertFalse(try XCTUnwrap(manager.itemMetadata(ocId: "two")).deleted)
        XCTAssertFalse(try XCTUnwrap(manager.itemMetadata(ocId: "three")).deleted)
    }

    func testStartupCleanupSkipsInTransitDuplicate() throws {
        let testAccount = "TestAccount"
        let testServerUrl = "https://example.com"
        let fileName = "in-flight.bin"

        var uploading = SendableItemMetadata.rawRow(ocId: "uploading")
        uploading.account = testAccount
        uploading.serverUrl = testServerUrl
        uploading.fileName = fileName
        uploading.status = Status.uploading.rawValue
        uploading.syncTime = Date(timeIntervalSince1970: 5000)
        try Self.dbManager.insertForTesting(
            uploading,
            normalizedServerUrl: testServerUrl.precomposedStringWithCanonicalMapping,
            normalizedFileName: fileName.precomposedStringWithCanonicalMapping
        )

        var settled = SendableItemMetadata.rawRow(ocId: "settled")
        settled.account = testAccount
        settled.serverUrl = testServerUrl
        settled.fileName = fileName
        settled.status = Status.normal.rawValue
        settled.syncTime = Date(timeIntervalSince1970: 1000)
        try Self.dbManager.insertForTesting(
            settled,
            normalizedServerUrl: testServerUrl.precomposedStringWithCanonicalMapping,
            normalizedFileName: fileName.precomposedStringWithCanonicalMapping
        )

        let manager = try FilesDatabaseManager(
            account: Self.account,
            databaseDirectory: Self.databaseDirectory,
            fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"),
            log: FileProviderLogMock()
        )

        let storedUploading = try XCTUnwrap(manager.itemMetadata(ocId: "uploading"))
        XCTAssertFalse(storedUploading.deleted, "In-flight row must remain intact")

        let storedSettled = try XCTUnwrap(manager.itemMetadata(ocId: "settled"))
        XCTAssertFalse(storedSettled.deleted, "Settled row remains because it is the only writable winner")
    }

    func testEvictionRespectsLockFileOfLocalOrigin() throws {
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")
        let fileName = "~$doc.docx"

        var localLock = SendableItemMetadata.rawRow(ocId: "local-lock")
        localLock.account = account.ncKitAccount
        localLock.serverUrl = account.davFilesUrl
        localLock.fileName = fileName
        localLock.isLockFileOfLocalOrigin = true
        try Self.dbManager.insertForTesting(localLock)

        let serverRow = SendableItemMetadata(ocId: "server-row", fileName: fileName, account: account)
        Self.dbManager.addItemMetadata(serverRow)

        let storedLocalLock = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "local-lock"))
        XCTAssertFalse(storedLocalLock.deleted, "Lock file of local origin must not be evicted")

        let storedServer = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "server-row"))
        XCTAssertFalse(storedServer.deleted, "Server-side row is inserted alongside the lock file")
    }

    func testEvictedRowSurfacesInPendingWorkingSetChanges() throws {
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")
        let anchor = Date()

        var preExisting = SendableItemMetadata.rawRow(ocId: "preExisting")
        preExisting.account = account.ncKitAccount
        preExisting.serverUrl = account.davFilesUrl
        preExisting.fileName = "materialized.txt"
        preExisting.downloaded = true // materialised
        preExisting.syncTime = anchor.addingTimeInterval(-3600)
        try Self.dbManager.insertForTesting(preExisting)

        var fresh = SendableItemMetadata(ocId: "fresh", fileName: "materialized.txt", account: account)
        fresh.downloaded = true
        fresh.syncTime = anchor.addingTimeInterval(60)
        Self.dbManager.addItemMetadata(fresh)

        let changes = try XCTUnwrap(Self.dbManager.pendingWorkingSetChanges(since: anchor))
        XCTAssertTrue(
            changes.deleted.contains { $0.ocId == "preExisting" },
            "Evicted materialized row should surface in working-set deletions"
        )
    }

    func testPaginatedMetadataFallsBackOnOcIdRotation() throws {
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")

        var original = SendableItemMetadata(ocId: "originalOcId", fileName: "rotated.txt", account: account)
        original.keepDownloaded = true
        original.downloaded = true
        Self.dbManager.addItemMetadata(original)

        var rotated = SendableItemMetadata(ocId: "rotatedOcId", fileName: "rotated.txt", account: account)
        rotated.keepDownloaded = false // fresh from server, no local state
        rotated.downloaded = false

        let page = try XCTUnwrap(Self.dbManager.persistPaginatedMetadata(target: nil, children: [rotated]))
        XCTAssertEqual(page.count, 1)
        let merged = try XCTUnwrap(page.first)

        XCTAssertTrue(merged.keepDownloaded, "Should carry over keepDownloaded across the ocId rotation")
        XCTAssertFalse(merged.downloaded, "The replacement has not been downloaded")

        let storedOriginal = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "originalOcId"))
        XCTAssertTrue(storedOriginal.deleted, "Original row should be soft-deleted after rotation")

        let storedRotated = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "rotatedOcId"))
        XCTAssertFalse(storedRotated.deleted)
        XCTAssertTrue(storedRotated.keepDownloaded, "Persisted row should reflect the merged state")
        XCTAssertFalse(storedRotated.downloaded)
    }

    func testPaginatedMetadataStoresMergedMetadataForBothIdentityLookups() throws {
        for rotatesIdentifier in [false, true] {
            for preserveVisitedDirectory in [false, true] {
                for unchangedEtag in [false, true] {
                    let suffix = "\(rotatesIdentifier)-\(preserveVisitedDirectory)-\(unchangedEtag)"
                    var original = SendableItemMetadata(ocId: "original-\(suffix)", fileName: "\(suffix).txt", account: Self.account)
                    original.directory = true
                    original.fileId = original.ocId
                    original.downloaded = true
                    original.keepDownloaded = false
                    original.visitedDirectory = preserveVisitedDirectory
                    original.lockToken = "stored-lock"
                    original.etag = "stored-etag"
                    original.fileProviderContentVersion = "stored-content-version"
                    try Self.dbManager.insertForTesting(original)

                    var incoming = original
                    if rotatesIdentifier {
                        incoming.ocId = "rotated-\(suffix)"
                    }
                    incoming.downloaded = false
                    incoming.keepDownloaded = true
                    incoming.visitedDirectory = !preserveVisitedDirectory
                    incoming.lockToken = "incoming-lock"
                    incoming.etag = unchangedEtag ? original.etag : "new-etag"
                    incoming.fileProviderContentVersion = "incoming-content-version"
                    incoming.size = 1024
                    incoming.status = Status.uploadError.rawValue
                    incoming.chunkUploadId = "incoming-upload"

                    let page = try XCTUnwrap(Self.dbManager.persistPaginatedMetadata(
                        target: preserveVisitedDirectory ? nil : incoming,
                        children: preserveVisitedDirectory ? [incoming] : []
                    ))

                    var expected = incoming
                    expected.keepDownloaded = false
                    if !rotatesIdentifier {
                        expected.downloaded = true
                        expected.visitedDirectory = true
                        expected.lockToken = original.lockToken
                        expected.fileProviderContentVersion = unchangedEtag ? original.fileProviderContentVersion : incoming.fileProviderContentVersion
                    }
                    XCTAssertEqual(page, preserveVisitedDirectory ? [expected] : [], "Unexpected page for \(suffix)")
                    XCTAssertEqual(Self.dbManager.itemMetadata(ocId: incoming.ocId), expected, "Persisted metadata differs for \(suffix)")
                    XCTAssertEqual(Self.dbManager.itemMetadata(ocId: original.ocId)?.deleted, rotatesIdentifier)
                }
            }
        }
    }

    func testPaginatedMetadataKeepsContentVersionForSameEtag() throws {
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")

        var original = SendableItemMetadata(ocId: "item", fileName: "locked.txt", account: account)
        original.etag = "etag-after-lock"
        original.fileProviderContentVersion = "etag-before-lock"
        Self.dbManager.addItemMetadata(original)

        var refreshed = SendableItemMetadata(ocId: "item", fileName: "locked.txt", account: account)
        refreshed.etag = "etag-after-lock"

        let page = try XCTUnwrap(Self.dbManager.persistPaginatedMetadata(target: nil, children: [refreshed]))
        XCTAssertEqual(page.count, 1)
        let merged = try XCTUnwrap(page.first)

        XCTAssertEqual(merged.fileProviderContentVersion, "etag-before-lock")
        XCTAssertEqual(
            Self.dbManager.itemMetadata(ocId: "item")?.fileProviderContentVersion,
            "etag-before-lock"
        )
    }

    func testPaginatedMetadataFallbackDoesNotMergeWhenAlreadyDuplicated() throws {
        let account = Account(user: "test", id: "t", serverUrl: "https://example.com", password: "")
        let fileName = "duped.txt"

        var a1 = SendableItemMetadata.rawRow(ocId: "A1")
        a1.account = account.ncKitAccount
        a1.serverUrl = account.davFilesUrl
        a1.fileName = fileName
        a1.keepDownloaded = true
        a1.downloaded = true
        a1.syncTime = Date(timeIntervalSince1970: 1000)
        try Self.dbManager.insertForTesting(a1)

        var a2 = SendableItemMetadata.rawRow(ocId: "A2")
        a2.account = account.ncKitAccount
        a2.serverUrl = account.davFilesUrl
        a2.fileName = fileName
        a2.keepDownloaded = true
        a2.downloaded = true
        a2.syncTime = Date(timeIntervalSince1970: 2000)
        try Self.dbManager.insertForTesting(a2)

        var fresh = SendableItemMetadata(ocId: "B", fileName: fileName, account: account)
        fresh.keepDownloaded = false
        fresh.downloaded = false

        let page = try XCTUnwrap(Self.dbManager.persistPaginatedMetadata(target: nil, children: [fresh]))
        XCTAssertEqual(page.count, 1)
        let merged = try XCTUnwrap(page.first)

        XCTAssertFalse(merged.keepDownloaded, "Should not merge state when the database is already duplicated")
        XCTAssertFalse(merged.downloaded, "Should not merge state when the database is already duplicated")

        let storedA1 = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "A1"))
        XCTAssertTrue(storedA1.deleted, "Pre-existing duplicate A1 should be soft-deleted by eviction")

        let storedA2 = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "A2"))
        XCTAssertTrue(storedA2.deleted, "Pre-existing duplicate A2 should be soft-deleted by eviction")

        let storedB = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "B"))
        XCTAssertFalse(storedB.deleted)
    }

    // MARK: - Redundant-write suppression

    ///
    /// `syncTime` is the observable, carried from the incoming payload so that it advances if and
    /// only if the row was actually written.
    ///
    private func seedRow(ocId: String, etag: String, syncTime: Date, visited: Bool = false) -> SendableItemMetadata {
        var metadata = SendableItemMetadata(ocId: ocId, fileName: "doc.txt", account: Self.account)
        metadata.etag = etag
        metadata.syncTime = syncTime
        metadata.visitedDirectory = visited
        // The convenience initializer stamps `Date()`, and `date` is part of the remote-state
        // comparison — pin it so successive rows differ only where the test intends.
        metadata.date = Date(timeIntervalSince1970: 500_000)
        metadata.creationDate = Date(timeIntervalSince1970: 500_000)
        return metadata
    }

    func testUnchangedRemoteStateIsNotRewritten() throws {
        let ocId = "unchanged-\(name)"
        let firstSeen = Date(timeIntervalSince1970: 1_000_000)
        var stored = seedRow(ocId: ocId, etag: "v1", syncTime: firstSeen)
        stored.keepDownloaded = true
        Self.dbManager.addItemMetadata(stored)

        let rescanned = seedRow(ocId: ocId, etag: "v1", syncTime: Date(timeIntervalSince1970: 2_000_000))
        let page = try XCTUnwrap(Self.dbManager.persistPaginatedMetadata(target: nil, children: [rescanned]))
        XCTAssertEqual(page.count, 1)
        let returned = try XCTUnwrap(page.first)

        let current = Self.dbManager.itemMetadata(ocId: ocId)
        XCTAssertEqual(
            current?.isInSameDatabaseStoreableRemoteState(rescanned), true,
            "An unchanged row must not be rewritten."
        )
        XCTAssertEqual(
            current?.syncTime, rescanned.syncTime,
            "Only the stamp moves, so a listing can tell the children it returned from the ones it did not."
        )
        XCTAssertGreaterThan(rescanned.syncTime, firstSeen, "Precondition: the listing is newer than the stored row.")
        XCTAssertEqual(returned.ocId, ocId, "The merged metadata must still be returned to the caller.")
        XCTAssertEqual(returned.etag, "v1")
        XCTAssertEqual(returned.syncTime, rescanned.syncTime)
        XCTAssertTrue(returned.keepDownloaded)
    }

    func testChangedRemoteStateIsStillWritten() throws {
        let ocId = "changed-\(name)"
        Self.dbManager.addItemMetadata(seedRow(ocId: ocId, etag: "v1", syncTime: Date(timeIntervalSince1970: 1_000_000)))

        let later = Date(timeIntervalSince1970: 2_000_000)
        let page = try XCTUnwrap(Self.dbManager.persistPaginatedMetadata(
            target: nil,
            children: [seedRow(ocId: ocId, etag: "v2", syncTime: later)]
        ))
        XCTAssertEqual(page.map(\.ocId), [ocId])

        let stored = Self.dbManager.itemMetadata(ocId: ocId)
        XCTAssertEqual(stored?.etag, "v2", "A real remote change must still be persisted.")
        XCTAssertEqual(stored?.syncTime, later)
    }

    func testCompleteListingDefersAReplacementAtAPendingUploadName() throws {
        let db = Self.dbManager
        var pending = SendableItemMetadata(ocId: "pending", fileName: "report.txt", account: Self.account)
        pending.status = Status.uploadError.rawValue
        pending.uploaded = false
        pending.session = UploadRecovery.conflict(needsRefresh: true).makeSessionIdentifier()
        // The edit was rejected after the listing's read started.
        pending.syncTime = Date().addingTimeInterval(60)
        db.addItemMetadata(pending)
        var replacement = SendableItemMetadata(ocId: "replacement", fileName: pending.fileName, account: Self.account)
        replacement.uploaded = true

        var removed = SendableItemMetadata(ocId: "removed", fileName: "removed.txt", account: Self.account)
        removed.uploaded = true
        db.addItemMetadata(removed)
        var unrelated = SendableItemMetadata(ocId: "unrelated", fileName: "unrelated.txt", account: Self.account)
        unrelated.uploaded = true

        let changes = try XCTUnwrap(readRoot(listing: replacement, unrelated))
        XCTAssertTrue(changes.hasDeferredRemoteChanges)
        XCTAssertTrue(changes.created.contains { $0.ocId == unrelated.ocId })
        XCTAssertTrue(changes.deleted.contains { $0.ocId == removed.ocId })
        XCTAssertNil(db.itemMetadata(ocId: replacement.ocId))
        XCTAssertEqual(db.itemMetadata(ocId: pending.ocId)?.session, pending.session)
        XCTAssertEqual(db.itemMetadata(ocId: pending.ocId)?.deleted, false)

        db.removeItemMetadata(ocId: pending.ocId)
        let createdIds = try XCTUnwrap(readRoot(listing: replacement)?.created.map(\.ocId))
        XCTAssertTrue(createdIds.contains(replacement.ocId))
        XCTAssertEqual(db.itemMetadata(ocId: replacement.ocId)?.deleted, false)
    }

    func testKnownFilesDoNotRequireAConflictCopyReceiptLookup() throws {
        let manager = Self.dbManager
        let folderSize = 500
        let children = (0 ..< folderSize).map { index in
            var child = SendableItemMetadata(ocId: "known-\(index)", fileName: "known-\(index).txt", account: Self.account)
            child.uploaded = true
            return child
        }
        _ = try reconcileRoot(children: children, readStartedAt: Date())

        let receiptReads = OSAllocatedUnfairLock(initialState: 0)
        manager.writer.writeWithoutTransaction { db in
            db.trace { event in
                if String(describing: event).contains("\"session\" IS NOT NULL") {
                    receiptReads.withLock { $0 += 1 }
                }
            }
        }
        defer { manager.writer.writeWithoutTransaction { $0.trace(options: []) } }

        let full = try reconcileRoot(children: children, readStartedAt: Date())
        XCTAssertTrue(full.changes.created.isEmpty)
        XCTAssertEqual(receiptReads.withLock { $0 }, 0)

        let pageSize = 100
        let page = manager.persistPaginatedMetadata(target: nil, children: Array(children.prefix(pageSize)), readStartedAt: Date())
        XCTAssertEqual(page?.count, pageSize)
        XCTAssertEqual(receiptReads.withLock { $0 }, 0)
    }

    func testCompleteListingCreatesConflictCopyEvenWhenItContainsTheMovedOriginal() throws {
        let db = Self.dbManager
        var pending = SendableItemMetadata(ocId: "pending", fileName: "report.txt", account: Self.account)
        pending.status = Status.uploadError.rawValue
        pending.uploaded = false
        pending.downloaded = true
        pending.etag = "local-edit-base"
        db.addItemMetadata(pending)

        var replacement = pending
        replacement.ocId = "replacement"
        replacement.status = Status.normal.rawValue
        replacement.uploaded = true
        replacement.downloaded = false
        var original = replacement
        original.ocId = pending.ocId
        original.fileName = "archived.txt"
        var occupiedCopyName = replacement
        occupiedCopyName.ocId = "different-copy"
        occupiedCopyName.fileName = "report (conflicted copy).txt"

        let listing = [replacement, original, occupiedCopyName]
        let collision = try reconcileRoot(children: listing, readStartedAt: Date())
        let copy = try XCTUnwrap(db.itemMetadata(ocId: pending.ocId))
        XCTAssertEqual(copy.fileName, "report (conflicted copy 2).txt")
        XCTAssertEqual(copy.status, Status.uploadConflictCopy.rawValue)
        XCTAssertEqual(copy.etag, pending.etag)
        XCTAssertTrue(copy.downloaded)
        XCTAssertFalse(copy.uploaded)
        XCTAssertEqual(db.itemMetadata(ocId: replacement.ocId)?.fileName, pending.fileName)
        XCTAssertFalse(collision.metadatas.contains { $0.fileName == original.fileName })
        XCTAssertEqual(collision.changes.pendingMovePredecessors[replacement.ocId], [copy.ocId])

        let repeated = try reconcileRoot(children: listing, readStartedAt: Date())
        XCTAssertEqual(db.itemMetadata(ocId: pending.ocId), copy)
        XCTAssertFalse(repeated.metadatas.contains { $0.fileName == original.fileName })

        try db.discardPendingUploadWhileModifying(copy)
        _ = try reconcileRoot(children: listing, readStartedAt: Date())
        let rediscovered = try XCTUnwrap(db.itemMetadata(ocId: original.ocId))
        XCTAssertEqual(rediscovered.fileName, original.fileName)
        XCTAssertFalse(rediscovered.deleted)
        XCTAssertFalse(rediscovered.downloaded)
    }

    func testConflictCopyNameFitsTheLimitInUTF8Bytes() throws {
        let name = String(repeating: "é", count: 125) + ".txt"
        var pending = SendableItemMetadata(ocId: "pending-long-name", fileName: name, account: Self.account)
        pending.status = Status.uploadError.rawValue
        pending.uploaded = false
        Self.dbManager.addItemMetadata(pending)

        var replacement = pending
        replacement.ocId = "replacement-long-name"
        replacement.status = Status.normal.rawValue
        replacement.uploaded = true
        _ = try reconcileRoot(children: [replacement], readStartedAt: Date())

        let copy = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: pending.ocId))
        XCTAssertTrue(copy.isPendingConflictCopy)
        XCTAssertLessThanOrEqual(copy.fileName.utf8.count, 255)
        XCTAssertTrue(copy.fileName.hasSuffix(" (conflicted copy).txt"))
    }

    func testConflictCopyChangesNameWhenTheMovedOriginalTakesItsDestination() throws {
        let db = Self.dbManager
        var pending = SendableItemMetadata(ocId: "pending", fileName: "report.txt", account: Self.account)
        pending.status = Status.uploadError.rawValue
        pending.uploaded = false
        pending.downloaded = true
        pending.etag = "local-edit-base"
        db.addItemMetadata(pending)

        var replacement = SendableItemMetadata(ocId: "replacement", fileName: pending.fileName, account: Self.account)
        replacement.uploaded = true
        _ = try reconcileRoot(children: [replacement], readStartedAt: Date())
        let copy = try XCTUnwrap(db.itemMetadata(ocId: pending.ocId))
        XCTAssertTrue(copy.isPendingConflictCopy)
        XCTAssertEqual(copy.fileName, "report (conflicted copy).txt")

        var original = replacement
        original.ocId = pending.ocId
        original.fileName = copy.fileName

        do {
            XCTAssertTrue(db.beginItemModification(ocId: copy.ocId))
            defer { db.endItemModification(ocId: copy.ocId) }
            _ = try reconcileRoot(children: [replacement, original], readStartedAt: Date())
            XCTAssertEqual(db.itemMetadata(ocId: copy.ocId), copy)
        }

        var unconfirmed = copy
        unconfirmed.session = UploadRecovery.conflictCopyVerification(digest: nil, ocId: nil).makeSessionIdentifier()
        db.addItemMetadata(unconfirmed)
        _ = try reconcileRoot(children: [replacement, original], readStartedAt: Date())
        XCTAssertEqual(db.itemMetadata(ocId: copy.ocId), unconfirmed)

        db.addItemMetadata(copy)
        let listing = try reconcileRoot(children: [replacement, original], readStartedAt: Date())
        let renamedCopy = try XCTUnwrap(db.itemMetadata(ocId: pending.ocId))
        XCTAssertTrue(renamedCopy.isPendingConflictCopy)
        XCTAssertNotEqual(renamedCopy.fileName, original.fileName)
        XCTAssertEqual(renamedCopy.etag, pending.etag)
        XCTAssertEqual(listing.metadatas.filter { $0.ocId == copy.ocId }.map(\.fileName), [renamedCopy.fileName])
        XCTAssertNil(listing.changes.pendingMovePredecessors[copy.ocId])
    }

    func testListingStartedBeforeThePendingUploadCannotRenameIt() throws {
        let db = Self.dbManager
        let readStartedAt = Date(timeIntervalSinceReferenceDate: 1)
        var pending = SendableItemMetadata(ocId: "pending", fileName: "report.txt", account: Self.account)
        pending.status = Status.uploadError.rawValue
        pending.uploaded = false
        pending.syncTime = Date()
        db.addItemMetadata(pending)
        var replacement = SendableItemMetadata(ocId: "replacement", fileName: pending.fileName, account: Self.account)
        replacement.uploaded = true

        let result = try reconcileRoot(children: [replacement], readStartedAt: readStartedAt)

        XCTAssertTrue(result.changes.hasDeferredRemoteChanges)
        XCTAssertNil(db.itemMetadata(ocId: replacement.ocId))
        XCTAssertEqual(db.itemMetadata(ocId: pending.ocId), pending)
    }

    func testPaginatedListingKeepsThePendingOwnerAtAReusedName() throws {
        let db = Self.dbManager
        var pending = SendableItemMetadata(ocId: "pending", fileName: "report.txt", account: Self.account)
        pending.status = Status.uploadError.rawValue
        pending.uploaded = false
        pending.etag = "local-edit-base"
        db.addItemMetadata(pending)
        var replacement = SendableItemMetadata(ocId: "replacement", fileName: pending.fileName, account: Self.account)
        replacement.etag = "new-server-file"
        replacement.uploaded = true

        var deferred = false
        let listed = try XCTUnwrap(db.persistPaginatedMetadata(
            target: nil,
            children: [replacement],
            noteDeferredChange: { deferred = true }
        ))
        XCTAssertTrue(deferred)
        XCTAssertEqual(listed.map(\.ocId), [pending.ocId])
        XCTAssertEqual(listed.first?.etag, pending.etag)
        XCTAssertNil(db.itemMetadata(ocId: replacement.ocId))
        XCTAssertEqual(db.itemMetadata(ocId: pending.ocId)?.deleted, false)

        db.removeItemMetadata(ocId: pending.ocId)
        XCTAssertEqual(db.persistPaginatedMetadata(target: nil, children: [replacement])?.map(\.ocId), [replacement.ocId])
        XCTAssertEqual(db.itemMetadata(ocId: replacement.ocId)?.etag, replacement.etag)
    }

    func testListingKeepsFailedUploadMetadata() throws {
        let ocId = "upload-error-\(name)"
        var failedUpload = seedRow(ocId: ocId, etag: "v1", syncTime: Date(timeIntervalSince1970: 1_000_000))
        failedUpload.status = Status.uploadError.rawValue
        failedUpload.sessionError = "Upload cancelled"
        failedUpload.chunkUploadId = "pending-chunk-upload"
        Self.dbManager.addItemMetadata(failedUpload)
        let pending = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: ocId))

        var rescanned = seedRow(ocId: ocId, etag: "v2", syncTime: Date(timeIntervalSince1970: 2_000_000))
        rescanned.uploaded = true
        let page = try XCTUnwrap(Self.dbManager.persistPaginatedMetadata(target: nil, children: [rescanned]))
        XCTAssertEqual(page.count, 1)
        let reported = try XCTUnwrap(page.first)

        XCTAssertEqual(reported, pending)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: ocId), pending)
    }

    /// `visitedDirectory` is local-only and so not part of `isInSameDatabaseStoreableRemoteState`,
    /// so the skip must compare it explicitly or a recorded visit would be silently dropped.
    func testRecordingADirectoryVisitIsAlwaysWritten() throws {
        let ocId = "visit-\(name)"
        var directory = seedRow(ocId: ocId, etag: "v1", syncTime: Date(timeIntervalSince1970: 1_000_000))
        directory.directory = true
        Self.dbManager.addItemMetadata(directory)

        var visited = seedRow(ocId: ocId, etag: "v1", syncTime: Date(timeIntervalSince1970: 2_000_000), visited: true)
        visited.directory = true
        let page = try XCTUnwrap(Self.dbManager.persistPaginatedMetadata(target: visited, children: []))
        XCTAssertTrue(page.isEmpty)

        XCTAssertEqual(
            Self.dbManager.itemMetadata(ocId: ocId)?.visitedDirectory, true,
            "Recording a directory visit must be written even when the remote state is unchanged."
        )
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: ocId)?.syncTime, visited.syncTime)
    }

    /// A server-side move keeps the item's ETag, date and size, so the row found by `ocId` must
    /// still be rewritten when the listing reports it somewhere else.
    func testMovedItemWithUnchangedRemoteStateIsWritten() throws {
        let ocId = "moved-\(name)"
        var original = seedRow(ocId: ocId, etag: "v1", syncTime: Date(timeIntervalSince1970: 1_000_000))
        original.serverUrl = Self.account.davFilesUrl + "/A"
        Self.dbManager.addItemMetadata(original)

        let later = Date(timeIntervalSince1970: 2_000_000)
        var moved = seedRow(ocId: ocId, etag: "v1", syncTime: later)
        moved.serverUrl = Self.account.davFilesUrl + "/B"
        let page = try XCTUnwrap(Self.dbManager.persistPaginatedMetadata(target: nil, children: [moved]))
        XCTAssertEqual(page.map(\.ocId), [ocId])

        let stored = Self.dbManager.itemMetadata(ocId: ocId)
        XCTAssertEqual(stored?.serverUrl, Self.account.davFilesUrl + "/B", "A moved item must be stored at its new location.")
        XCTAssertEqual(stored?.syncTime, later)
    }

    func testSoftDeletedItemWithUnchangedRemoteStateIsRevived() throws {
        let ocId = "revived-\(name)"
        var original = seedRow(ocId: ocId, etag: "v1", syncTime: Date(timeIntervalSince1970: 1_000_000))
        original.deleted = true
        Self.dbManager.addItemMetadata(original)

        let page = try XCTUnwrap(Self.dbManager.persistPaginatedMetadata(
            target: nil,
            children: [seedRow(ocId: ocId, etag: "v1", syncTime: Date(timeIntervalSince1970: 2_000_000))]
        ))
        XCTAssertEqual(page.map(\.ocId), [ocId])

        XCTAssertEqual(
            Self.dbManager.itemMetadata(ocId: ocId)?.deleted, false,
            "An item listed again must no longer be marked deleted."
        )
    }

    /// Extending a lock changes only its timeout, not the file's ETag.
    func testExtendedLockTimeoutIsWritten() throws {
        let ocId = "lock-extended-\(name)"
        var original = seedRow(ocId: ocId, etag: "v1", syncTime: Date(timeIntervalSince1970: 1_000_000))
        original.lock = true
        original.lockTimeOut = Date(timeIntervalSince1970: 3_000_000)
        Self.dbManager.addItemMetadata(original)

        let extendedTimeout = Date(timeIntervalSince1970: 4_000_000)
        var extended = seedRow(ocId: ocId, etag: "v1", syncTime: Date(timeIntervalSince1970: 2_000_000))
        extended.lock = true
        extended.lockTimeOut = extendedTimeout
        let page = try XCTUnwrap(Self.dbManager.persistPaginatedMetadata(target: nil, children: [extended]))
        XCTAssertEqual(page.map(\.ocId), [ocId])

        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: ocId)?.lockTimeOut, extendedTimeout)
    }

    // MARK: - Folder permissions from the parent listing

    private func folder(ocId: String, fileName: String, permissions: String, etag: String = "folder-v1") -> SendableItemMetadata {
        var metadata = SendableItemMetadata(ocId: ocId, fileName: fileName, account: Self.account)
        metadata.directory = true
        metadata.uploaded = true
        metadata.permissions = permissions
        metadata.etag = etag
        metadata.date = Date(timeIntervalSince1970: 1_000_000)
        return metadata
    }

    private func readRoot(listing children: SendableItemMetadata..., rootPermissions: String = "RGDNVCK") -> ChangeSet? {
        let root = folder(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue, fileName: "/", permissions: rootPermissions, etag: "root-v1")

        return try? Self.dbManager.reconcileDepth1Read(
            account: Self.account.ncKitAccount,
            serverUrl: Self.account.davFilesUrl,
            updatedMetadatas: [root] + children,
            keepExistingDownloadState: true,
            preserveDeletedTarget: false,
            recordVisit: true,
            listedWithoutStoredRow: [],
            storedAtListingStart: nil,
            readStartedAt: Date()
        ).changes
    }

    private func reconcileRoot(
        children: [SendableItemMetadata],
        readStartedAt: Date
    ) throws -> (metadatas: [SendableItemMetadata], changes: ChangeSet) {
        let root = folder(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue, fileName: "/", permissions: "RGDNVCK")
        return try Self.dbManager.reconcileDepth1Read(
            account: Self.account.ncKitAccount,
            serverUrl: Self.account.davFilesUrl,
            updatedMetadatas: [root] + children,
            keepExistingDownloadState: true,
            preserveDeletedTarget: false,
            recordVisit: false,
            listedWithoutStoredRow: [],
            storedAtListingStart: nil,
            readStartedAt: readStartedAt
        )
    }

    private func readFolder(_ target: SendableItemMetadata) -> ChangeSet? {
        try? Self.dbManager.reconcileDepth1Read(
            account: Self.account.ncKitAccount,
            serverUrl: Self.account.davFilesUrl + "/" + target.fileName,
            updatedMetadatas: [target],
            keepExistingDownloadState: true,
            preserveDeletedTarget: false,
            recordVisit: true,
            listedWithoutStoredRow: [],
            storedAtListingStart: nil,
            readStartedAt: Date()
        ).changes
    }

    ///
    /// A mount point is listed by its parent without delete, rename and move, while its own read
    /// reports its storage's permissions, so taking each read at face value flagged the folder as
    /// changed on every scan of either.
    ///
    func testMountPointPermissionsFromTheParentListingSurviveItsOwnRead() {
        let ocId = "mount-\(name)"
        let fileName = "Team-\(name)"

        _ = readRoot(listing: folder(ocId: ocId, fileName: fileName, permissions: "RMGCK"))

        let ownRead = readFolder(folder(ocId: ocId, fileName: fileName, permissions: "RMGDNVCK"))
        XCTAssertFalse(
            ownRead?.updated.contains { $0.ocId == ocId } ?? true,
            "The folder's own read must not report it as changed when only its storage's permissions differ."
        )
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: ocId)?.permissions, "RMGCK")

        let rootReread = readRoot(listing: folder(ocId: ocId, fileName: fileName, permissions: "RMGCK"))
        XCTAssertFalse(
            rootReread?.updated.contains { $0.ocId == ocId } ?? true,
            "Re-reading the parent must not report the folder as changed either."
        )
    }

    func testAChangedFolderIsStillReportedByItsOwnRead() {
        let ocId = "changed-mount-\(name)"
        let fileName = "Changed-\(name)"

        _ = readRoot(listing: folder(ocId: ocId, fileName: fileName, permissions: "RMGCK"))

        let ownRead = readFolder(folder(ocId: ocId, fileName: fileName, permissions: "RMGDNVCK", etag: "folder-v2"))
        let reported = ownRead?.updated.first { $0.ocId == ocId }

        XCTAssertNotNil(reported, "A real change found by the folder's own read must still be reported.")
        XCTAssertEqual(reported?.permissions, "RMGCK", "The reported folder must carry the permissions its parent listed.")
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: ocId)?.etag, "folder-v2")
    }

    /// The root container has no parent listing, so its own read is the only source of its permissions.
    func testTheRootContainerTakesItsPermissionsFromItsOwnRead() {
        _ = readRoot()

        _ = readRoot(rootPermissions: "RGCK")

        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue)?.permissions, "RGCK")
    }
}
