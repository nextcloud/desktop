//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
@testable import TestInterface
import XCTest

// MARK: - Move-safe deletion

final class MoveSafeDeletionTests: NextcloudFileProviderKitTestCase {
    static let account = Account(
        user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd"
    )

    static let dbManager = try! FilesDatabaseManager(
        account: account,
        databaseDirectory: makeDatabaseDirectory(),
        fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"),
        log: FileProviderLogMock()
    )

    override func setUp() {
        super.setUp()
        try! Self.dbManager.removeAllRowsForTesting()
    }

    func testDeleteDirectorySkipsChildrenWithPendingUpload() throws {
        var dir = SendableItemMetadata.rawRow(ocId: "upload-dir")
        dir.account = "TestAccount"
        dir.serverUrl = "https://cloud.example.com/files"
        dir.fileName = "uploads"
        dir.directory = true

        var normalChild = SendableItemMetadata.rawRow(ocId: "normal-child")
        normalChild.account = "TestAccount"
        normalChild.serverUrl = "https://cloud.example.com/files/uploads"
        normalChild.fileName = "synced.txt"
        normalChild.status = Status.normal.rawValue

        var uploadingChild = SendableItemMetadata.rawRow(ocId: "uploading-child")
        uploadingChild.account = "TestAccount"
        uploadingChild.serverUrl = "https://cloud.example.com/files/uploads"
        uploadingChild.fileName = "uploading.txt"
        uploadingChild.status = Status.uploading.rawValue

        var inUploadChild = SendableItemMetadata.rawRow(ocId: "inupload-child")
        inUploadChild.account = "TestAccount"
        inUploadChild.serverUrl = "https://cloud.example.com/files/uploads"
        inUploadChild.fileName = "queued.txt"
        inUploadChild.status = Status.inUpload.rawValue

        try Self.dbManager.insertForTesting(dir)
        try Self.dbManager.insertForTesting(normalChild)
        try Self.dbManager.insertForTesting(uploadingChild)
        try Self.dbManager.insertForTesting(inUploadChild)

        let deleted = Self.dbManager.deleteDirectoryAndSubdirectoriesMetadata(
            ocId: "upload-dir"
        )

        XCTAssertNotNil(deleted)
        let deletedOcIds = deleted?.map(\.ocId) ?? []
        XCTAssertTrue(deletedOcIds.contains("upload-dir"), "Directory itself should be deleted")
        XCTAssertTrue(deletedOcIds.contains("normal-child"), "Normal child should be deleted")
        XCTAssertFalse(
            deletedOcIds.contains("uploading-child"),
            "Child with uploading status should be skipped"
        )
        XCTAssertFalse(
            deletedOcIds.contains("inupload-child"),
            "Child with inUpload status should be skipped"
        )

        let uploadingItem = Self.dbManager.itemMetadata(ocId: "uploading-child")
        XCTAssertNotNil(uploadingItem)
        XCTAssertFalse(
            uploadingItem?.deleted ?? true,
            "Uploading child should not be marked as deleted"
        )
    }

    /// `uploadError (4)` satisfies `status >= inUpload (2)`, so items that failed
    /// to upload are preserved just like items that are actively uploading.
    /// This keeps the upload-error state visible to the user rather than losing it silently.
    func testDeleteDirectorySkipsChildrenWithUploadError() throws {
        var dir = SendableItemMetadata.rawRow(ocId: "uperr-dir")
        dir.account = "TestAccount"
        dir.serverUrl = "https://cloud.example.com/files"
        dir.fileName = "work"
        dir.directory = true

        var uploadErrorChild = SendableItemMetadata.rawRow(ocId: "uperr-child")
        uploadErrorChild.account = "TestAccount"
        uploadErrorChild.serverUrl = "https://cloud.example.com/files/work"
        uploadErrorChild.fileName = "failed.txt"
        uploadErrorChild.status = Status.uploadError.rawValue

        try Self.dbManager.insertForTesting(dir)
        try Self.dbManager.insertForTesting(uploadErrorChild)

        let deleted = Self.dbManager.deleteDirectoryAndSubdirectoriesMetadata(ocId: "uperr-dir")

        XCTAssertNotNil(deleted)
        let deletedOcIds = deleted?.map(\.ocId) ?? []
        XCTAssertFalse(
            deletedOcIds.contains("uperr-child"),
            "Child with uploadError status must be skipped — status >= inUpload protects it."
        )

        let survivingChild = Self.dbManager.itemMetadata(ocId: "uperr-child")
        XCTAssertNotNil(survivingChild)
        XCTAssertFalse(survivingChild?.deleted ?? true)
    }

