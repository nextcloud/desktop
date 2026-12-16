//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
@testable import NextcloudKit
import os
import Testing
import TestInterface

@Suite("Finder listing safety")
struct FinderListingSafetyTests {
    private let account: Account
    private let root: MockRemoteItem
    private let manager: FilesDatabaseManager
    private let remote: MockRemoteInterface

    init() {
        let account = Account(user: UUID().uuidString, id: "user", serverUrl: "https://mock.nc.com", password: "password")
        let root = MockRemoteItem.rootItem(account: account)
        self.account = account
        self.root = root
        manager = DatabaseTestSuites.makeManager(account: account)
        remote = MockRemoteInterface(account: account, rootItem: root)
    }

    private func makeEnumerator(
        for identifier: NSFileProviderItemIdentifier,
        pageSize: Int = 2,
        changeNotificationInterface: ChangeNotificationInterface? = nil
    ) throws -> Enumerator {
        try Enumerator(
            enumeratedItemIdentifier: identifier,
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            pageSize: pageSize,
            changeNotificationInterface: changeNotificationInterface,
            log: FileProviderLogMock()
        )
    }

    private func add(_ id: String, _ name: String, to parent: MockRemoteItem, directory: Bool = false) -> MockRemoteItem {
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

    private func enableCachedPages(_ remote: MockRemoteInterface) {
        remote.capabilities = remote.capabilities.replacingOccurrences(of: "\"major\": 28", with: "\"major\": 33")
        remote.pagination = true
    }

    @Test(arguments: [false, true])
    func aListingIncludesEveryLocalConflictCopyExactlyOnce(paged: Bool) async throws {
        let folder = add("folder", "folder", to: root, directory: true)
        let file = add("file", "document.txt", to: folder)
        let unrelated = add("unrelated", "other.txt", to: folder)
        manager.addItemMetadata(folder.toItemMetadata(account: account))
        let copies = (0 ..< 5).map { index in
            var copy = file.toItemMetadata(account: account)
            copy.ocId = "pending-copy-\(index)"
            copy.fileName = "document (conflicted copy \(index)).txt"
            copy.fileNameView = copy.fileName
            copy.uploaded = false
            copy.downloaded = true
            copy.status = Status.uploadConflictCopy.rawValue
            manager.addItemMetadata(copy)
            return copy
        }
        let hiddenOccupant = if paged {
            try add("remote-occupant", #require(copies.first).fileName, to: folder)
        } else {
            nil as MockRemoteItem?
        }
        if paged {
            enableCachedPages(remote)
        }
        let pageSize = 2
        let enumerator = try makeEnumerator(
            for: .init(folder.identifier),
            pageSize: pageSize
        )

        var identifierPages: [[String]] = []
        var cursor: NSFileProviderPage? = NSFileProviderPage.initialPageSortedByName as NSFileProviderPage
        for _ in 0 ..< 10 {
            guard let page = cursor else { break }
            let observer = MockEnumerationObserver(enumerator: enumerator)
            try await observer.enumerateItemsPage(page: page)
            identifierPages.append(observer.items.map(\.itemIdentifier.rawValue))
            cursor = observer.page
        }
        #expect(cursor == nil)
        let identifiers = identifierPages.flatMap(\.self)
        let expected = copies.map(\.ocId) + [file.identifier, unrelated.identifier]
        #expect(identifiers.sorted() == expected.sorted())
        #expect(copies.allSatisfy { manager.itemMetadata(ocId: $0.ocId)?.deleted == false })
        if let hiddenOccupant {
            #expect(manager.itemMetadata(ocId: hiddenOccupant.identifier) == nil)
            #expect(identifierPages.allSatisfy { $0.count <= pageSize })
        }
    }

    @Test func anUnpagedListingReportsTheConflictCopyBeforeTheReplacementOfARefreshedRejectedEdit() async throws {
        let folder = add("folder", "folder", to: root, directory: true)
        let original = add("original", "document.txt", to: folder)
        manager.addItemMetadata(folder.toItemMetadata(account: account))
        var pending = original.toItemMetadata(account: account)
        pending.status = Status.uploadAwaitingReconciliation.rawValue
        pending.downloaded = true
        pending.uploaded = false
        manager.addItemMetadata(pending)
        try #require(manager.markReported([pending]))

        let refreshed = await Enumerator.readServerUrl(
            folder.remotePath,
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            log: FileProviderLogMock()
        )
        try #require(refreshed.error == nil)
        let rejected = try #require(manager.itemMetadata(ocId: original.identifier))
        try #require(rejected.status == Status.uploadError.rawValue)
        try #require(rejected.uploaded)

        folder.removeChild(original)
        let replacement = add("replacement", original.name, to: folder)
        let enumerator = try makeEnumerator(for: .init(folder.identifier))
        let observer = MockEnumerationObserver(enumerator: enumerator)
        try await observer.enumerateItems()

        #expect(observer.page == nil)
        #expect(observer.items.map(\.itemIdentifier.rawValue) == [original.identifier, replacement.identifier])
        #expect(observer.items.map(\.filename) == ["document (conflicted copy).txt", replacement.name])
    }

    @Test func aLocalConflictCopyPageExpiresAfterItsFolderMoves() async throws {
        let folder = add("folder", "folder", to: root, directory: true)
        let file = add("file", "document.txt", to: folder)
        manager.addItemMetadata(folder.toItemMetadata(account: account))
        var copy = file.toItemMetadata(account: account)
        copy.ocId = "pending-copy"
        copy.fileName = "document (conflicted copy).txt"
        copy.fileNameView = copy.fileName
        copy.uploaded = false
        copy.status = Status.uploadConflictCopy.rawValue
        manager.addItemMetadata(copy)
        var secondCopy = copy
        secondCopy.ocId = "second-pending-copy"
        secondCopy.fileName = "document (conflicted copy 2).txt"
        secondCopy.fileNameView = secondCopy.fileName
        manager.addItemMetadata(secondCopy)
        enableCachedPages(remote)
        let enumerator = try makeEnumerator(for: .init(folder.identifier), pageSize: 1)
        let first = MockEnumerationObserver(enumerator: enumerator)
        try await first.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
        let localPage = try #require(first.page)
        #expect(try JSONDecoder().decode(EnumeratorPageResponse.self, from: localPage.rawValue).conflictCopiesAfter != nil)

        let oldPath = folder.remotePath
        let newName = "moved-folder"
        let newPath = account.davFilesUrl + "/" + newName
        let (_, _, error) = await remote.move(remotePathSource: oldPath, remotePathDestination: newPath, account: account)
        #expect(error == .success)
        _ = try await manager.reconcileCompletedMove(
            ocId: folder.identifier,
            sourcePath: oldPath,
            newServerUrl: account.davFilesUrl,
            newFileName: newName,
            isCancelled: { false }
        )
        for continuationEnumerator in try [enumerator, makeEnumerator(for: .init(folder.identifier))] {
            let observer = MockEnumerationObserver(enumerator: continuationEnumerator)
            await #expect(throws: NSFileProviderError(.pageExpired)) {
                try await observer.enumerateItemsPage(page: localPage)
            }
            #expect(observer.items.isEmpty)
        }
    }

    @Test func aConflictCopyCreatedBetweenDAVPagesRequiresAFreshListing() async throws {
        let folder = add("folder", "folder", to: root, directory: true)
        let file = add("file", "first.txt", to: folder)
        _ = add("later", "second.txt", to: folder)
        manager.addItemMetadata(folder.toItemMetadata(account: account))
        enableCachedPages(remote)
        let enumerator = try makeEnumerator(for: .init(folder.identifier))
        let first = MockEnumerationObserver(enumerator: enumerator)
        try await first.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
        #expect(first.items.map(\.itemIdentifier.rawValue) == [file.identifier])
        let page = try #require(first.page)

        var copy = try #require(manager.itemMetadata(ocId: file.identifier))
        file.identifier = "replacement"
        copy.fileName = "first (conflicted copy).txt"
        copy.fileNameView = copy.fileName
        copy.uploaded = false
        copy.status = Status.uploadConflictCopy.rawValue
        copy.syncTime = Date()
        manager.addItemMetadata(copy)

        let next = MockEnumerationObserver(enumerator: enumerator)
        await #expect(throws: NSFileProviderError(.pageExpired)) { try await next.enumerateItemsPage(page: page) }
        #expect(next.items.isEmpty)
        let retried = MockEnumerationObserver(enumerator: enumerator)
        try await retried.enumerateItems()
        #expect(retried.items.filter { $0.itemIdentifier.rawValue == copy.ocId }.count == 1)
        #expect(retried.items.contains { $0.itemIdentifier.rawValue == file.identifier })
    }

    @Test(arguments: [false, true])
    func siblingMountsKeepOneIdentityAndReportTheOtherChildren(paged: Bool) async throws {
        let first = add("shared", "Mount A", to: root, directory: true)
        _ = add("shared", "Mount B", to: root, directory: true)
        let unrelated = add("unrelated", "note.txt", to: root)
        if paged {
            enableCachedPages(remote)
        }
        let enumerator = try makeEnumerator(for: .rootContainer)

        for _ in 0 ..< 2 {
            let observer = MockEnumerationObserver(enumerator: enumerator)
            try await observer.enumerateItems()
            #expect(observer.observedPages.count == (paged ? 2 : 1))
            #expect(observer.items.map(\.itemIdentifier.rawValue) == [first.identifier, unrelated.identifier])
            #expect(observer.items.first?.filename == first.name)
            #expect(manager.itemMetadata(ocId: first.identifier)?.remotePath() == first.remotePath)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func siblingMountsPreferThePathWithCachedDescendants(paged: Bool, firstMountStored: Bool) async throws {
        let first = add("shared", "Mount A", to: root, directory: true)
        let (mount, child) = addMountWithCachedChild()
        if firstMountStored {
            manager.addItemMetadata(first.toItemMetadata(account: account))
        }
        if paged {
            enableCachedPages(remote)
        }
        let pageSize = root.children.count + 1
        let enumerator = try makeEnumerator(for: .rootContainer, pageSize: pageSize)
        let observer = MockEnumerationObserver(enumerator: enumerator)

        try await observer.enumerateItems()

        #expect(observer.items.map(\.filename) == [mount.name])
        #expect(manager.itemMetadata(ocId: mount.identifier)?.remotePath() == mount.remotePath)
        #expect(manager.itemMetadata(ocId: child.identifier)?.serverUrl == mount.remotePath)
    }

    private func addMountWithCachedChild() -> (MockRemoteItem, MockRemoteItem) {
        let mount = add("shared", "Mount B", to: root, directory: true)
        let child = add("child", "cached.txt", to: mount)
        manager.addItemMetadata(child.toItemMetadata(account: account))
        return (mount, child)
    }

    @Test(arguments: [false, true])
    func aCachedChildKeepsItsParentWhenTheSecondMountArrivesOnALaterPage(firstMountStored: Bool) async throws {
        let first = add("shared", "Mount A", to: root, directory: true)
        let (mount, child) = addMountWithCachedChild()
        if firstMountStored {
            manager.addItemMetadata(first.toItemMetadata(account: account))
        }
        enableCachedPages(remote)
        let enumerator = try makeEnumerator(for: .rootContainer)
        let observer = MockEnumerationObserver(enumerator: enumerator)

        try await observer.enumerateItems()

        #expect(observer.observedPages.count == 2)
        #expect(observer.items.map(\.filename) == [mount.name])
        let cached = try #require(manager.itemMetadata(ocId: child.identifier))
        #expect(manager.parentDirectoryMetadataForItem(cached)?.ocId == mount.identifier)

        let listing = await Enumerator.readServerUrl(
            root.remotePath,
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            log: FileProviderLogMock()
        )
        #expect(listing.error == nil)
    }

    @Test func aFailedLaterMountProbeLeavesTheFirstPageRetryable() async throws {
        let first = add("shared", "Mount A", to: root, directory: true)
        let unrelated = add("unrelated", "note.txt", to: root)
        let (mount, _) = addMountWithCachedChild()
        enableCachedPages(remote)
        remote.enumerateErrorBySuffix[mount.remotePath] = NKError(statusCode: 503, fallbackDescription: "Unavailable")
        let pageSize = root.children.count
        let enumerator = try makeEnumerator(for: .rootContainer, pageSize: pageSize)
        let failed = MockEnumerationObserver(enumerator: enumerator)

        await #expect(throws: NSFileProviderError(.cannotSynchronize)) { try await failed.enumerateItems() }
        #expect(failed.items.isEmpty)
        #expect(manager.itemMetadata(ocId: first.identifier) == nil)
        #expect(manager.itemMetadata(ocId: unrelated.identifier) == nil)

        remote.enumerateErrorBySuffix = [:]
        let retried = MockEnumerationObserver(enumerator: enumerator)
        try await retried.enumerateItems()
        #expect(retried.items.map(\.filename).sorted() == [mount.name, unrelated.name].sorted())
    }

    @Test func aMissingLaterMountDoesNotFinishTheListingWithoutEitherName() async throws {
        let first = add("shared", "Mount A", to: root, directory: true)
        let (mount, _) = addMountWithCachedChild()
        enableCachedPages(remote)
        let enumerator = try makeEnumerator(for: .rootContainer)
        let observer = MockEnumerationObserver(enumerator: enumerator)
        try await observer.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
        let continuation = try #require(observer.page)
        #expect(observer.items.isEmpty)
        #expect(manager.itemMetadata(ocId: first.identifier) == nil)

        root.removeChild(mount)
        let replacement = add("other", "other.txt", to: root)
        await #expect(throws: NSFileProviderError(.cannotSynchronize)) {
            try await observer.enumerateItemsPage(page: continuation)
        }
        #expect(manager.itemMetadata(ocId: replacement.identifier) == nil)

        let retried = MockEnumerationObserver(enumerator: enumerator)
        try await retried.enumerateItems()
        #expect(retried.items.map(\.filename) == [first.name, replacement.name])
    }

    @Test func aLaterMountCannotMoveChildrenCachedUnderTheFirstNameBetweenPages() async throws {
        let first = add("shared", "Mount A", to: root, directory: true)
        let (mount, child) = addMountWithCachedChild()
        manager.addItemMetadata(first.toItemMetadata(account: account))
        enableCachedPages(remote)
        let enumerator = try makeEnumerator(for: .rootContainer)
        let observer = MockEnumerationObserver(enumerator: enumerator)
        try await observer.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
        let continuation = try #require(observer.page)

        let newChild = add("other", "other.txt", to: first)
        manager.addItemMetadata(newChild.toItemMetadata(account: account))
        await #expect(throws: NSFileProviderError(.cannotSynchronize)) {
            try await observer.enumerateItemsPage(page: continuation)
        }
        #expect(manager.itemMetadata(ocId: first.identifier)?.remotePath() == first.remotePath)
        #expect(manager.itemMetadata(ocId: newChild.identifier)?.serverUrl == first.remotePath)
        #expect(manager.itemMetadata(ocId: child.identifier)?.serverUrl == mount.remotePath)
    }

