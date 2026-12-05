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
    private let account = Account(user: UUID().uuidString, id: "user", serverUrl: "https://mock.nc.com", password: "password")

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
        let root = MockRemoteItem.rootItem(account: account)
        let folder = add("folder", "folder", to: root, directory: true)
        let file = add("file", "document.txt", to: folder)
        let unrelated = add("unrelated", "other.txt", to: folder)
        let manager = DatabaseTestSuites.makeManager(account: account)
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
        let remote = MockRemoteInterface(account: account, rootItem: root)
        if paged {
            enableCachedPages(remote)
        }
        let pageSize = 2
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            pageSize: pageSize,
            log: FileProviderLogMock()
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

    @Test func aLocalConflictCopyPageExpiresAfterItsFolderMoves() async throws {
        let root = MockRemoteItem.rootItem(account: account)
        let folder = add("folder", "folder", to: root, directory: true)
        let file = add("file", "document.txt", to: folder)
        let manager = DatabaseTestSuites.makeManager(account: account)
        manager.addItemMetadata(folder.toItemMetadata(account: account))
        var copy = file.toItemMetadata(account: account)
        copy.ocId = "pending-copy"
        copy.fileName = "document (conflicted copy).txt"
        copy.fileNameView = copy.fileName
        copy.uploaded = false
        copy.status = Status.uploadConflictCopy.rawValue
        manager.addItemMetadata(copy)
        let remote = MockRemoteInterface(account: account, rootItem: root)
        enableCachedPages(remote)
        func makeEnumerator() throws -> Enumerator {
            try Enumerator(
                enumeratedItemIdentifier: .init(folder.identifier),
                account: account,
                remoteInterface: remote,
                dbManager: manager,
                pageSize: 2,
                log: FileProviderLogMock()
            )
        }
        let enumerator = try makeEnumerator()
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
        for continuationEnumerator in try [enumerator, makeEnumerator()] {
            let observer = MockEnumerationObserver(enumerator: continuationEnumerator)
            await #expect(throws: NSFileProviderError(.pageExpired)) {
                try await observer.enumerateItemsPage(page: localPage)
            }
            #expect(observer.items.isEmpty)
        }
    }

    @Test func aConflictCopyCreatedBetweenDAVPagesRequiresAFreshListing() async throws {
        let root = MockRemoteItem.rootItem(account: account)
        let folder = add("folder", "folder", to: root, directory: true)
        let file = add("file", "first.txt", to: folder)
        _ = add("later", "second.txt", to: folder)
        let manager = DatabaseTestSuites.makeManager(account: account)
        manager.addItemMetadata(folder.toItemMetadata(account: account))
        let remote = MockRemoteInterface(account: account, rootItem: root)
        enableCachedPages(remote)
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            pageSize: 2,
            log: FileProviderLogMock()
        )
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
        let root = MockRemoteItem.rootItem(account: account)
        let first = add("shared", "Mount A", to: root, directory: true)
        let second = add("shared", "Mount B", to: root, directory: true)
        let unrelated = add("unrelated", "note.txt", to: root)
        let manager = DatabaseTestSuites.makeManager(account: account)
        let remote = MockRemoteInterface(account: account, rootItem: root)
        if paged {
            enableCachedPages(remote)
        }
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .rootContainer,
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            pageSize: 2,
            log: FileProviderLogMock()
        )

        for _ in 0 ..< 2 {
            let observer = MockEnumerationObserver(enumerator: enumerator)
            try await observer.enumerateItems()
            let aliases = observer.items.filter { $0.itemIdentifier.rawValue == first.identifier }
            #expect(aliases.count == 1)
            #expect(aliases.first?.filename == first.name)
            #expect(observer.items.contains { $0.itemIdentifier.rawValue == unrelated.identifier })
            #expect(!observer.items.contains { $0.filename == second.name })
            #expect(manager.itemMetadata(ocId: first.identifier)?.remotePath() == first.remotePath)
        }
        if paged {
            #expect(remote.readOperationCount >= 4)
        }
    }

    @Test func aFailedAliasProbeDoesNotFinishAnIncompleteNativePage() async throws {
        let root = MockRemoteItem.rootItem(account: account)
        let canonical = add("shared", "Mount A", to: root, directory: true)
        let alternate = add("shared", "Mount B", to: root, directory: true)
        let unrelated = add("unrelated", "note.txt", to: root)
        let manager = DatabaseTestSuites.makeManager(account: account)
        manager.addItemMetadata(canonical.toItemMetadata(account: account))
        let original = try #require(manager.itemMetadata(ocId: canonical.identifier))
        let remote = MockRemoteInterface(account: account, rootItem: root)
        enableCachedPages(remote)
        remote.enumerateErrorBySuffix[alternate.remotePath] = NKError(statusCode: 503, fallbackDescription: "Unavailable")
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .rootContainer,
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            pageSize: 5,
            log: FileProviderLogMock()
        )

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
        let root = MockRemoteItem.rootItem(account: account)
        let folder = add("folder", "folder", to: root, directory: true)
        let replacement = add("replacement", "first.txt", to: folder)
        let laterChild = add("later", "second.txt", to: folder)
        laterChild.versionIdentifier = "old-server-version"
        let manager = DatabaseTestSuites.makeManager(account: account)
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

        let remote = MockRemoteInterface(account: account, rootItem: root)
        enableCachedPages(remote)
        let signals = OSAllocatedUnfairLock(initialState: 0)
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            pageSize: 2,
            changeNotificationInterface: MockChangeNotificationInterface { signals.withLock { $0 += 1 } },
            log: FileProviderLogMock()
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
        let root = MockRemoteItem.rootItem(account: account)
        let folder = add("folder", "folder", to: root, directory: true)
        let child = add("child", "document.txt", to: folder)
        let manager = DatabaseTestSuites.makeManager(account: account)
        manager.addItemMetadata(folder.toItemMetadata(account: account))
        let remote = MockRemoteInterface(account: account, rootItem: root)
        if paged {
            enableCachedPages(remote)
        }
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            pageSize: 2,
            log: FileProviderLogMock()
        )
        if deletedDuringRead {
            remote.enumerateHandler = { [identifier = folder.identifier] in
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
        let root = MockRemoteItem.rootItem(account: account)
        let folder = add("folder", "folder", to: root, directory: true)
        for index in 0 ..< 3 {
            _ = add("child-\(index)", "child-\(index).txt", to: folder)
        }
        let manager = DatabaseTestSuites.makeManager(account: account)
        manager.addItemMetadata(folder.toItemMetadata(account: account))
        let remote = MockRemoteInterface(account: account, rootItem: root)
        enableCachedPages(remote)
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            pageSize: 2,
            log: FileProviderLogMock()
        )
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
        let root = MockRemoteItem.rootItem(account: account)
        let folder = add("folder", "folder", to: root, directory: true)
        let file = add("file", "note.txt", to: folder)
        let manager = DatabaseTestSuites.makeManager(account: account)
        manager.addItemMetadata(folder.toItemMetadata(account: account))
        let remote = MockRemoteInterface(account: account, rootItem: root)
        let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
        let (released, releaseContinuation) = AsyncStream<Void>.makeStream()
        remote.enumerateHandler = {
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
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            log: FileProviderLogMock()
        )
        let staleRead = Task {
            let observer = MockEnumerationObserver(enumerator: enumerator)
            await #expect(throws: NSFileProviderError(.pageExpired)) { try await observer.enumerateItems() }
            #expect(observer.items.isEmpty)
        }
        defer { staleRead.cancel() }
        let requested: Void? = try await nextTestValue(from: entered)
        _ = try #require(requested)
        let current = MockEnumerationObserver(enumerator: enumerator)
        try await current.enumerateItems()
        let stored = try #require(manager.itemMetadata(ocId: file.identifier))
        file.versionIdentifier = "stale-response"
        releaseContinuation.yield(())
        try await testTaskValue(of: staleRead)
        #expect(manager.itemMetadata(ocId: file.identifier) == stored)
        #expect(current.items.map(\.itemIdentifier.rawValue) == [file.identifier])
    }

    @Test(arguments: [false, true])
    func deferredContainerCollisionRequestsWorkingSetReconciliation(transportFailed: Bool) async throws {
        let root = MockRemoteItem.rootItem(account: account)
        let folder = add("folder", "folder", to: root, directory: true)
        let file = add("pending", "note.txt", to: folder)
        let manager = DatabaseTestSuites.makeManager(account: account)
        let anchor = Enumerator.syncAnchor(at: Date(), storeIdentity: manager.storeIdentity)
        let storedFolder = folder.toItemMetadata(account: account)
        manager.addItemMetadata(storedFolder)
        var pending = file.toItemMetadata(account: account)
        pending.status = Status.uploadError.rawValue
        pending.uploaded = false
        manager.addItemMetadata(pending)
        #expect(manager.itemMetadata(ocId: pending.ocId)?.hasPendingUpload == true)
        file.identifier = "replacement"
        let remote = MockRemoteInterface(account: account, rootItem: root)
        if transportFailed {
            remote.enumerateErrorBySuffix[folder.remotePath] = NKError(statusCode: 503, fallbackDescription: "Unavailable")
        }
        let signals = OSAllocatedUnfairLock(initialState: 0)
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            changeNotificationInterface: MockChangeNotificationInterface { signals.withLock { $0 += 1 } },
            log: FileProviderLogMock()
        )
        for attempt in 1 ... 2 {
            let observer = MockChangeObserver(enumerator: enumerator)
            if transportFailed {
                await #expect(throws: NSFileProviderError(.serverUnreachable)) {
                    try await observer.enumerateChanges(from: anchor)
                }
                #expect(observer.finishes.isEmpty)
            } else {
                try await observer.enumerateChanges(from: anchor)
                #expect(observer.finishes.count == 1)
            }
            #expect(observer.changedItems.isEmpty)
            #expect(signals.withLock { $0 } == (transportFailed ? 0 : attempt))
            #expect(manager.itemMetadata(ocId: file.identifier) == nil)
            #expect(manager.itemMetadata(ocId: folder.identifier)?.visitedDirectory == !transportFailed)
        }

        guard !transportFailed else { return }
        let workingSet = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: workingSet)
        try await observer.enumerateChanges(from: anchor)
        #expect(observer.changedItems.contains { $0.itemIdentifier.rawValue == file.identifier })
        #expect(manager.itemMetadata(ocId: pending.ocId)?.isPendingConflictCopy == true)
    }

    @Test(arguments: [false, true])
    func folderItemReadRequestsReconciliationForAnOmittedDownload(moved: Bool) async throws {
        let root = MockRemoteItem.rootItem(account: account)
        let folder = add("folder", "folder", to: root, directory: true)
        let file = add("file", "note.txt", to: folder)
        let manager = DatabaseTestSuites.makeManager(account: account)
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

        let remote = MockRemoteInterface(account: account, rootItem: root)
        let signals = OSAllocatedUnfairLock(initialState: 0)
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            changeNotificationInterface: MockChangeNotificationInterface { signals.withLock { $0 += 1 } },
            log: FileProviderLogMock()
        )
        let listing = MockEnumerationObserver(enumerator: enumerator)
        try await listing.enumerateItems()
        #expect(signals.withLock { $0 } == 1)
        #expect(listing.items.isEmpty)
        #expect(manager.itemMetadata(ocId: cached.ocId) == cached)

        let workingSet = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            log: FileProviderLogMock()
        )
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
        let root = MockRemoteItem.rootItem(account: account)
        let folder = add("folder", "folder", to: root, directory: true)
        _ = add("first", "first.txt", to: folder)
        let second = add("second", "second.txt", to: folder)
        let manager = DatabaseTestSuites.makeManager(account: account)
        manager.addItemMetadata(folder.toItemMetadata(account: account))
        let remote = MockRemoteInterface(account: account, rootItem: root)
        enableCachedPages(remote)
        remote.omitsTokenOnFollowUpPages = true
        remote.servesFollowUpPagesFromTheFirstListing = true
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            pageSize: 2,
            log: FileProviderLogMock()
        )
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
        let root = MockRemoteItem.rootItem(account: account)
        let folder = add("folder", "folder", to: root, directory: true)
        _ = add("first", "first.txt", to: folder)
        let second = add("second", "second.txt", to: folder)
        let manager = DatabaseTestSuites.makeManager(account: account)
        manager.addItemMetadata(folder.toItemMetadata(account: account))
        let remote = MockRemoteInterface(account: account, rootItem: root)
        remote.capabilities = remote.capabilities.replacingOccurrences(of: "\"major\": 28", with: "\"major\": 31")
        remote.pagination = true
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(folder.identifier),
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            pageSize: 2,
            log: FileProviderLogMock()
        )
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