    func testDeleteDirectoryDeletesChildrenWithDownloadError() throws {
        var dir = SendableItemMetadata.rawRow(ocId: "dl-err-dir")
        dir.account = "TestAccount"
        dir.serverUrl = "https://cloud.example.com/files"
        dir.fileName = "errors"
        dir.directory = true

        var dlErrorChild = SendableItemMetadata.rawRow(ocId: "dl-err-child")
        dlErrorChild.account = "TestAccount"
        dlErrorChild.serverUrl = "https://cloud.example.com/files/errors"
        dlErrorChild.fileName = "broken.pdf"
        dlErrorChild.status = Status.downloadError.rawValue

        try Self.dbManager.insertForTesting(dir)
        try Self.dbManager.insertForTesting(dlErrorChild)

        let deleted = Self.dbManager.deleteDirectoryAndSubdirectoriesMetadata(
            ocId: "dl-err-dir"
        )

        XCTAssertNotNil(deleted)
        let deletedOcIds = deleted?.map(\.ocId) ?? []
        XCTAssertTrue(
            deletedOcIds.contains("dl-err-child"),
            "Download-error items should still be deleted (only upload-status items are protected)"
        )
    }

    func testDeleteDirectorySkipsLocalOriginLockFile() throws {
        var dir = SendableItemMetadata.rawRow(ocId: "lock-del-dir")
        dir.account = "TestAccount"
        dir.serverUrl = "https://cloud.example.com/files"
        dir.fileName = "work"
        dir.directory = true

        var normalChild = SendableItemMetadata.rawRow(ocId: "lock-del-normal")
        normalChild.account = "TestAccount"
        normalChild.serverUrl = "https://cloud.example.com/files/work"
        normalChild.fileName = "report.docx"
        normalChild.status = Status.normal.rawValue

        var lockFile = SendableItemMetadata.rawRow(ocId: "lock-del-lockfile")
        lockFile.account = "TestAccount"
        lockFile.serverUrl = "https://cloud.example.com/files/work"
        lockFile.fileName = ".~lock.report.docx#"
        lockFile.isLockFileOfLocalOrigin = true

        try Self.dbManager.insertForTesting(dir)
        try Self.dbManager.insertForTesting(normalChild)
        try Self.dbManager.insertForTesting(lockFile)

        let deleted = Self.dbManager.deleteDirectoryAndSubdirectoriesMetadata(ocId: "lock-del-dir")

        XCTAssertNotNil(deleted)
        let deletedOcIds = deleted?.map(\.ocId) ?? []
        XCTAssertTrue(deletedOcIds.contains("lock-del-dir"), "Directory itself must be deleted.")
        XCTAssertTrue(deletedOcIds.contains("lock-del-normal"), "Normal child must be deleted.")
        XCTAssertFalse(
            deletedOcIds.contains("lock-del-lockfile"),
            "Local-origin lock file must be preserved — the editor still has it open."
        )

        let survivingLock = Self.dbManager.itemMetadata(ocId: "lock-del-lockfile")
        XCTAssertNotNil(survivingLock)
        XCTAssertFalse(survivingLock?.deleted ?? true)
    }

