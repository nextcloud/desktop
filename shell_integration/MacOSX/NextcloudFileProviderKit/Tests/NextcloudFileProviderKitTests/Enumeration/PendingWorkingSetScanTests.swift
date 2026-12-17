//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import Testing
@testable import TestInterface

@Suite("Pending edits in the working-set scan")
struct PendingWorkingSetScanTests {
    enum OriginalFolderLocation: CaseIterable {
        case missing
        case replacedWithDirectory
    }

    enum MissingContainerState: CaseIterable {
        case pendingEdit
        case movedWhileCheckingParent
        case confirmedMissing
    }

    private let account = Account(user: UUID().uuidString, id: "user", serverUrl: "https://mock.nc.com", password: "password")

    private func add(
        _ name: String,
        id: String,
        to parent: MockRemoteItem,
        directory: Bool = false
    ) -> MockRemoteItem {
        let item = MockRemoteItem(
            identifier: id,
            name: name,
            remotePath: parent.remotePath + "/" + name,
            directory: directory,
            account: account.ncKitAccount,
            username: account.username,
            userId: account.id,
            serverUrl: account.serverUrl
        )
        item.parent = parent
        parent.children.append(item)
        return item
    }

    private func recordVisit(_ directory: MockRemoteItem, in manager: FilesDatabaseManager) {
        var metadata = directory.toItemMetadata(account: account)
        metadata.visitedDirectory = true
        manager.addItemMetadata(metadata)
    }

    @Test(arguments: [false, true])
    func trashedPendingEditDoesNotBlockUnrelatedRemoteDeletion(hasFilesUpload: Bool) async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let trash = MockRemoteItem.rootTrashItem(account: account)
        let remote = MockRemoteInterface(account: account, rootItem: root, rootTrashItem: trash)
        remote.trashListingError = NKError(statusCode: 503, fallbackDescription: "Trash temporarily unavailable")
        recordVisit(root, in: manager)
        let folder = add("Folder", id: "folder", to: root, directory: true)
        recordVisit(folder, in: manager)
        let deleted = add("deleted.txt", id: "deleted", to: folder)
        manager.addItemMetadata(deleted.toItemMetadata(account: account))
        folder.children.removeAll()
        if hasFilesUpload {
            let active = add("active.txt", id: "active", to: root)
            manager.addItemMetadata(active.toItemMetadata(account: account))
            let activeMetadata = try #require(manager.itemMetadata(ocId: active.identifier))
            _ = try #require(try manager.beginContentUpload(ocId: activeMetadata.ocId, destinationURL: activeMetadata.remotePath(), baseVersion: Data(activeMetadata.etag.utf8)))
        }
        let toTrash = add("pending.txt", id: "trash-pending", to: root)
        manager.addItemMetadata(toTrash.toItemMetadata(account: account))
        let cached = try #require(manager.itemMetadata(ocId: toTrash.identifier))
        let pending = try #require(try manager.beginContentUpload(ocId: cached.ocId, destinationURL: cached.remotePath(), baseVersion: Data(cached.etag.utf8)))
        let pendingItem = Item(
            metadata: pending,
            parentItemIdentifier: .rootContainer,
            account: account,
            remoteInterface: remote,
            dbManager: manager
        )
        let (_, trashError) = await Item.trash(
            pendingItem,
            account: account,
            dbManager: manager,
            domain: nil,
            log: FileProviderLogMock()
        )
        try #require(trashError != nil)
        let trashed = try #require(manager.itemMetadata(ocId: pending.ocId))
        try #require(trashed.isTrashed)
        try #require(trashed.hasPendingUpload)

        let anchor = Enumerator.syncAnchor(at: Date(), storeIdentity: manager.storeIdentity)
        let observer = try changeObserver(manager: manager, remote: remote)
        try await observer.enumerateChanges(from: anchor)