    @Test func aFailedAliasProbeDoesNotFinishAnIncompleteNativePage() async throws {
        let canonical = add("shared", "Mount A", to: root, directory: true)
        let alternate = add("shared", "Mount B", to: root, directory: true)
        let unrelated = add("unrelated", "note.txt", to: root)
        manager.addItemMetadata(canonical.toItemMetadata(account: account))
        let original = try #require(manager.itemMetadata(ocId: canonical.identifier))
        enableCachedPages(remote)
        remote.enumerateErrorBySuffix[alternate.remotePath] = NKError(statusCode: 503, fallbackDescription: "Unavailable")
        let pageSize = root.children.count + 1
        let enumerator = try makeEnumerator(for: .rootContainer, pageSize: pageSize)

        let failed = MockEnumerationObserver(enumerator: enumerator)
        await #expect(throws: NSFileProviderError(.cannotSynchronize)) { try await failed.enumerateItems() }
        #expect(failed.items.isEmpty)
        #expect(manager.itemMetadata(ocId: canonical.identifier) == original)
        #expect(manager.itemMetadata(ocId: unrelated.identifier) == nil)

        remote.enumerateErrorBySuffix = [:]
        let retried = MockEnumerationObserver(enumerator: enumerator)
        try await retried.enumerateItems()
        #expect(retried.items.map(\.itemIdentifier.rawValue) == [canonical.identifier, unrelated.identifier])
    }