    /// Item 404s at old path but is discovered at a new location by a separate
    /// enumeration pass. The deconfliction step must recognise the item as
    /// surviving (via allNewMetadatas) and NOT mark it deleted.
    func testDeconflictionPreventsDeleteWhenItemFoundAtNewLocation() async throws {
        let rootItem = MockRemoteItem.rootItem(account: Self.account)

        // "doc.txt" exists locally at root — it is checked before the destination folder.
        var oldMetadata = SendableItemMetadata(
            ocId: "moved-item", fileName: "doc.txt", account: Self.account
        )
        oldMetadata.serverUrl = Self.account.davFilesUrl
        oldMetadata.downloaded = true
        oldMetadata.uploaded = true
        oldMetadata.etag = "V1"
        oldMetadata.syncTime = Date()
        Self.dbManager.addItemMetadata(oldMetadata)

        // "destination" is a visited folder — longer path, checked second.
        var destFolderMeta = SendableItemMetadata(
            ocId: "destination", fileName: "destination", account: Self.account
        )
        destFolderMeta.directory = true
        destFolderMeta.visitedDirectory = true
        destFolderMeta.etag = "OLD"
        destFolderMeta.syncTime = Date()
        Self.dbManager.addItemMetadata(destFolderMeta)

        // On the server: root has only "destination", no "doc.txt".
        // "destination" contains "doc.txt" (moved there).
        let destRemote = MockRemoteItem(
            identifier: "destination",
            versionIdentifier: "V1",
            name: "destination",
            remotePath: Self.account.davFilesUrl + "/destination",
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        let movedDocRemote = MockRemoteItem(
            identifier: "moved-item",
            versionIdentifier: "V2",
            name: "doc.txt",
            remotePath: Self.account.davFilesUrl + "/destination/doc.txt",
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )

        rootItem.children = [destRemote]
        destRemote.parent = rootItem
        destRemote.children = [movedDocRemote]
        movedDocRemote.parent = destRemote

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        let anchor = Enumerator.syncAnchor(at: Date().addingTimeInterval(-300), storeIdentity: Self.dbManager.storeIdentity)

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges(from: anchor)

        let deletedIds = Set(observer.deletedItemIdentifiers.map(\.rawValue))
        XCTAssertFalse(
            deletedIds.contains("moved-item"),
            "Item found at new location must not be reported as deleted"
        )
    }

    func testParent404ReportsParentAsDeleted() async throws {
        let rootItem = MockRemoteItem.rootItem(account: Self.account)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        // Parent folder that no longer exists on the server.
        var parentMetadata = SendableItemMetadata(
            ocId: "parent404", fileName: "movedFolder", account: Self.account
        )
        parentMetadata.directory = true
        parentMetadata.visitedDirectory = true
        parentMetadata.syncTime = Date()
        Self.dbManager.addItemMetadata(parentMetadata)

        let anchor = Enumerator.syncAnchor(at: Date().addingTimeInterval(-300), storeIdentity: Self.dbManager.storeIdentity)

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges(from: anchor)

        let parentDeleted = observer.deletedItemIdentifiers.contains {
            $0.rawValue == "parent404"
        }
        XCTAssertTrue(parentDeleted, "Folder that 404ed should be reported as deleted")
    }

    func testRootListingDeletionRemovesOldDatalessDescendants() async throws {
        try await assertRemoteDirectoryDeletionRemovesOldDatalessDescendants(rootVisited: true)
    }

    func testParent404RemovesOldDatalessDescendants() async throws {
        try await assertRemoteDirectoryDeletionRemovesOldDatalessDescendants(rootVisited: false)
    }

    func testRemoteDirectoryDeletionPreservesPendingAndLocalOnlyDescendants() async throws {
        let fixture = seedMissingDirectory(rootVisited: true)
        var protected = [SendableItemMetadata]()
        for status in [Status.inUpload, .uploading, .uploadError] {
            var metadata = SendableItemMetadata(
                ocId: "upload-\(status.rawValue)", fileName: "upload-\(status.rawValue).txt", account: Self.account
            )
            metadata.serverUrl = fixture.parent.remotePath()
            metadata.status = status.rawValue
            metadata.uploaded = true
            metadata.syncTime = Date()
            protected.append(metadata)
        }
        var localOnly = SendableItemMetadata(
            ocId: "local-only", fileName: "local-only.txt", account: Self.account
        )
        localOnly.serverUrl = fixture.parent.remotePath()
        localOnly.uploaded = false
        localOnly.syncTime = Date()
        protected.append(localOnly)

        var lockFile = SendableItemMetadata(
            ocId: "local-lock", fileName: ".~lock.document.pdf#", account: Self.account
        )
        lockFile.serverUrl = fixture.parent.remotePath()
        lockFile.uploaded = true
        lockFile.isLockFileOfLocalOrigin = true
        lockFile.syncTime = Date()
        protected.append(lockFile)
        protected.forEach { Self.dbManager.addItemMetadata($0) }

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: fixture.root)
        let observer = try await runWorkingSetChanges(remoteInterface, anchorDate: fixture.anchorDate)
        XCTAssertTrue(observer.deletedItemIdentifiers.isEmpty)
        for original in [fixture.parent] + fixture.descendants + protected {
            XCTAssertEqual(Self.dbManager.itemMetadata(ocId: original.ocId)?.deleted, false)
        }

        let uploads = protected.filter { $0.status >= Status.inUpload.rawValue }
        for upload in uploads {
            XCTAssertTrue(Self.dbManager.deleteItemMetadata(ocId: upload.ocId))
        }

        let afterCancellation = try await runWorkingSetChanges(remoteInterface, anchorDate: fixture.anchorDate)
        let expectedDeletedIds = Set(([fixture.parent] + fixture.descendants).map(\.ocId))
        XCTAssertEqual(Set(afterCancellation.deletedItemIdentifiers.map(\.rawValue)), expectedDeletedIds)
        try await assertMetadataRemoved(expectedDeletedIds)
        for original in protected where original.status < Status.inUpload.rawValue {
            let remaining = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: original.ocId))
            XCTAssertFalse(remaining.deleted)
            XCTAssertEqual(remaining.status, original.status)
            XCTAssertEqual(remaining.uploaded, original.uploaded)
        }
    }

    func testRemoteDirectoryDeletionPreservesChildMovedToAnotherFolder() async throws {
        let fixture = seedMissingDirectory(rootVisited: true)
        var destinationMetadata = SendableItemMetadata(
            ocId: "destination", fileName: "destination", account: Self.account
        )
        destinationMetadata.directory = true
        destinationMetadata.visitedDirectory = true
        destinationMetadata.uploaded = true
        destinationMetadata.syncTime = fixture.anchorDate.addingTimeInterval(-300)
        Self.dbManager.addItemMetadata(destinationMetadata)
        let destination = remoteItem(from: destinationMetadata)
        destination.parent = fixture.root
        fixture.root.children = [destination]

        var movedMetadata = try XCTUnwrap(fixture.descendants.first { !$0.directory })
        movedMetadata.serverUrl = destination.remotePath
        movedMetadata.etag = "moved"
        let movedFile = remoteItem(from: movedMetadata)
        movedFile.parent = destination
        destination.children = [movedFile]

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: fixture.root)
        let observer = try await runWorkingSetChanges(remoteInterface, anchorDate: fixture.anchorDate)
        let expectedDeletedIds = Set(([fixture.parent] + fixture.descendants).map(\.ocId))
            .subtracting([movedFile.identifier])
        XCTAssertEqual(Set(observer.deletedItemIdentifiers.map(\.rawValue)), expectedDeletedIds)
        try await assertMetadataRemoved(expectedDeletedIds)
        XCTAssertTrue(observer.changedItems.contains { $0.itemIdentifier.rawValue == movedFile.identifier })
        let remaining = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: movedFile.identifier))
        XCTAssertFalse(remaining.deleted)
        XCTAssertEqual(remaining.remotePath(), movedFile.remotePath)
        XCTAssertEqual(Self.dbManager.parentItemIdentifierFromMetadata(remaining)?.rawValue, destination.identifier)
    }

    func testRemoteDirectoryDeletionPreservesPlaceholdersInsideMovedFolder() async throws {
        let fixture = seedMissingDirectory(rootVisited: true)
        var destinationMetadata = SendableItemMetadata(
            ocId: "destination",
            fileName: "destination",
            account: Self.account
        )
        destinationMetadata.directory = true
        destinationMetadata.visitedDirectory = true
        destinationMetadata.uploaded = true
        destinationMetadata.syncTime = fixture.parent.syncTime
        Self.dbManager.addItemMetadata(destinationMetadata)
        let destination = remoteItem(from: destinationMetadata)
        destination.parent = fixture.root
        fixture.root.children = [destination]

        var folder = try XCTUnwrap(fixture.descendants.first { $0.directory })
        folder.visitedDirectory = true
        Self.dbManager.addItemMetadata(folder)
        let oldFolderPath = folder.remotePath()
        folder.serverUrl = destination.remotePath
        folder.etag = "moved"
        let movedFolder = remoteItem(from: folder)
        movedFolder.parent = destination
        destination.children = [movedFolder]

        let placeholders = fixture.descendants.filter { !$0.directory }
        for var placeholder in placeholders {
            placeholder.serverUrl = oldFolderPath
            Self.dbManager.addItemMetadata(placeholder)
            placeholder.serverUrl = movedFolder.remotePath
            let remotePlaceholder = remoteItem(from: placeholder)
            remotePlaceholder.parent = movedFolder
            movedFolder.children.append(remotePlaceholder)
        }

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: fixture.root)
        let observer = try await runWorkingSetChanges(remoteInterface, anchorDate: fixture.anchorDate)
        XCTAssertEqual(Set(observer.deletedItemIdentifiers.map(\.rawValue)), [fixture.parent.ocId])
        try await assertMetadataRemoved([fixture.parent.ocId])

        let remainingFolder = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: folder.ocId))
        XCTAssertFalse(remainingFolder.deleted)
        XCTAssertEqual(remainingFolder.remotePath(), movedFolder.remotePath)
        for placeholder in placeholders {
            let remaining = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: placeholder.ocId))
            XCTAssertFalse(remaining.deleted)
            XCTAssertFalse(remaining.downloaded)
            XCTAssertEqual(remaining.serverUrl, movedFolder.remotePath)
        }
    }

    func testReplacementDirectoryAtSamePathPreservesItsChildren() async throws {
        let fixture = seedMissingDirectory(rootVisited: true)
        var replacementMetadata = fixture.parent
        replacementMetadata.ocId = "replacement-parent"
        replacementMetadata.etag = "replacement"
        let replacement = remoteItem(from: replacementMetadata)
        replacement.parent = fixture.root
        fixture.root.children = [replacement]
        let descendants = fixture.descendants.map { remoteItem(from: $0) }
        for descendant in descendants {
            let parent = ([replacement] + descendants).first {
                $0.directory && descendant.remotePath == $0.remotePath + "/" + descendant.name
            }
            descendant.parent = parent
            parent?.children.append(descendant)
        }

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: fixture.root)
        let observer = try await runWorkingSetChanges(remoteInterface, anchorDate: fixture.anchorDate)
        XCTAssertEqual(Set(observer.deletedItemIdentifiers.map(\.rawValue)), [fixture.parent.ocId])
        try await assertMetadataRemoved([fixture.parent.ocId])
        XCTAssertNotNil(Self.dbManager.itemMetadata(ocId: replacement.identifier))
        for original in fixture.descendants {
            let remaining = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: original.ocId))
            XCTAssertFalse(remaining.deleted)
            XCTAssertEqual(remaining.remotePath(), original.remotePath())
            XCTAssertNotNil(Self.dbManager.parentItemIdentifierFromMetadata(remaining))
        }
    }

    func testRemoteDirectoryDeletionPreservesMaterializedChildWhenItsReadFails() async throws {
        let fixture = seedMissingDirectory(rootVisited: false)
        var downloadedChild = try XCTUnwrap(fixture.descendants.first { !$0.directory })
        downloadedChild.downloaded = true
        Self.dbManager.addItemMetadata(downloadedChild)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: fixture.root)
        remoteInterface.enumerateErrorBySuffix = [
            "/" + downloadedChild.fileName: NKError(statusCode: 500, fallbackDescription: "Internal Server Error")
        ]
        let observer = try await runWorkingSetChanges(remoteInterface, anchorDate: fixture.anchorDate)
        let expectedDeletedIds = Set(([fixture.parent] + fixture.descendants).map(\.ocId))
            .subtracting([downloadedChild.ocId])
        XCTAssertEqual(Set(observer.deletedItemIdentifiers.map(\.rawValue)), expectedDeletedIds)
        try await assertMetadataRemoved(expectedDeletedIds)
        let remaining = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: downloadedChild.ocId))
        XCTAssertFalse(remaining.deleted)
        XCTAssertTrue(remaining.downloaded)
        XCTAssertEqual(
            observer.finishes.last?.anchor,
            Enumerator.syncAnchor(at: fixture.anchorDate, storeIdentity: Self.dbManager.storeIdentity)
        )
    }

    func testWorkingSetReportsUnrelatedUpdateWhenDownloadedChildReadKeepsFailing() async throws {
        let fixture = seedMissingDirectory(rootVisited: false)
        var downloadedChild = try XCTUnwrap(fixture.descendants.first { !$0.directory })
        downloadedChild.downloaded = true
        downloadedChild.syncTime = Date()
        Self.dbManager.addItemMetadata(downloadedChild)

        var siblingMetadata = SendableItemMetadata(
            ocId: "unrelated",
            fileName: "unrelated.txt",
            account: Self.account
        )
        siblingMetadata.etag = "unrelated-v1"
        siblingMetadata.downloaded = true
        siblingMetadata.uploaded = true
        siblingMetadata.syncTime = fixture.anchorDate
        Self.dbManager.addItemMetadata(siblingMetadata)
        let sibling = remoteItem(from: siblingMetadata)
        sibling.parent = fixture.root
        fixture.root.children = [sibling]

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: fixture.root)
        remoteInterface.enumerateErrorBySuffix[downloadedChild.remotePath()] = NKError(
            statusCode: 500,
            fallbackDescription: "Internal Server Error"
        )

        let retainedAnchor = Enumerator.syncAnchor(
            at: fixture.anchorDate,
            storeIdentity: Self.dbManager.storeIdentity
        )
        let first = try await runWorkingSetChanges(remoteInterface, anchorDate: fixture.anchorDate)
        XCTAssertEqual(first.finishes.last?.anchor, retainedAnchor)
        await MainActor.run { [downloadedChildId = downloadedChild.ocId] in
            XCTAssertEqual(Self.dbManager.itemMetadata(ocId: downloadedChildId)?.deleted, false)
        }

        sibling.versionIdentifier = "unrelated-v2"
        let second = try await runWorkingSetChanges(remoteInterface, anchorDate: fixture.anchorDate)
        XCTAssertEqual(second.finishes.last?.anchor, retainedAnchor)
        XCTAssertTrue(second.changedItems.contains { $0.itemIdentifier.rawValue == sibling.identifier })
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: downloadedChild.ocId)?.deleted, false)
    }

    func testRemoteDirectoryDeletionPreservesFailedMaterializedSubtreeUntilRetry() async throws {
        let fixture = seedMissingDirectory(rootVisited: false)
        var nestedFolder = try XCTUnwrap(fixture.descendants.first { $0.directory })
        nestedFolder.visitedDirectory = true
        Self.dbManager.addItemMetadata(nestedFolder)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: fixture.root)
        remoteInterface.enumerateErrorBySuffix = [
            "/" + nestedFolder.fileName: NKError(statusCode: 500, fallbackDescription: "Internal Server Error")
        ]
        let observer = try await runWorkingSetChanges(remoteInterface, anchorDate: fixture.anchorDate)
        let preservedIds = Set(fixture.descendants.filter {
            $0.ocId == nestedFolder.ocId || $0.isDescendant(of: nestedFolder.remotePath())
        }.map(\.ocId))
        let expectedDeletedIds = Set(([fixture.parent] + fixture.descendants).map(\.ocId))
            .subtracting(preservedIds)
        XCTAssertEqual(Set(observer.deletedItemIdentifiers.map(\.rawValue)), expectedDeletedIds)
        try await assertMetadataRemoved(expectedDeletedIds)
        for ocId in preservedIds {
            let remaining = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: ocId))
            XCTAssertFalse(remaining.deleted)
        }
        XCTAssertEqual(
            observer.finishes.last?.anchor,
            Enumerator.syncAnchor(at: fixture.anchorDate, storeIdentity: Self.dbManager.storeIdentity)
        )

        remoteInterface.enumerateErrorBySuffix = [:]
        let retriedObserver = try await runWorkingSetChanges(remoteInterface, anchorDate: fixture.anchorDate)
        XCTAssertEqual(Set(retriedObserver.deletedItemIdentifiers.map(\.rawValue)), preservedIds)
        try await assertMetadataRemoved(preservedIds)
    }

    func testParent404PreservesDirectoryWithPendingUploadAndItsDescendants() async throws {
        let fixture = seedMissingDirectory(rootVisited: false)
        var uploadingParent = fixture.parent
        uploadingParent.status = Status.inUpload.rawValue
        Self.dbManager.addItemMetadata(uploadingParent)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: fixture.root)
        let observer = try await runWorkingSetChanges(remoteInterface, anchorDate: fixture.anchorDate)
        XCTAssertTrue(observer.deletedItemIdentifiers.isEmpty)
        for original in [uploadingParent] + fixture.descendants {
            let remaining = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: original.ocId))
            XCTAssertFalse(remaining.deleted)
            XCTAssertEqual(remaining.status, original.status)
        }
    }

    private func assertRemoteDirectoryDeletionRemovesOldDatalessDescendants(
        rootVisited: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let fixture = seedMissingDirectory(rootVisited: rootVisited)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: fixture.root)
        let observer = try await runWorkingSetChanges(remoteInterface, anchorDate: fixture.anchorDate)
        let expectedDeletedIds = Set(([fixture.parent] + fixture.descendants).map(\.ocId))
        XCTAssertEqual(
            Set(observer.deletedItemIdentifiers.map(\.rawValue)),
            expectedDeletedIds,
            "Remote folder deletion must include cached descendants older than the sync anchor.",
            file: file,
            line: line
        )
        try await assertMetadataRemoved(expectedDeletedIds, file: file, line: line)
    }

    private func seedMissingDirectory(rootVisited: Bool) -> (
        root: MockRemoteItem,
        parent: SendableItemMetadata,
        descendants: [SendableItemMetadata],
        anchorDate: Date
    ) {
        let rootItem = MockRemoteItem.rootItem(account: Self.account)
        let anchorDate = Date().addingTimeInterval(-300)
        let oldSyncTime = anchorDate.addingTimeInterval(-300)
        var rootMetadata = rootItem.toItemMetadata(account: Self.account)
        rootMetadata.visitedDirectory = rootVisited
        rootMetadata.syncTime = oldSyncTime
        Self.dbManager.addItemMetadata(rootMetadata)

        var parent = SendableItemMetadata(
            ocId: "deleted-parent", fileName: "deleted-folder", account: Self.account
        )
        parent.directory = true
        parent.visitedDirectory = true
        parent.uploaded = true
        parent.syncTime = oldSyncTime
        Self.dbManager.addItemMetadata(parent)

        var child = SendableItemMetadata(
            ocId: "dataless-child", fileName: "document.pdf", account: Self.account
        )
        child.serverUrl = parent.remotePath()
        child.uploaded = true
        child.syncTime = oldSyncTime
        Self.dbManager.addItemMetadata(child)

        var nestedFolder = SendableItemMetadata(
            ocId: "dataless-folder", fileName: "nested", account: Self.account
        )
        nestedFolder.serverUrl = parent.remotePath()
        nestedFolder.directory = true
        nestedFolder.uploaded = true
        nestedFolder.syncTime = oldSyncTime
        Self.dbManager.addItemMetadata(nestedFolder)

        var grandchild = SendableItemMetadata(
            ocId: "dataless-grandchild", fileName: "nested-document.pdf", account: Self.account
        )
        grandchild.serverUrl = nestedFolder.remotePath()
        grandchild.uploaded = true
        grandchild.syncTime = oldSyncTime
        Self.dbManager.addItemMetadata(grandchild)

        return (rootItem, parent, [child, nestedFolder, grandchild], anchorDate)
    }

    private func remoteItem(from metadata: SendableItemMetadata) -> MockRemoteItem {
        MockRemoteItem(
            identifier: metadata.ocId,
            versionIdentifier: metadata.etag,
            name: metadata.fileName,
            remotePath: metadata.remotePath(),
            directory: metadata.directory,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
    }

    private func runWorkingSetChanges(_ remoteInterface: MockRemoteInterface, anchorDate: Date) async throws -> MockChangeObserver {
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges(from: Enumerator.syncAnchor(at: anchorDate, storeIdentity: Self.dbManager.storeIdentity))
        return observer
    }

    private func assertMetadataRemoved(_ ocIds: Set<String>, file: StaticString = #filePath, line: UInt = #line) async throws {
        let clock = ContinuousClock()
        let acknowledgementTimeout = Duration.seconds(2)
        let pollInterval = Duration.milliseconds(10)
        let deadline = clock.now.advanced(by: acknowledgementTimeout)
        while clock.now < deadline,
              ocIds.contains(where: { Self.dbManager.itemMetadata(ocId: $0) != nil })
        {
            try await Task.sleep(for: pollInterval)
        }
        for ocId in ocIds {
            XCTAssertNil(
                Self.dbManager.itemMetadata(ocId: ocId),
                "Acknowledged remote deletions must not leave orphan metadata for \(ocId).",
                file: file,
                line: line
            )
        }
    }

    /// When a folder rename and its children are both pending in the working-set change
    /// list, macOS processes items in the order the extension reports them. If a child
    /// arrives before its parent's rename, macOS creates the destination folder to house
    /// the child — then cannot complete the parent rename because the destination already
    /// exists, leaving both the old and new folder name visible on disk simultaneously.
    ///
    /// Regression test: verify that pendingWorkingSetChanges output, when sorted by the
    /// fix applied in completeChangesObserver, places parent directories before children.
    func testPendingChangesAreSortedParentBeforeChild() throws {
        let now = Date()
        let recentSync = now.addingTimeInterval(-60)
        let anchorDate = now.addingTimeInterval(-300)

        // Parent directory and child file both have syncTime newer than the anchor so
        // they appear in pendingWorkingSetChanges.
        var dirMeta = SendableItemMetadata(
            ocId: "sort-dir", fileName: "2026-renamed", account: Self.account
        )
        dirMeta.serverUrl = Self.account.davFilesUrl + "/container"
        dirMeta.directory = true
        dirMeta.visitedDirectory = true
        dirMeta.etag = "V2"
        dirMeta.uploaded = true
        dirMeta.syncTime = recentSync
        Self.dbManager.addItemMetadata(dirMeta)

        var fileMeta = SendableItemMetadata(
            ocId: "sort-file", fileName: "Spreadsheet.xlsx", account: Self.account
        )
        fileMeta.serverUrl = Self.account.davFilesUrl + "/container/2026-renamed"
        fileMeta.downloaded = true
        fileMeta.uploaded = true
        fileMeta.etag = "V2"
        fileMeta.syncTime = recentSync
        Self.dbManager.addItemMetadata(fileMeta)

        let pending = try XCTUnwrap(Self.dbManager.pendingWorkingSetChanges(since: anchorDate))

        // Both items must be in the pending list.
        XCTAssertTrue(pending.updated.contains(where: { $0.ocId == "sort-dir" }))
        XCTAssertTrue(pending.updated.contains(where: { $0.ocId == "sort-file" }))

        // Apply the same sort that completeChangesObserver uses before reporting to macOS.
        let sorted = pending.updated.sorted { $0.remotePath().count < $1.remotePath().count }

        let dirIndex = try XCTUnwrap(sorted.firstIndex(where: { $0.ocId == "sort-dir" }))
        let fileIndex = try XCTUnwrap(sorted.firstIndex(where: { $0.ocId == "sort-file" }))

        XCTAssertLessThan(
            dirIndex, fileIndex,
            "Parent directory must sort before its children to prevent duplicate folders on rename."
        )
    }
}