        #expect(observer.deletedItemIdentifiers.contains(.init(deleted.identifier)))
    }

    @Test func pendingFilesUploadsIncludeDAVResponsePaths() throws {
        let account = Account(user: UUID().uuidString, id: "user", serverUrl: "https://mock.nc.com/my%20cloud", password: "password")
        let manager = DatabaseTestSuites.makeManager(account: account)
        let responseFilesRoot = "https://mock.nc.com/my cloud/remote.php/dav/files/user"
        var pending = SendableItemMetadata(ocId: "pending", fileName: "edited.txt", account: account)
        pending.serverUrl = responseFilesRoot
        pending.status = Status.uploading.rawValue
        manager.addItemMetadata(pending)

        let uploads = try #require(manager.workingSetPendingUploads())
        #expect(uploads.map(\.ocId) == [pending.ocId])
    }

    @Test(arguments: OriginalFolderLocation.allCases)
    func movedParentKeepsItsPendingChild(location: OriginalFolderLocation) async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let originalFolder = add("original", id: "folder", to: root, directory: true)
        let file = add("pending.txt", id: "pending", to: originalFolder)
        let remote = MockRemoteInterface(account: account, rootItem: root)
        recordVisit(root, in: manager)
        recordVisit(originalFolder, in: manager)
        manager.addItemMetadata(file.toItemMetadata(account: account))
        let originalFile = try #require(manager.itemMetadata(ocId: file.identifier))
        let pending = try #require(try manager.beginContentUpload(ocId: originalFile.ocId, destinationURL: originalFile.remotePath(), baseVersion: Data(originalFile.etag.utf8)))
        let originalPath = originalFolder.remotePath
        let destination = root.remotePath + "/new"
        let (_, _, moveError) = await remote.move(
            remotePathSource: originalPath,
            remotePathDestination: destination,
            account: account
        )
        try #require(moveError == .success)

        if location == .replacedWithDirectory {
            _ = add("original", id: "replacement", to: root, directory: true)
        }

        let anchor = Enumerator.syncAnchor(at: Date(), storeIdentity: manager.storeIdentity)
        let observer = try changeObserver(manager: manager, remote: remote)
        try await observer.enumerateChanges(from: anchor)

        let stored = try #require(manager.itemMetadata(ocId: file.identifier))
        #expect(stored.session == pending.session)
        #expect(stored.status == pending.status)
        #expect(observer.deletedItemIdentifiers.isEmpty)
        #expect(stored.remotePath() == file.remotePath)
        #expect(observer.changedItems.contains { $0.itemIdentifier.rawValue == file.identifier })
    }

    @Test(arguments: MissingContainerState.allCases)
    func missingContainerChangesUseTheCurrentFolderState(state: MissingContainerState) async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let folder = add("folder", id: "folder", to: root, directory: true)
        let original = add("edited.txt", id: "original", to: folder)
        recordVisit(root, in: manager)
        recordVisit(folder, in: manager)
        var child = original.toItemMetadata(account: account)
        if state == .pendingEdit {
            child.uploaded = false
            child.downloaded = true
            child.status = Status.uploadConflictCopy.rawValue
        }
        manager.addItemMetadata(child)
        let remote = MockRemoteInterface(account: account, rootItem: root)
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            log: FileProviderLogMock()
        )
        root.removeChild(folder)
        let newFolderName = "moved-folder"
        if state == .movedWhileCheckingParent {
            let rootPath = root.remotePath
            let folderID = folder.identifier
            remote.enumerateCallHandler = { path, depth, _, _, _, _, _, _ in
                guard path == rootPath, depth == .targetAndDirectChildren else { return }
                #expect(manager.renameDirectoryAndPropagateToChildren(
                    ocId: folderID,
                    newServerUrl: rootPath,
                    newFileName: newFolderName
                ) != nil)
            }
        }

        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges()
        let deletedFolder = observer.deletedItemIdentifiers.contains(.init(folder.identifier))
        let storedFolder = manager.itemMetadata(ocId: folder.identifier)
        switch state {
            case .pendingEdit:
                #expect(!deletedFolder)
                #expect(storedFolder?.deleted == false)
                #expect(manager.itemMetadata(ocId: child.ocId) == child)
            case .movedWhileCheckingParent:
                #expect(!deletedFolder)
                #expect(storedFolder?.fileName == newFolderName)
                #expect(storedFolder?.deleted == false)
            case .confirmedMissing:
                #expect(deletedFolder)
                #expect(storedFolder?.deleted != false)
        }
    }

    @Test(arguments: [false, true])
    func aReusedNameCreatesAConflictCopyWithoutSearchingOtherFolders(originalMoved: Bool) async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let source = add("source", id: "source", to: root, directory: true)
        let destination = add("unvisited", id: "unvisited", to: root, directory: true)
        let original = add("edited.txt", id: "original", to: source)
        let originalPath = original.remotePath
        manager.addItemMetadata(source.toItemMetadata(account: account))

        var pending = original.toItemMetadata(account: account)
        pending.uploaded = false
        pending.status = Status.uploadAwaitingReconciliation.rawValue
        manager.addItemMetadata(pending)

        let remote = MockRemoteInterface(account: account, rootItem: root)
        if originalMoved {
            let (_, _, error) = await remote.move(
                remotePathSource: originalPath,
                remotePathDestination: destination.remotePath + "/" + original.name,
                account: account
            )
            try #require(error == .success)
        } else {
            source.removeChild(original)
        }
        let replacement = add(original.name, id: "replacement", to: source)
        let recorder = EnumeratePathRecorder()
        recorder.record(on: remote)

        let observer = try changeObserver(manager: manager, remote: remote)
        observer.suggestedBatchSize = 1
        try await observer.enumerateChanges()

        let copy = try #require(manager.itemMetadata(ocId: pending.ocId))
        #expect(copy.isPendingConflictCopy)
        #expect(copy.fileName == "edited (conflicted copy).txt")
        #expect(copy.serverUrl == source.remotePath)
        #expect(manager.itemMetadata(ocId: replacement.identifier)?.remotePath() == originalPath)
        #expect(observer.deletedItemIdentifiers.isEmpty)
        let reported = observer.changedItems.filter {
            $0.itemIdentifier.rawValue == pending.ocId || $0.itemIdentifier.rawValue == replacement.identifier
        }
        #expect(reported.map(\.itemIdentifier.rawValue) == [pending.ocId, replacement.identifier])
        #expect(reported.map(\.filename) == [copy.fileName, replacement.name])
        #expect(recorder.paths.contains(source.remotePath))
        #expect(!recorder.paths.contains(destination.remotePath))

        if originalMoved {
            func readDestination() async -> RemoteReadResult {
                await Enumerator.readServerUrl(
                    destination.remotePath,
                    account: account,
                    remoteInterface: remote,
                    dbManager: manager,
                    log: FileProviderLogMock()
                )
            }

            let beforeUpload = await readDestination()
            #expect(beforeUpload.metadatas?.contains { $0.ocId == pending.ocId } != true)
            #expect(manager.itemMetadata(ocId: pending.ocId) == copy)

            let item = try #require(reported.first as? Item)
            let localContents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: localContents) }
            try Data("local edit".utf8).write(to: localContents)
            let uploadedCopyID = "uploaded-copy"
            remote.uploadIdentifierOverride = uploadedCopyID
            let (uploaded, error) = await item.modify(
                itemTarget: item,
                baseVersion: item.itemVersion,
                changedFields: [.contents],
                contents: localContents,
                dbManager: manager
            )
            try #require(error == nil)
            #expect(uploaded?.itemIdentifier.rawValue == uploadedCopyID)

            let afterUpload = await readDestination()
            #expect(afterUpload.error == nil)
            #expect(afterUpload.metadatas?.contains { $0.ocId == pending.ocId } == true)
            #expect(manager.itemMetadata(ocId: pending.ocId)?.remotePath() == original.remotePath)
            #expect(manager.itemMetadata(ocId: uploadedCopyID)?.remotePath() == copy.remotePath())
        }
    }

    @Test(arguments: [false, true])
    func anUnreportedConflictCopyPrecedesItsReplacement(paged: Bool) async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let folder = add("folder", id: "folder", to: root, directory: true)
        let original = add("edited.txt", id: "original", to: folder)
        recordVisit(root, in: manager)
        recordVisit(folder, in: manager)
        var pending = original.toItemMetadata(account: account)
        pending.uploaded = false
        pending.downloaded = true
        pending.status = Status.uploadAwaitingReconciliation.rawValue
        manager.addItemMetadata(pending)
        try #require(manager.markReported([pending]))
        let anchor = Enumerator.syncAnchor(at: Date(), storeIdentity: manager.storeIdentity)
        folder.removeChild(original)
        let replacement = add(original.name, id: "replacement", to: folder)
        let remote = MockRemoteInterface(account: account, rootItem: root)
        let read = await Enumerator.readServerUrl(
            folder.remotePath,
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            log: FileProviderLogMock()
        )
        try #require(read.error == nil)
        try #require(manager.itemMetadata(ocId: pending.ocId)?.isPendingConflictCopy == true)

        var ids: [String] = []
        if paged {
            remote.capabilities = remote.capabilities.replacingOccurrences(of: "\"major\": 28", with: "\"major\": 33")
            remote.pagination = true
            let enumerator = try Enumerator(
                enumeratedItemIdentifier: .init(folder.identifier),
                account: account,
                remoteInterface: remote,
                dbManager: manager,
                pageSize: 2,
                log: FileProviderLogMock()
            )
            var cursor: NSFileProviderPage? = NSFileProviderPage.initialPageSortedByName as NSFileProviderPage
            while let page = cursor {
                let observer = MockEnumerationObserver(enumerator: enumerator)
                try await observer.enumerateItemsPage(page: page)
                ids += observer.items.map(\.itemIdentifier.rawValue)
                cursor = observer.page
            }
        } else {
            let observer = try changeObserver(manager: manager, remote: remote)
            observer.suggestedBatchSize = 1
            try await observer.enumerateChanges(from: anchor)
            ids = observer.changedItems.map(\.itemIdentifier.rawValue)
        }
        let collisionIDs = ids.filter { $0 == pending.ocId || $0 == replacement.identifier }
        #expect(collisionIDs == [pending.ocId, replacement.identifier])
    }

    @Test func aReplayedReplacementWaitsWhenItsConflictCopyIsRenamedAgain() async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let folder = add("folder", id: "folder", to: root, directory: true)
        let original = add("edited.txt", id: "original", to: folder)
        recordVisit(root, in: manager)
        recordVisit(folder, in: manager)
        var pending = original.toItemMetadata(account: account)
        pending.uploaded = false
        pending.downloaded = true
        pending.status = Status.uploadAwaitingReconciliation.rawValue
        manager.addItemMetadata(pending)
        try #require(manager.markReported([pending]))
        let anchor = Enumerator.syncAnchor(at: Date(), storeIdentity: manager.storeIdentity)
        folder.removeChild(original)
        let replacement = add(original.name, id: "replacement", to: folder)
        let remote = MockRemoteInterface(account: account, rootItem: root)
        let read = await Enumerator.readServerUrl(
            folder.remotePath,
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            log: FileProviderLogMock()
        )
        try #require(read.error == nil)
        let firstCopy = try #require(manager.itemMetadata(ocId: pending.ocId))
        try #require(firstCopy.isPendingConflictCopy)
        let secondReplacement = add(firstCopy.fileName, id: "second-replacement", to: folder)

        let observer = try changeObserver(manager: manager, remote: remote)
        observer.suggestedBatchSize = 1
        try await observer.enumerateChanges(from: anchor)
        let secondCopy = try #require(manager.itemMetadata(ocId: pending.ocId))
        #expect(secondCopy.isPendingConflictCopy)
        #expect(secondCopy.fileName != firstCopy.fileName)
        let collisionIDs = observer.changedItems.map(\.itemIdentifier.rawValue).filter {
            $0 == pending.ocId || $0 == replacement.identifier || $0 == secondReplacement.identifier
        }
        #expect(collisionIDs.count == 3)
        #expect(collisionIDs.first == pending.ocId)
    }

    enum MissingPendingFolder: CaseIterable {
        case removed
        case replacedByDirectory
        case replacedByFile
    }

    @Test(arguments: MissingPendingFolder.allCases, [false, true])
    func missingPendingUploadFolderDoesNotBlockVerifiedDeletions(state: MissingPendingFolder, nested: Bool) async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let missing = add("missing", id: "missing", to: root, directory: true)
        let source = nested ? add("source", id: "source", to: missing, directory: true) : missing
        let file = add("pending.txt", id: "42", to: source)
        let tracked = add("tracked", id: "tracked", to: root, directory: true)
        let removed = add("removed.txt", id: "removed", to: tracked)
        for directory in [root, missing, source, tracked] {
            recordVisit(directory, in: manager)
        }
        manager.addItemMetadata(removed.toItemMetadata(account: account))
        let pending = rejectedUpload(file, in: manager)
        var copy = add("copy.txt", id: "43", to: source).toItemMetadata(account: account)
        copy.uploaded = false
        copy.status = Status.uploadConflictCopy.rawValue
        copy.session = UploadRecovery.conflictCopyVerification(digest: "edit-digest", ocId: "accepted-copy").makeSessionIdentifier()
        manager.addItemMetadata(copy)
        root.removeChild(missing)
        tracked.removeChild(removed)
        if state != .removed {
            _ = add(missing.name, id: "replacement", to: root, directory: state == .replacedByDirectory)
        }
        let remote = MockRemoteInterface(account: account, rootItem: root)
        let lookups = EnumeratePathRecorder()
        remote.fileIdSearchHandler = { fileId in
            lookups.add(fileId)
            return nil
        }

        let observer = try changeObserver(manager: manager, remote: remote)
        try await observer.enumerateChanges()

        #expect(lookups.paths == [pending.fileId])
        #expect(observer.deletedItemIdentifiers == [.init(removed.identifier)])
        #expect(manager.itemMetadata(ocId: missing.identifier)?.deleted == false)
        #expect(manager.itemMetadata(ocId: "replacement") == nil)
        #expect(manager.itemMetadata(ocId: pending.ocId) == pending)
        #expect(manager.itemMetadata(ocId: copy.ocId)?.session == copy.session)
        #expect(manager.itemMetadata(ocId: copy.ocId) == copy)
    }

    @Test(arguments: [false, true])
    func searchFindsPendingEditMovedOutOfAMissingFolder(nested: Bool) async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let source = add("source", id: "source", to: root, directory: true)
        let file = add("pending.txt", id: "42", to: source)
        let unopened = add("unvisited", id: "unvisited", to: root, directory: true)
        let destination = nested ? add("inside", id: "inside", to: unopened, directory: true) : unopened
        let unrelated = add("unrelated", id: "unrelated", to: root, directory: true)
        recordVisit(root, in: manager)
        recordVisit(source, in: manager)
        let pending = rejectedUpload(file, in: manager)
        file.move(to: destination, renamingTo: "moved.txt")
        root.removeChild(source)
        let remote = MockRemoteInterface(account: account, rootItem: root)
        let reads = EnumeratePathRecorder()
        reads.record(on: remote)
        let observer = try changeObserver(manager: manager, remote: remote)
        observer.suggestedBatchSize = 1
        let anchor = Enumerator.syncAnchor(at: Date(), storeIdentity: manager.storeIdentity)
        try await observer.enumerateChanges(from: anchor)

        let stored = try #require(manager.itemMetadata(ocId: pending.ocId))
        #expect(stored.remotePath() == file.remotePath)
        #expect(stored.status == Status.uploadError.rawValue)
        #expect(stored.downloaded && !stored.uploaded)
        #expect(stored.etag == pending.etag)
        #expect(!observer.deletedItemIdentifiers.contains(.init(source.identifier)))
        let reported = observer.changedItems.first { $0.itemIdentifier == .init(pending.ocId) }
        #expect(reported?.parentItemIdentifier == .init(destination.identifier))
        #expect(reported?.filename == file.name)
        #expect(reads.paths.contains(destination.remotePath))
        #expect(!reads.paths.contains(unrelated.remotePath))

        let next = try changeObserver(manager: manager, remote: remote)
        try await next.enumerateChanges(from: observer.finishes.last?.anchor)
        #expect(next.deletedItemIdentifiers.contains(.init(source.identifier)))
        #expect(manager.itemMetadata(ocId: pending.ocId)?.remotePath() == file.remotePath)
    }

    enum LookupFailure: CaseIterable {
        case unavailable
        case unexpectedStatus
        case wrongAccount
        case differentIdentity
        case differentType
        case differentPath
        case differentParent
        case wrongFileId
        case wrongOcId
        case outsideFilesRoot
        case invalidated
    }

    @Test(arguments: LookupFailure.allCases)
    func unverifiedMovePreservesPendingEdit(failure: LookupFailure) async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let source = add("source", id: "source", to: root, directory: true)
        let file = add("pending.txt", id: "42", to: source)
        let destination = add("unvisited", id: "unvisited", to: root, directory: true)
        recordVisit(root, in: manager)
        recordVisit(source, in: manager)
        let pending = rejectedUpload(file, in: manager)
        file.move(to: destination)
        root.removeChild(source)
        let remote = MockRemoteInterface(account: account, rootItem: root)
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            log: FileProviderLogMock()
        )
        var candidate = file.toNKFile()
        switch failure {
            case .unexpectedStatus:
                remote.fileIdSearchStatusCode = 200
            case .wrongAccount:
                candidate.account = "other"
            case .differentIdentity:
                file.identifier = "other"
            case .differentType:
                destination.removeChild(file)
                _ = add(file.name, id: file.identifier, to: destination, directory: true)
            case .differentPath:
                candidate.fileName = "stale.txt"
            case .differentParent:
                candidate.serverUrl += "/deeper"
            case .wrongFileId:
                candidate.fileId = "99"
            case .wrongOcId:
                candidate.ocId = "other"
            case .outsideFilesRoot:
                candidate.serverUrl = account.trashUrl
            case .unavailable:
                remote.fileIdSearchStatusCode = 503
            case .invalidated:
                break
        }
        remote.fileIdSearchHandler = { [weak enumerator, candidate] _ in
            if failure == .invalidated {
                enumerator?.invalidate()
            }
            return candidate
        }

        _ = await enumerator.scanMaterialisedItemsForRemoteChanges()

        #expect(remote.lastSearchedFileId == pending.fileId)
        #expect(manager.itemMetadata(ocId: pending.ocId) == pending)
        #expect(manager.itemMetadata(ocId: source.identifier)?.deleted == false)
    }

    @Test func missingFolderLookupsRotateAcrossPasses() async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let source = add("source", id: "source", to: root, directory: true)
        recordVisit(root, in: manager)
        recordVisit(source, in: manager)
        let identifiers = ["41", "42"]
        for id in identifiers {
            _ = rejectedUpload(add(id, id: id, to: source), in: manager)
        }
        root.removeChild(source)
        let remote = MockRemoteInterface(account: account, rootItem: root)
        let lookups = EnumeratePathRecorder()
        remote.fileIdSearchHandler = { fileId in
            lookups.add(fileId)
            return nil
        }
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            scanLimits: WorkingSetScanLimits(listingBudget: .seconds(10), resumeDelay: .zero, concurrentListings: 1),
            log: FileProviderLogMock()
        )

        for count in 1 ... identifiers.count {
            _ = await enumerator.scanMaterialisedItemsForRemoteChanges()
            #expect(lookups.count == count)
        }
        #expect(Set(lookups.paths) == Set(identifiers))
    }

    private func rejectedUpload(_ file: MockRemoteItem, in manager: FilesDatabaseManager) -> SendableItemMetadata {
        var pending = file.toItemMetadata(account: account)
        pending.uploaded = false
        pending.downloaded = true
        pending.status = Status.uploadAwaitingReconciliation.rawValue
        manager.addItemMetadata(pending)
        return pending
    }

    private func changeObserver(manager: FilesDatabaseManager, remote: MockRemoteInterface) throws -> MockChangeObserver {
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            log: FileProviderLogMock()
        )
        return MockChangeObserver(enumerator: enumerator)
    }
}