    @Test func aDeferredFirstPageKeepsTheCachedContinuationFence() async throws {
        let folder = add("folder", "folder", to: root, directory: true)
        let replacement = add("replacement", "first.txt", to: folder)
        let laterChild = add("later", "second.txt", to: folder)
        laterChild.versionIdentifier = "old-server-version"
        manager.addItemMetadata(folder.toItemMetadata(account: account))
        var pending = replacement.toItemMetadata(account: account)
        pending.ocId = "pending"
        pending.status = Status.uploadError.rawValue
        pending.uploaded = false
        manager.addItemMetadata(pending)
        var omitted = laterChild.toItemMetadata(account: account)
        omitted.ocId = "omitted"
        omitted.fileName = "omitted.txt"
        omitted.fileNameView = "omitted.txt"
        omitted.syncTime = Date(timeIntervalSinceNow: -60)
        manager.addItemMetadata(omitted)

        enableCachedPages(remote)
        let signals = OSAllocatedUnfairLock(initialState: 0)
        let enumerator = try makeEnumerator(
            for: .init(folder.identifier),
            changeNotificationInterface: MockChangeNotificationInterface { signals.withLock { $0 += 1 } }
        )
        let first = MockEnumerationObserver(enumerator: enumerator)
        try await first.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
        #expect(first.items.map(\.itemIdentifier.rawValue) == [pending.ocId])
        #expect(signals.withLock { $0 } == 1)

        var newer = laterChild.toItemMetadata(account: account)
        newer.etag = "new-server-version"
        newer.syncTime = Date()
        manager.addItemMetadata(newer)
        let next = MockEnumerationObserver(enumerator: enumerator)
        try await next.enumerateItemsPage(page: #require(first.page))
        #expect(next.items.map(\.itemIdentifier.rawValue) == [newer.ocId])
        #expect(manager.itemMetadata(ocId: newer.ocId)?.etag == newer.etag)
        #expect(manager.itemMetadata(ocId: omitted.ocId)?.deleted == false)
    }

    @Test(arguments: [false, true], [false, true])
    func aFreshListingRevivesItsVerifiedFolder(paged: Bool, deletedDuringRead: Bool) async throws {
        let folder = add("folder", "folder", to: root, directory: true)
        let child = add("child", "document.txt", to: folder)
        manager.addItemMetadata(folder.toItemMetadata(account: account))
        if paged {
            enableCachedPages(remote)
        }
        let enumerator = try makeEnumerator(for: .init(folder.identifier))
        if deletedDuringRead {
            remote.enumerateHandler = { [manager, identifier = folder.identifier] in
                _ = manager.deleteDirectoryAndSubdirectoriesMetadata(ocId: identifier, stampingSyncTime: Date())
            }
        } else {
            #expect(manager.deleteItemMetadata(ocId: folder.identifier))
        }

        let observer = MockEnumerationObserver(enumerator: enumerator)
        if deletedDuringRead {
            await #expect(throws: NSFileProviderError(.cannotSynchronize)) { try await observer.enumerateItems() }
            #expect(observer.items.isEmpty)
            #expect(manager.itemMetadata(ocId: folder.identifier)?.deleted == true)
        } else {
            try await observer.enumerateItems()
            #expect(observer.items.map(\.itemIdentifier.rawValue) == [child.identifier])
            #expect(manager.itemMetadata(ocId: folder.identifier)?.deleted == false)
        }
    }

    @Test(arguments: [false, true])
    func continuationExpiresWhenItsParentMoves(reusesOldPath: Bool) async throws {
        let folder = add("folder", "folder", to: root, directory: true)
        for index in 0 ..< 3 {
            _ = add("child-\(index)", "child-\(index).txt", to: folder)
        }
        manager.addItemMetadata(folder.toItemMetadata(account: account))
        enableCachedPages(remote)
        let enumerator = try makeEnumerator(for: .init(folder.identifier))
        let first = MockEnumerationObserver(enumerator: enumerator)
        try await first.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
        let continuation = try #require(first.page)
        #expect(first.items.count == 1)

        let oldPath = folder.remotePath
        let newName = "moved-folder"
        let newPath = account.davFilesUrl + "/" + newName
        let (_, _, moveError) = await remote.move(remotePathSource: oldPath, remotePathDestination: newPath, account: account)
        #expect(moveError == .success)
        _ = try await manager.reconcileCompletedMove(
            ocId: folder.identifier,
            sourcePath: oldPath,
            newServerUrl: account.davFilesUrl,
            newFileName: newName,
            isCancelled: { false }
        )
        if reusesOldPath {
            let replacement = add("replacement-folder", "folder", to: root, directory: true)
            manager.addItemMetadata(replacement.toItemMetadata(account: account))
        }

        let next = MockEnumerationObserver(enumerator: enumerator)
        let readsBeforeContinuation = remote.readOperationCount
        await #expect(throws: NSFileProviderError(.pageExpired)) {
            try await next.enumerateItemsPage(page: continuation)
        }
        #expect(next.items.isEmpty)
        #expect(remote.readOperationCount == readsBeforeContinuation)
    }

