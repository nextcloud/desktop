//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import os
import Testing
@testable import TestInterface

@Suite("Pending edits in the working-set scan")
struct PendingWorkingSetScanTests {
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
            _ = try #require(manager.setStatusForItemMetadata(activeMetadata, status: .uploading))
        }
        let toTrash = add("pending.txt", id: "trash-pending", to: root)
        manager.addItemMetadata(toTrash.toItemMetadata(account: account))
        let cached = try #require(manager.itemMetadata(ocId: toTrash.identifier))
        let pending = try #require(manager.setStatusForItemMetadata(cached, status: .uploading))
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

    enum OriginalFolderLocation: CaseIterable {
        case missing
        case replacedWithDirectory
        case replacedWithFile
        case unavailable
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
        let pending = try #require(manager.setStatusForItemMetadata(originalFile, status: .uploading))
        let originalPath = originalFolder.remotePath
        let destination = root.remotePath + "/new"
        let (_, _, moveError) = await remote.move(
            remotePathSource: originalPath,
            remotePathDestination: destination,
            account: account
        )
        try #require(moveError == .success)

        if location == .replacedWithDirectory || location == .replacedWithFile {
            _ = add("original", id: "replacement", to: root, directory: location == .replacedWithDirectory)
        } else if location == .unavailable {
            remote.enumerateErrorBySuffix[originalPath] = NKError(statusCode: 503, fallbackDescription: "Unavailable")
        }

        let anchor = Enumerator.syncAnchor(at: Date(), storeIdentity: manager.storeIdentity)
        let observer = try changeObserver(manager: manager, remote: remote)
        try await observer.enumerateChanges(from: anchor)

        let stored = try #require(manager.itemMetadata(ocId: file.identifier))
        #expect(stored.session == pending.session)
        #expect(stored.status == pending.status)
        #expect(observer.deletedItemIdentifiers.isEmpty)
        if location == .unavailable {
            #expect(stored.remotePath() == originalFile.remotePath())
        } else {
            #expect(stored.remotePath() == file.remotePath)
            #expect(observer.changedItems.contains { $0.itemIdentifier.rawValue == file.identifier })
        }
    }

    @Test(arguments: [false, true])
    func pendingBatchKeepsAFileUploadedAfterTheDirectoryRequest(listsPreviousOccupant: Bool) throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let folder = add("Folder", id: "folder", to: root, directory: true)
        let healthy = add("Healthy", id: "healthy", to: root, directory: true)
        recordVisit(folder, in: manager)
        recordVisit(healthy, in: manager)

        let original = add("pending.txt", id: "pending", to: folder).toItemMetadata(account: account)
        var pending = original
        pending.status = Status.uploadError.rawValue
        pending.uploaded = false
        manager.addItemMetadata(pending)

        let readStarted = Date()
        let uploaded = add("new.txt", id: "uploaded", to: folder).toItemMetadata(account: account)
        manager.addItemMetadata(uploaded)
        var staleChildren = [original]
        if listsPreviousOccupant {
            let previous = add("new.txt", id: "previous", to: folder).toItemMetadata(account: account)
            staleChildren.append(previous)
        }
        let unrelated = add("unrelated.txt", id: "unrelated", to: healthy).toItemMetadata(account: account)
        let listings = [
            WorkingSetPendingListing(
                serverUrl: folder.remotePath,
                metadatas: [folder.toItemMetadata(account: account)] + staleChildren,
                readStartedAt: readStarted
            ),
            WorkingSetPendingListing(
                serverUrl: healthy.remotePath,
                metadatas: [healthy.toItemMetadata(account: account), unrelated],
                readStartedAt: Date()
            )
        ]

        let result = try manager.saveWorkingSetListings(
            listings,
            confirmedMissingUploadIds: [],
            missingDirectoryPaths: [],
            fileReplacements: [:],
            confirmedMounts: [:],
            isCancelled: { false }
        )

        #expect(result.blockedPaths == [folder.remotePath])
        #expect(result.changes.compactMap { $0 }.flatMap(\.deleted).isEmpty)
        #expect(manager.itemMetadata(ocId: uploaded.ocId)?.deleted == false)
        #expect(manager.itemMetadata(ocId: "previous") == nil)
        #expect(manager.itemMetadata(ocId: unrelated.ocId)?.deleted == false)
    }

    enum CachedSiblingAliasChildren: CaseIterable {
        case empty
        case shared
        case onlyInAlternate
        case renamedInAlternate
    }

    @Test(arguments: CachedSiblingAliasChildren.allCases)
    func workingSetKeepsHealthyUpdatesWhenItReadsBothSiblingAliases(children: CachedSiblingAliasChildren) async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let canonical = add("canonical", id: "shared-directory", to: root, directory: true)
        let alternate = add("alternate", id: canonical.identifier, to: root, directory: true)
        let healthy = add("healthy.txt", id: "healthy", to: root)
        let pendingEdit = add("pending.txt", id: "pending", to: root)
        recordVisit(root, in: manager)
        recordVisit(canonical, in: manager)
        let pendingMetadata = pendingEdit.toItemMetadata(account: account)
        manager.addItemMetadata(pendingMetadata)
        let pending = try #require(manager.setStatusForItemMetadata(pendingMetadata, status: .uploading))
        let child = add("child.txt", id: "shared-child", to: canonical)
        if children != .empty {
            var stored = child.toItemMetadata(account: account)
            stored.downloaded = true
            manager.addItemMetadata(stored)
            let alternateName = children == .renamedInAlternate ? "renamed-child.txt" : child.name
            _ = add(alternateName, id: child.identifier, to: alternate)
        }
        if children == .empty || children == .onlyInAlternate {
            canonical.children.removeAll()
        }

        let remote = MockRemoteInterface(account: account, rootItem: root)
        let observer = try changeObserver(manager: manager, remote: remote)
        try await observer.enumerateChanges()

        #expect(observer.deletedItemIdentifiers.isEmpty)
        #expect(manager.itemMetadata(ocId: canonical.identifier)?.remotePath() == canonical.remotePath)
        #expect(manager.itemMetadata(ocId: pending.ocId)?.session == pending.session)
        if children == .empty || children == .shared {
            #expect(manager.itemMetadata(ocId: healthy.identifier)?.remotePath() == healthy.remotePath)
            #expect(observer.changedItems.contains { $0.itemIdentifier.rawValue == healthy.identifier })
        } else {
            #expect(manager.itemMetadata(ocId: child.identifier)?.remotePath() == child.remotePath)
            #expect(manager.itemMetadata(ocId: healthy.identifier) == nil)
        }
    }

    enum PendingRenameScan: CaseIterable {
        case vacantOldNames
        case reusedOldNames
        case missingUpload
    }

    @Test(arguments: PendingRenameScan.allCases)
    func pendingScanResumesSiblingRenameChecksAfterTheDeadline(scenario: PendingRenameScan) async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let first = add("first", id: "first-folder", to: root, directory: true)
        let second = add("second", id: "second-folder", to: root, directory: true)
        let pendingFile = add("pending.txt", id: "pending", to: root)
        let healthy = add("healthy.txt", id: "healthy", to: root)
        let remote = MockRemoteInterface(account: account, rootItem: root)
        recordVisit(root, in: manager)
        recordVisit(first, in: manager)
        recordVisit(second, in: manager)
        if scenario == .missingUpload {
            _ = rejectedUpload(pendingFile, in: manager)
            root.children.removeAll { $0.identifier == pendingFile.identifier }
        } else {
            let metadata = pendingFile.toItemMetadata(account: account)
            manager.addItemMetadata(metadata)
            _ = try #require(manager.setStatusForItemMetadata(metadata, status: .uploading))
        }

        let originalPaths = [first.remotePath, second.remotePath]
        let folders = [first, second]
        for folder in folders {
            let (_, _, error) = await remote.move(
                remotePathSource: folder.remotePath,
                remotePathDestination: root.remotePath + "/renamed-" + folder.name,
                account: account
            )
            try #require(error == .success)
        }
        let replacements = scenario == .reusedOldNames ? [
            add("first", id: "first-replacement", to: root),
            add("second", id: "second-replacement", to: root)
        ] : []
        remote.enumerateLatencyBySuffix = Dictionary(uniqueKeysWithValues: originalPaths.map { ($0, .seconds(2)) })
        let checkedPaths = OSAllocatedUnfairLock(initialState: [String]())
        remote.enumerateCallHandler = { path, depth, _, _, _, _, _, _ in
            guard depth == .target, originalPaths.contains(path) else { return }
            checkedPaths.withLock { $0.append(path) }
        }
        let enumerator = try workingSetEnumerator(
            manager: manager,
            remote: remote,
            scanLimits: WorkingSetScanLimits(listingBudget: .seconds(1), resumeDelay: .zero, concurrentListings: 1)
        )

        let initial = await enumerator.scanMaterialisedItemsForRemoteChanges()
        #expect(initial.stoppedAtDeadline)
        #expect(initial.deleted.isEmpty)
        #expect(initial.updated.contains { $0.ocId == healthy.identifier })
        let checked = checkedPaths.withLock { $0 }
        try #require(checked.count == 1)
        for (index, folder) in folders.enumerated() {
            let originalPath = originalPaths[index]
            let wasChecked = checked.contains(originalPath)
            let saved = try #require(manager.itemMetadata(ocId: folder.identifier))
            #expect(!saved.deleted)
            #expect(saved.remotePath() == (wasChecked ? folder.remotePath : originalPath))
            if scenario == .reusedOldNames {
                #expect((manager.itemMetadata(ocId: replacements[index].identifier) != nil) == wasChecked)
            }
        }

        let resumed = await enumerator.scanMaterialisedItemsForRemoteChanges()
        #expect(resumed.deleted.isEmpty)
        #expect(Set(checkedPaths.withLock { $0 }) == Set(originalPaths))
        #expect(checkedPaths.withLock { $0.count } == originalPaths.count)
        for folder in folders {
            let saved = try #require(manager.itemMetadata(ocId: folder.identifier))
            #expect(!saved.deleted)
            #expect(saved.remotePath() == folder.remotePath)
        }
        for replacement in replacements {
            #expect(manager.itemMetadata(ocId: replacement.identifier)?.remotePath() == replacement.remotePath)
        }
        if scenario == .missingUpload {
            #expect(manager.itemMetadata(ocId: pendingFile.identifier)?.status == Status.uploadAwaitingReconciliation.rawValue)
        }
    }

    @Test func slowPersistentMountDoesNotStarveLaterRenameChecks() async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let source = add("a-source", id: "source", to: root, directory: true)
        let mounted = add("canonical", id: "mounted", to: source, directory: true)
        _ = add("alias", id: mounted.identifier, to: root, directory: true)
        let moved = add("z-old", id: "moved", to: root, directory: true)
        let pending = add("pending.txt", id: "pending", to: root)
        recordVisit(root, in: manager)
        recordVisit(source, in: manager)
        recordVisit(mounted, in: manager)
        recordVisit(moved, in: manager)
        let pendingMetadata = pending.toItemMetadata(account: account)
        manager.addItemMetadata(pendingMetadata)
        _ = try #require(manager.setStatusForItemMetadata(pendingMetadata, status: .uploading))

        let remote = MockRemoteInterface(account: account, rootItem: root)
        let oldPath = moved.remotePath
        let (_, _, error) = await remote.move(
            remotePathSource: oldPath,
            remotePathDestination: root.remotePath + "/renamed",
            account: account
        )
        try #require(error == .success)
        remote.enumerateLatencyBySuffix = [mounted.remotePath: .seconds(2), oldPath: .seconds(2)]
        let checkedPaths = OSAllocatedUnfairLock(initialState: [String]())
        remote.enumerateCallHandler = { path, depth, _, _, _, _, _, _ in
            guard depth == .target, path == mounted.remotePath || path == oldPath else { return }
            checkedPaths.withLock { $0.append(path) }
        }
        let enumerator = try workingSetEnumerator(
            manager: manager,
            remote: remote,
            scanLimits: WorkingSetScanLimits(listingBudget: .seconds(1), resumeDelay: .zero, concurrentListings: 1)
        )

        let initial = await enumerator.scanMaterialisedItemsForRemoteChanges()
        #expect(initial.stoppedAtDeadline)
        #expect(initial.deleted.isEmpty)
        #expect(checkedPaths.withLock { $0 } == [mounted.remotePath])
        #expect(manager.itemMetadata(ocId: moved.identifier)?.remotePath() == oldPath)

        let resumed = await enumerator.scanMaterialisedItemsForRemoteChanges()
        #expect(resumed.deleted.isEmpty)
        #expect(checkedPaths.withLock { $0 } == [mounted.remotePath, oldPath])
        #expect(manager.itemMetadata(ocId: mounted.identifier)?.remotePath() == mounted.remotePath)
        #expect(manager.itemMetadata(ocId: moved.identifier)?.remotePath() == moved.remotePath)
    }

    @Test(arguments: [false, true], [false, true])
    func unavailableSiblingMountDoesNotHideAnIndependentRename(reusesMountName: Bool, reusesRenameSource: Bool) async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let canonical = add("canonical", id: "mounted", to: root, directory: true)
        _ = add("alternate", id: canonical.identifier, to: root, directory: true)
        let child = add("child.txt", id: "mount-child", to: canonical)
        let moved = add("old", id: "moved", to: root, directory: true)
        let verifiedOldName = moved.name
        let pending = add("pending.txt", id: "pending", to: root)
        recordVisit(root, in: manager)
        recordVisit(canonical, in: manager)
        recordVisit(moved, in: manager)
        manager.addItemMetadata(child.toItemMetadata(account: account))
        let pendingMetadata = pending.toItemMetadata(account: account)
        manager.addItemMetadata(pendingMetadata)
        _ = try #require(manager.setStatusForItemMetadata(pendingMetadata, status: .uploading))

        let remote = MockRemoteInterface(account: account, rootItem: root)
        root.children.removeAll { $0.name == canonical.name }
        if reusesMountName {
            _ = add(canonical.name, id: "replacement", to: root)
        }
        remote.enumerateErrorBySuffix[canonical.remotePath] = NKError(statusCode: 503, fallbackDescription: "Mount unavailable")
        let (_, _, error) = await remote.move(
            remotePathSource: moved.remotePath,
            remotePathDestination: root.remotePath + "/renamed",
            account: account
        )
        try #require(error == .success)
        if reusesRenameSource {
            _ = add(verifiedOldName, id: "verified-replacement", to: root, directory: true)
        }
        let observer = try changeObserver(manager: manager, remote: remote)
        try await observer.enumerateChanges()

        #expect(observer.deletedItemIdentifiers.isEmpty)
        #expect(manager.itemMetadata(ocId: canonical.identifier)?.remotePath() == canonical.remotePath)
        #expect(manager.itemMetadata(ocId: child.identifier)?.deleted == false)
        #expect(manager.itemMetadata(ocId: "replacement") == nil)
        if reusesRenameSource {
            #expect(manager.itemMetadata(ocId: "verified-replacement")?.fileName == verifiedOldName)
        }
        #expect(manager.itemMetadata(ocId: moved.identifier)?.remotePath() == moved.remotePath)
        let reported = observer.changedItems.first { $0.itemIdentifier.rawValue == moved.identifier }
        #expect(reported?.filename == moved.name)
    }

    @Test(arguments: [false, true])
    func unresolvedSearchOnlyMountProtectsAnEditMovedIntoIt(replacesSource: Bool) async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let searchOnly = add("outside", id: "outside", to: root, directory: true)
        let canonical = add("canonical", id: "mounted", to: searchOnly, directory: true)
        _ = add("alternate", id: canonical.identifier, to: searchOnly, directory: true)
        let tracked = add("tracked", id: "tracked", to: root, directory: true)
        let moved = add("moved.txt", id: "moved", to: tracked)
        recordVisit(root, in: manager)
        recordVisit(tracked, in: manager)
        for folder in [searchOnly, canonical] {
            manager.addItemMetadata(folder.toItemMetadata(account: account))
        }
        let cached = rejectedUpload(moved, in: manager)

        let remote = MockRemoteInterface(account: account, rootItem: root)
        let (_, _, movedError) = await remote.move(
            remotePathSource: moved.remotePath,
            remotePathDestination: canonical.remotePath + "/" + moved.name,
            account: account
        )
        try #require(movedError == .success)
        searchOnly.children.removeAll { $0.name == canonical.name }
        remote.enumerateErrorBySuffix[canonical.remotePath] = NKError(statusCode: 503, fallbackDescription: "Mount unavailable")
        if replacesSource {
            _ = add(moved.name, id: "moved-replacement", to: tracked)
        }
        let recorder = EnumeratePathRecorder()
        recorder.record(on: remote)
        let observer = try changeObserver(manager: manager, remote: remote)
        try await observer.enumerateChanges()

        #expect(recorder.paths.contains(canonical.remotePath))
        #expect(observer.deletedItemIdentifiers.isEmpty)
        #expect(manager.itemMetadata(ocId: moved.identifier) == cached)
        #expect(manager.itemMetadata(ocId: "moved-replacement") == nil)
    }

    @Test(arguments: [false, true])
    func listingKeepsCanonicalMountConfirmedByAnExactRead(pendingBatch: Bool) async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let canonical = add("canonical", id: "shared-folder", to: root, directory: true)
        _ = add("alternate", id: canonical.identifier, to: root, directory: true)
        let pending = add("pending.txt", id: "pending", to: root)
        let child = add("child.txt", id: "child", to: canonical)
        let healthy = add("healthy.txt", id: "healthy", to: root)
        recordVisit(root, in: manager)
        recordVisit(canonical, in: manager)
        manager.addItemMetadata(child.toItemMetadata(account: account))
        let pendingMetadata = pending.toItemMetadata(account: account)
        if pendingBatch {
            manager.addItemMetadata(pendingMetadata)
            _ = try #require(manager.setStatusForItemMetadata(pendingMetadata, status: .uploading))
        }
        root.children.removeAll { $0.name == canonical.name }
        let remote = MockRemoteInterface(account: account, rootItem: root)
        remote.enumerateCallHandler = { path, depth, _, _, _, _, _, _ in
            if path == canonical.remotePath, depth == .target {
                root.children.append(canonical)
            }
        }
        if pendingBatch {
            let observer = try changeObserver(manager: manager, remote: remote)
            try await observer.enumerateChanges()
            #expect(observer.deletedItemIdentifiers.isEmpty)
            #expect(observer.changedItems.contains { $0.itemIdentifier.rawValue == healthy.identifier })
        } else {
            let read = await Enumerator.readServerUrl(
                root.remotePath,
                account: account,
                remoteInterface: remote,
                dbManager: manager,
                log: FileProviderLogMock()
            )
            #expect(read.error == nil)
            #expect(read.changes?.deleted.isEmpty == true)
            #expect(read.metadatas?.contains { $0.ocId == healthy.identifier } == true)
        }
        let stored = try #require(manager.itemMetadata(ocId: canonical.identifier))
        #expect(!stored.deleted)
        #expect(stored.remotePath() == canonical.remotePath)
        #expect(manager.itemMetadata(ocId: child.identifier)?.deleted == false)
    }

    enum VacantUploadSource: CaseIterable {
        case deleted
        case movedToUnvisitedFolder
        case unavailableDestinationSearch
    }

    @Test(arguments: VacantUploadSource.allCases)
    func vacantRejectedUploadSourceRequiresCompleteHierarchyProof(state: VacantUploadSource) async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let source = add("source", id: "source", to: root, directory: true)
        let file = add("pending.txt", id: "pending", to: source)
        recordVisit(root, in: manager)
        recordVisit(source, in: manager)
        let pending = rejectedUpload(file, in: manager)
        let remote = MockRemoteInterface(account: account, rootItem: root)
        if state != .deleted {
            let destination = add("unvisited", id: "unvisited", to: root, directory: true)
            if state == .movedToUnvisitedFolder {
                let (_, _, error) = await remote.move(
                    remotePathSource: file.remotePath,
                    remotePathDestination: destination.remotePath + "/" + file.name,
                    account: account
                )
                try #require(error == .success)
            } else {
                source.children.removeAll()
                remote.enumerateErrorBySuffix[destination.remotePath] = NKError(statusCode: 503, fallbackDescription: "Unavailable")
            }
        } else {
            source.children.removeAll()
        }

        let listingCounts = OSAllocatedUnfairLock(initialState: [String: Int]())
        remote.enumerateCallHandler = { path, depth, _, _, _, _, _, _ in
            guard depth == .targetAndDirectChildren else { return }
            listingCounts.withLock { $0[path, default: 0] += 1 }
        }
        defer { remote.enumerateCallHandler = nil }

        let observer = try changeObserver(manager: manager, remote: remote)
        try await observer.enumerateChanges()

        let rootPath = root.remotePath
        let sourcePath = source.remotePath
        #expect(listingCounts.withLock { $0[rootPath] } == 1)
        #expect(listingCounts.withLock { $0[sourcePath] } == 1)
        #expect(observer.deletedItemIdentifiers.isEmpty)
        let resolved = try #require(manager.itemMetadata(ocId: file.identifier))
        switch state {
            case .deleted:
                #expect(resolved.status == Status.uploadConflictCopy.rawValue)
                #expect(resolved.fileName == "pending (conflicted copy).txt")
            case .movedToUnvisitedFolder:
                #expect(!resolved.isPendingConflictCopy)
                #expect(resolved.remotePath() == file.remotePath)
            case .unavailableDestinationSearch:
                #expect(resolved.status == pending.status)
                #expect(resolved.remotePath() == pending.remotePath())
        }
    }

    enum MissingPendingFolder: CaseIterable {
        case removed
        case containsUnstartedConflictCopy
        case containsAcceptedConflictCopy
        case unavailableBranch
        case replacedByDirectory
        case replacedByFile
    }

    @Test(arguments: MissingPendingFolder.allCases, [false, true])
    func missingPendingUploadFolderDoesNotBlockVerifiedDeletions(state: MissingPendingFolder, nested: Bool) async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let survivor = nested ? add("survivor", id: "survivor", to: root, directory: true) : root
        let missingAncestor = add("missing", id: "missing", to: survivor, directory: true)
        let source = nested ? add("source", id: "source", to: missingAncestor, directory: true) : missingAncestor
        let pendingFile = add("pending.txt", id: "pending", to: source)
        let tracked = add("tracked", id: "tracked", to: root, directory: true)
        let removedFile = add("removed.txt", id: "removed", to: tracked)
        recordVisit(root, in: manager)
        recordVisit(survivor, in: manager)
        recordVisit(missingAncestor, in: manager)
        recordVisit(source, in: manager)
        recordVisit(tracked, in: manager)
        manager.addItemMetadata(removedFile.toItemMetadata(account: account))
        var pending = rejectedUpload(pendingFile, in: manager)
        let isReplacement = state == .replacedByDirectory || state == .replacedByFile
        if state == .containsUnstartedConflictCopy || state == .containsAcceptedConflictCopy {
            pending.fileName = "pending (conflicted copy).txt"
            pending.fileNameView = pending.fileName
            pending.name = pending.fileName
            pending.status = Status.uploadConflictCopy.rawValue
            if state == .containsAcceptedConflictCopy {
                pending.session = UploadRecovery.conflictCopyVerification(digest: "edit-digest", ocId: "accepted-copy").makeSessionIdentifier()
            }
            manager.addItemMetadata(pending)
        }
        if isReplacement {
            pending.status = Status.uploadError.rawValue
            manager.addItemMetadata(pending)
        }
        let remote = MockRemoteInterface(account: account, rootItem: root)
        survivor.children.removeAll { $0 === missingAncestor }
        tracked.children.removeAll()
        if isReplacement {
            _ = add(missingAncestor.name, id: "replacement", to: survivor, directory: state == .replacedByDirectory)
        }
        if state == .unavailableBranch {
            let unreadable = add("unavailable", id: "unavailable", to: root, directory: true)
            remote.enumerateErrorBySuffix[unreadable.remotePath] = NKError(statusCode: 503, fallbackDescription: "Unavailable")
        }

        let observer = try changeObserver(manager: manager, remote: remote)
        try await observer.enumerateChanges()
        #expect(observer.deletedItemIdentifiers.contains(.init(removedFile.identifier)))
        #expect(!observer.deletedItemIdentifiers.contains(.init(missingAncestor.identifier)))
        let initial = try #require(manager.itemMetadata(ocId: pending.ocId))
        #expect(!initial.deleted)
        if state == .unavailableBranch || state == .containsAcceptedConflictCopy {
            #expect(initial == pending)
            return
        }

        let recoveryObserver: MockChangeObserver
        if initial.serverUrl == pending.serverUrl {
            #expect(manager.itemMetadata(ocId: "replacement") == nil)
            recoveryObserver = try changeObserver(manager: manager, remote: remote)
            try await recoveryObserver.enumerateChanges(from: observer.finishes.last?.anchor)
        } else {
            recoveryObserver = observer
        }
        #expect(!recoveryObserver.deletedItemIdentifiers.contains(.init(missingAncestor.identifier)))
        #expect(manager.itemMetadata(ocId: "replacement") == nil)
        let recovered = try #require(manager.itemMetadata(ocId: pending.ocId))
        #expect(recovered.isPendingConflictCopy)
        #expect(recovered.serverUrl == survivor.remotePath)
        #expect(recovered.fileName == "pending (conflicted copy).txt")
        let reported = recoveryObserver.changedItems.first { $0.itemIdentifier == .init(pending.ocId) }
        let parent: NSFileProviderItemIdentifier = nested ? .init(survivor.identifier) : .rootContainer
        #expect(reported?.parentItemIdentifier == parent)

        let next = try changeObserver(manager: manager, remote: remote)
        try await next.enumerateChanges(from: recoveryObserver.finishes.last?.anchor)
        #expect(next.deletedItemIdentifiers.contains(.init(missingAncestor.identifier)))
        #expect(manager.itemMetadata(ocId: pending.ocId) == recovered)
        if isReplacement {
            #expect(next.changedItems.contains { $0.itemIdentifier == .init("replacement") })
        }
    }

    @Test func searchFindsPendingEditMovedOutOfAMissingFolder() async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let source = add("source", id: "source", to: root, directory: true)
        let pendingFile = add("pending.txt", id: "pending", to: source)
        let destination = add("unvisited", id: "unvisited", to: root, directory: true)
        recordVisit(root, in: manager)
        recordVisit(source, in: manager)
        let pending = rejectedUpload(pendingFile, in: manager)
        let remote = MockRemoteInterface(account: account, rootItem: root)
        let (_, _, error) = await remote.move(
            remotePathSource: pending.remotePath(),
            remotePathDestination: destination.remotePath + "/" + pendingFile.name,
            account: account
        )
        try #require(error == .success)
        root.children.removeAll { $0 === source }

        let observer = try changeObserver(manager: manager, remote: remote)
        try await observer.enumerateChanges()

        let stored = try #require(manager.itemMetadata(ocId: pending.ocId))
        #expect(stored.remotePath() == pendingFile.remotePath)
        #expect(!stored.isPendingConflictCopy)
        #expect(!stored.deleted)
        #expect(observer.changedItems.contains { $0.itemIdentifier == .init(pending.ocId) })
    }

    @Test(arguments: [true, false])
    func collisionProofCoversTheCanonicalFolderOfAFilteredMount(movesDuringSearch: Bool) async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let source = add("source", id: "source", to: root, directory: true)
        let file = add("pending.txt", id: "pending", to: source)
        let canonical = add("canonical", id: "canonical", to: root, directory: true)
        let alternate = add("alternate", id: "alternate", to: root, directory: true)
        let nested = add("nested", id: "nested", to: alternate, directory: true)
        let alias = add("share", id: "share", to: nested, directory: true)
        let canonicalPath = canonical.remotePath + "/" + alias.name
        recordVisit(root, in: manager)
        recordVisit(source, in: manager)
        manager.addItemMetadata(canonical.toItemMetadata(account: account))
        var cachedMount = alias.toItemMetadata(account: account)
        cachedMount.serverUrl = canonical.remotePath
        manager.addItemMetadata(cachedMount)
        let pending = rejectedUpload(file, in: manager)

        let remote = MockRemoteInterface(account: account, rootItem: root)
        if movesDuringSearch {
            let (_, _, error) = await remote.move(
                remotePathSource: file.remotePath,
                remotePathDestination: alias.remotePath + "/" + file.name,
                account: account
            )
            try #require(error == .success)
        } else {
            _ = add(alias.name, id: alias.identifier, to: canonical, directory: true)
            source.children.removeAll()
        }
        let replacement = add(file.name, id: "replacement", to: source)
        remote.enumerateCallHandler = { path, depth, _, _, _, _, _, _ in
            guard movesDuringSearch, path == canonicalPath, depth == .target, alias.parent === nested else { return }
            nested.children.removeAll { $0 === alias }
            alias.parent = canonical
            alias.remotePath = canonicalPath
            canonical.children.append(alias)
            file.remotePath = canonicalPath + "/" + file.name
        }
        defer { remote.enumerateCallHandler = nil }

        let observer = try changeObserver(manager: manager, remote: remote)
        try await observer.enumerateChanges()

        if movesDuringSearch {
            #expect(alias.parent === canonical)
            let stored = try #require(manager.itemMetadata(ocId: file.identifier))
            #expect(stored.remotePath() == pending.remotePath())
            #expect(stored.status == pending.status)
            #expect(manager.itemMetadata(ocId: replacement.identifier) == nil)
            await MainActor.run {}
            remote.enumerateCallHandler = nil

            let retry = try changeObserver(manager: manager, remote: remote)
            try await retry.enumerateChanges(from: observer.finishes.last?.anchor)
            let moved = try #require(manager.itemMetadata(ocId: file.identifier))
            #expect(moved.remotePath() == file.remotePath)
            #expect(!moved.isPendingConflictCopy)
            #expect(manager.itemMetadata(ocId: replacement.identifier)?.remotePath() == pending.remotePath())
        } else {
            #expect(manager.itemMetadata(ocId: file.identifier)?.status == Status.uploadConflictCopy.rawValue)
            #expect(manager.itemMetadata(ocId: replacement.identifier)?.remotePath() == pending.remotePath())
        }
    }

    private func rejectedUpload(_ file: MockRemoteItem, in manager: FilesDatabaseManager) -> SendableItemMetadata {
        var pending = file.toItemMetadata(account: account)
        pending.uploaded = false
        pending.status = Status.uploadAwaitingReconciliation.rawValue
        manager.addItemMetadata(pending)
        return pending
    }

    private func workingSetEnumerator(
        manager: FilesDatabaseManager,
        remote: MockRemoteInterface,
        scanLimits: WorkingSetScanLimits = .default
    ) throws -> Enumerator {
        try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            scanLimits: scanLimits,
            log: FileProviderLogMock()
        )
    }

    private func changeObserver(manager: FilesDatabaseManager, remote: MockRemoteInterface) throws -> MockChangeObserver {
        MockChangeObserver(enumerator: try workingSetEnumerator(manager: manager, remote: remote))
    }

    @Test func slowUnavailableUploadSourceDoesNotStarveASeparateMove() async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let slowSource = add("a-slow", id: "slow-source", to: root, directory: true)
        let fastSource = add("z-fast", id: "fast-source", to: root, directory: true)
        let slowDestination = add("slow-destination", id: "slow-destination", to: root, directory: true)
        let fastDestination = add("fast-destination", id: "fast-destination", to: root, directory: true)
        let slowFile = add("slow.txt", id: "a-slow", to: slowSource)
        let fastFile = add("fast.txt", id: "z-fast", to: fastSource)
        let remote = MockRemoteInterface(account: account, rootItem: root)
        for folder in [root, slowSource, fastSource, slowDestination, fastDestination] {
            recordVisit(folder, in: manager)
        }
        let oldSlowPath = slowFile.remotePath
        let moves = [(slowFile, slowDestination), (fastFile, fastDestination)]
        for (file, destination) in moves {
            var metadata = file.toItemMetadata(account: account)
            metadata.status = Status.uploadError.rawValue
            metadata.uploaded = false
            manager.addItemMetadata(metadata)
            let (_, _, error) = await remote.move(
                remotePathSource: file.remotePath,
                remotePathDestination: destination.remotePath + "/" + file.name,
                account: account
            )
            try #require(error == .success)
        }
        root.children.removeAll { $0 === slowSource || $0 === fastSource }
        remote.enumerateErrorBySuffix[slowSource.remotePath] = NKError(statusCode: 503, fallbackDescription: "Unavailable")
        remote.enumerateLatencyBySuffix[slowSource.remotePath] = .seconds(2)
        let checkedPaths = OSAllocatedUnfairLock(initialState: [String]())
        remote.enumerateCallHandler = { path, depth, _, _, _, _, _, _ in
            guard depth == .target, path == slowSource.remotePath || path == fastSource.remotePath else { return }
            checkedPaths.withLock { $0.append(path) }
        }
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            scanLimits: WorkingSetScanLimits(listingBudget: .seconds(1), resumeDelay: .zero, concurrentListings: 1),
            log: FileProviderLogMock()
        )

        let initial = await enumerator.scanMaterialisedItemsForRemoteChanges()
        #expect(initial.stoppedAtDeadline)
        #expect(checkedPaths.withLock { $0 } == [slowSource.remotePath])
        #expect(initial.deleted.isEmpty)

        let next = await enumerator.scanMaterialisedItemsForRemoteChanges()
        #expect(next.deleted.isEmpty)
        #expect(checkedPaths.withLock { $0 }.contains(fastSource.remotePath))
        #expect(manager.itemMetadata(ocId: fastFile.identifier)?.remotePath() == fastFile.remotePath)
        #expect(manager.itemMetadata(ocId: slowFile.identifier)?.remotePath() == oldSlowPath)
    }

    @Test func resumesIdentitySearchBeforeTheSlowSourceConsumesTheNextBudget() async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let source = add("source", id: "source", to: root, directory: true)
        let file = add("pending.txt", id: "pending", to: source)
        let outside = add("outside", id: "outside", to: root, directory: true)
        let destination = add("nested", id: "nested", to: outside, directory: true)
        recordVisit(root, in: manager)
        recordVisit(source, in: manager)
        let pending = rejectedUpload(file, in: manager)
        let remote = MockRemoteInterface(account: account, rootItem: root)
        let (_, _, error) = await remote.move(
            remotePathSource: file.remotePath,
            remotePathDestination: destination.remotePath + "/" + file.name,
            account: account
        )
        try #require(error == .success)
        _ = add(file.name, id: "replacement", to: source)
        remote.enumerateLatencyBySuffix = [source.remotePath: .seconds(2)]

        let enumerator = try workingSetEnumerator(
            manager: manager,
            remote: remote,
            scanLimits: WorkingSetScanLimits(listingBudget: .seconds(1), resumeDelay: .zero, concurrentListings: 1)
        )
        let first = await enumerator.scanMaterialisedItemsForRemoteChanges()
        #expect(first.stoppedAtDeadline)
        #expect(manager.itemMetadata(ocId: file.identifier)?.remotePath() == pending.remotePath())

        let next = await enumerator.scanMaterialisedItemsForRemoteChanges()
        #expect(next.deleted.isEmpty)
        #expect(manager.itemMetadata(ocId: file.identifier)?.remotePath() == file.remotePath)
        #expect(next.updated.contains { $0.ocId == file.identifier })
    }

    @Test func negativeSearchCoverageRequiresByteMatchingDirectoryETags() async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let source = add("source", id: "source", to: root, directory: true)
        let file = add("pending.txt", id: "pending", to: source)
        let candidate = add("candidate", id: "candidate", to: root, directory: true)
        let tail = add("zzz-tail", id: "tail", to: root, directory: true)
        _ = add("nested", id: "nested", to: tail, directory: true)
        recordVisit(root, in: manager)
        recordVisit(source, in: manager)
        let pending = rejectedUpload(file, in: manager)
        source.children.removeAll()

        let parentETag = "caf\u{00E9}"
        let targetETag = "cafe\u{0301}"
        candidate.versionIdentifier = parentETag
        let targetReads = OSAllocatedUnfairLock(initialState: 0)
        let remote = MockRemoteInterface(account: account, rootItem: root)
        remote.enumerateLatencyBySuffix = [tail.remotePath: .seconds(2)]
        remote.enumerateCallHandler = { path, depth, _, _, _, _, _, _ in
            guard path == candidate.remotePath, depth == .targetAndDirectChildren else { return }
            // The parent's listing still carries its old tag when the target has changed.
            candidate.versionIdentifier = targetETag
            targetReads.withLock { $0 += 1 }
        }
        let enumerator = try workingSetEnumerator(
            manager: manager,
            remote: remote,
            scanLimits: WorkingSetScanLimits(listingBudget: .seconds(1), resumeDelay: .zero, concurrentListings: 1)
        )

        let first = await enumerator.scanMaterialisedItemsForRemoteChanges()
        #expect(first.stoppedAtDeadline)
        #expect(targetReads.withLock { $0 } == 1)
        #expect(manager.itemMetadata(ocId: file.identifier)?.remotePath() == pending.remotePath())

        candidate.versionIdentifier = parentETag
        remote.enumerateLatencyBySuffix = [:]
        file.parent = candidate
        file.remotePath = candidate.remotePath + "/" + file.name
        candidate.children.append(file)

        let resumed = await enumerator.scanMaterialisedItemsForRemoteChanges()
        #expect(targetReads.withLock { $0 } == 2)
        #expect(resumed.deleted.isEmpty)
        let stored = try #require(manager.itemMetadata(ocId: file.identifier))
        #expect(stored.remotePath() == file.remotePath)
        #expect(!stored.isPendingConflictCopy)
        #expect(resumed.updated.contains { $0.ocId == file.identifier })
    }

    @Test func budgetCutDoesNotTurnAnUnlocatedUploadIntoAConflictCopy() async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let root = MockRemoteItem.rootItem(account: account)
        let folder = add("source", id: "source", to: root, directory: true)
        let original = add("pending.txt", id: "pending", to: folder)
        let remote = MockRemoteInterface(account: account, rootItem: root)
        recordVisit(root, in: manager)
        recordVisit(folder, in: manager)
        var pending = original.toItemMetadata(account: account)
        pending.uploaded = false
        pending.status = Status.uploadAwaitingReconciliation.rawValue
        manager.addItemMetadata(pending)
        folder.children.removeAll()
        _ = add("unvisited", id: "unvisited", to: root, directory: true)
        let replacement = add(original.name, id: "replacement", to: folder)

        let enumerator = try workingSetEnumerator(
            manager: manager,
            remote: remote,
            scanLimits: WorkingSetScanLimits(listingBudget: .zero, resumeDelay: .zero, concurrentListings: 1)
        )
        let scan = await enumerator.scanMaterialisedItemsForRemoteChanges()
        let stored = try #require(manager.itemMetadata(ocId: original.identifier))
        #expect(scan.stoppedAtDeadline)
        #expect(stored.status == Status.uploadAwaitingReconciliation.rawValue)
        #expect(stored.remotePath() == pending.remotePath())
        #expect(manager.itemMetadata(ocId: replacement.identifier) == nil)
        #expect(scan.deleted.isEmpty)
    }
}