    @Test func aNewFirstPageCancelsAListingThatIsReadingTheServer() async throws {
        let folder = add("folder", "folder", to: root, directory: true)
        let file = add("file", "note.txt", to: folder)
        manager.addItemMetadata(folder.toItemMetadata(account: account))
        let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
        let (released, releaseContinuation) = AsyncStream<Void>.makeStream()
        remote.enumerateHandler = { [remote] in
            guard remote.readOperationCount == 1 else { return }
            enteredContinuation.yield(())
            for await _ in released {
                break
            }
        }
        defer {
            releaseContinuation.finish()
            remote.enumerateHandler = nil
        }
        let enumerator = try makeEnumerator(for: .init(folder.identifier))
        let staleRead = Task {
            let observer = MockEnumerationObserver(enumerator: enumerator)
            await #expect(throws: NSFileProviderError(.pageExpired)) { try await observer.enumerateItems() }
            #expect(observer.items.isEmpty)
        }
        defer { staleRead.cancel() }
        let requested: Void? = try await nextTestValue(from: entered, timeout: progressCancellationTimeout)
        _ = try #require(requested)
        let current = MockEnumerationObserver(enumerator: enumerator)
        try await current.enumerateItems()
        let stored = try #require(manager.itemMetadata(ocId: file.identifier))
        file.versionIdentifier = "stale-response"
        releaseContinuation.yield(())
        try await testTaskValue(of: staleRead, timeout: progressCancellationTimeout)
        #expect(manager.itemMetadata(ocId: file.identifier) == stored)
        #expect(current.items.map(\.itemIdentifier.rawValue) == [file.identifier])
    }

    @Test(arguments: [false, true])
    func completeContainerChangesResolveAReusedName(transportFailed: Bool) async throws {
        let folder = add("folder", "folder", to: root, directory: true)
        let file = add("pending", "note.txt", to: folder)
        let anchor = Enumerator.syncAnchor(at: Date(), storeIdentity: manager.storeIdentity)
        let storedFolder = folder.toItemMetadata(account: account)
        manager.addItemMetadata(storedFolder)
        var pending = file.toItemMetadata(account: account)
        pending.status = Status.uploadError.rawValue
        pending.uploaded = false
        manager.addItemMetadata(pending)
        #expect(manager.itemMetadata(ocId: pending.ocId)?.hasPendingUpload == true)
        file.identifier = "replacement"
        if transportFailed {
            remote.enumerateErrorBySuffix[folder.remotePath] = NKError(statusCode: 503, fallbackDescription: "Unavailable")
        }
        let enumerator = try makeEnumerator(for: .init(folder.identifier))
        let observer = MockChangeObserver(enumerator: enumerator)
        if transportFailed {
            await #expect(throws: NSFileProviderError(.serverUnreachable)) {
                try await observer.enumerateChanges(from: anchor)
            }
            #expect(observer.finishes.isEmpty)
            #expect(observer.changedItems.isEmpty)
            #expect(manager.itemMetadata(ocId: file.identifier) == nil)
            #expect(manager.itemMetadata(ocId: pending.ocId) == pending)
            return
        }

        try await observer.enumerateChanges(from: anchor)

        #expect(observer.finishes.count == 1)
        #expect(observer.deletedItemIdentifiers.isEmpty)
        #expect(observer.changedItems.map(\.itemIdentifier.rawValue) == [pending.ocId, file.identifier])
        #expect(manager.itemMetadata(ocId: pending.ocId)?.isPendingConflictCopy == true)
        #expect(manager.itemMetadata(ocId: file.identifier)?.fileName == pending.fileName)
    }

    @Test(arguments: [false, true])
    func folderItemReadRequestsReconciliationForAnOmittedDownload(moved: Bool) async throws {
        let folder = add("folder", "folder", to: root, directory: true)
        let file = add("file", "note.txt", to: folder)
        let anchor = Enumerator.syncAnchor(at: Date(), storeIdentity: manager.storeIdentity)
        var storedFolder = folder.toItemMetadata(account: account)
        storedFolder.visitedDirectory = true
        manager.addItemMetadata(storedFolder)
        var cached = file.toItemMetadata(account: account)
        cached.downloaded = true
        manager.addItemMetadata(cached)

        folder.children.removeAll { $0 === file }
        let destination: MockRemoteItem?
        if moved {
            let directory = add("destination", "destination", to: root, directory: true)
            destination = directory
            file.parent = directory
            file.remotePath = directory.remotePath + "/" + file.name
            directory.children.append(file)
            var destinationMetadata = directory.toItemMetadata(account: account)
            destinationMetadata.visitedDirectory = true
            manager.addItemMetadata(destinationMetadata)
        } else {
            destination = nil
        }

        let signals = OSAllocatedUnfairLock(initialState: 0)
        let enumerator = try makeEnumerator(
            for: .init(folder.identifier),
            changeNotificationInterface: MockChangeNotificationInterface { signals.withLock { $0 += 1 } }
        )
        let listing = MockEnumerationObserver(enumerator: enumerator)
        try await listing.enumerateItems()
        #expect(signals.withLock { $0 } == 1)
        #expect(listing.items.isEmpty)
        #expect(manager.itemMetadata(ocId: cached.ocId) == cached)

        let workingSet = try makeEnumerator(for: .workingSet)
        let observer = MockChangeObserver(enumerator: workingSet)
        try await observer.enumerateChanges(from: anchor)
        if let destination {
            let relocated = try #require(manager.itemMetadata(ocId: cached.ocId))
            #expect(relocated.serverUrl == destination.remotePath)
            #expect(relocated.downloaded)
            #expect(observer.changedItems.contains { $0.itemIdentifier.rawValue == cached.ocId })
            #expect(observer.deletedItemIdentifiers.isEmpty)
        } else {
            #expect(observer.deletedItemIdentifiers == [.init(cached.ocId)])
            #expect(manager.itemMetadata(ocId: cached.ocId)?.deleted != false)
        }
    }

    @Test func aCachedContinuationCannotWriteChildrenAfterItsParentMoves() async throws {
        let folder = add("folder", "folder", to: root, directory: true)
        _ = add("first", "first.txt", to: folder)
        let second = add("second", "second.txt", to: folder)
        manager.addItemMetadata(folder.toItemMetadata(account: account))
        enableCachedPages(remote)
        remote.omitsTokenOnFollowUpPages = true
        remote.servesFollowUpPagesFromTheFirstListing = true
        let enumerator = try makeEnumerator(for: .init(folder.identifier))
        let first = MockEnumerationObserver(enumerator: enumerator)
        try await first.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
        let continuation = try #require(first.page)
        #expect(first.items.count == 1)
        #expect(manager.itemMetadata(ocId: second.identifier) == nil)

        let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
        let (released, releaseContinuation) = AsyncStream<Void>.makeStream()
        remote.enumerateHandler = {
            enteredContinuation.yield(())
            for await _ in released {
                break
            }
        }
        defer {
            releaseContinuation.finish()
            remote.enumerateHandler = nil
        }
        let pending = Task {
            let observer = MockEnumerationObserver(enumerator: enumerator)
            await #expect(throws: NSFileProviderError(.pageExpired)) {
                try await observer.enumerateItemsPage(page: continuation)
            }
            #expect(observer.items.isEmpty)
        }
        defer { pending.cancel() }
        let requested: Void? = try await nextTestValue(from: entered)
        _ = try #require(requested)
        let oldPath = folder.remotePath
        let newName = "moved-folder"
        let newPath = account.davFilesUrl + "/" + newName
        let (_, _, moveError) = await remote.move(remotePathSource: oldPath, remotePathDestination: newPath, account: account)
        #expect(moveError == .success)
        _ = try await manager.reconcileCompletedMove(
            ocId: folder.identifier,
            sourcePath: oldPath,
            newServerUrl: account.davFilesUrl,
            newFileName: newName,
            isCancelled: { false }
        )
        _ = add("replacement-folder", "folder", to: root, directory: true)
        releaseContinuation.yield(())
        try await testTaskValue(of: pending)
        #expect(manager.itemMetadata(ocId: second.identifier) == nil)
    }

    @Test(arguments: [false, true])
    func aFreshContinuationVerifiesTheFolderIdentity(reusesOldPath: Bool) async throws {
        let folder = add("folder", "folder", to: root, directory: true)
        _ = add("first", "first.txt", to: folder)
        let second = add("second", "second.txt", to: folder)
        manager.addItemMetadata(folder.toItemMetadata(account: account))
        remote.capabilities = remote.capabilities.replacingOccurrences(of: "\"major\": 28", with: "\"major\": 31")
        remote.pagination = true
        let enumerator = try makeEnumerator(for: .init(folder.identifier))
        let first = MockEnumerationObserver(enumerator: enumerator)
        try await first.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
        let continuation = try #require(first.page)
        #expect(first.items.count == 1)

        let observer = MockEnumerationObserver(enumerator: enumerator)
        if reusesOldPath {
            let oldPath = folder.remotePath
            let newPath = account.davFilesUrl + "/moved-folder"
            let (_, _, moveError) = await remote.move(remotePathSource: oldPath, remotePathDestination: newPath, account: account)
            #expect(moveError == .success)
            let replacement = add("replacement-folder", "folder", to: root, directory: true)
            _ = add("unlisted-replacement-child", "first.txt", to: replacement)
            let arbitraryChild = add("replacement-child", "second.txt", to: replacement)
            #expect(manager.itemMetadata(ocId: folder.identifier)?.remotePath() == oldPath)

            await #expect(throws: NSFileProviderError(.pageExpired)) {
                try await observer.enumerateItemsPage(page: continuation)
            }
            #expect(observer.items.isEmpty)
            #expect(manager.itemMetadata(ocId: arbitraryChild.identifier) == nil)
        } else {
            try await observer.enumerateItemsPage(page: continuation)
            #expect(observer.items.map(\.itemIdentifier.rawValue) == [second.identifier])
            #expect(manager.itemMetadata(ocId: second.identifier) != nil)
        }
    }
}
