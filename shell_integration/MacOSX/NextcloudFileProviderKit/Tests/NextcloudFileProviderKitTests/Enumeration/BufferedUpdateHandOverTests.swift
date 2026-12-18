//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing
import TestInterface

struct BufferedUpdateHandOverTests {
    let account = Account(user: UUID().uuidString, id: "user", serverUrl: "https://mock.nc.com", password: "password")

    private func enumerateBufferedChanges(_ updated: [SendableItemMetadata], manager: FilesDatabaseManager, afterBuffering change: () -> Void) async throws -> MockChangeObserver {
        let anchor = Enumerator.syncAnchor(at: Date().addingTimeInterval(-300), storeIdentity: manager.storeIdentity)
        let anchorKey = try #require(String(data: anchor.rawValue, encoding: .utf8))
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: account,
            remoteInterface: MockRemoteInterface(account: account, rootItem: MockRemoteItem.rootItem(account: account)),
            dbManager: manager,
            log: FileProviderLogMock()
        )
        enumerator.changeBuffer.prime(key: anchorKey, finalAnchorRawValue: anchor.rawValue, updated: updated, deleted: [])
        change()

        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges(from: anchor)
        return observer
    }

    @Test func aFolderMovedAfterBufferingIsReportedAtItsStoredLocationBeforeItsChildren() async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        var folder = DatabaseTestSuites.makeFile(ocId: "folder", fileName: "a", account: account)
        folder.directory = true
        let child = DatabaseTestSuites.makeFile(ocId: "child", fileName: "c.txt", serverUrl: account.davFilesUrl + "/a", account: account)
        var destination = DatabaseTestSuites.makeFile(ocId: "destination", fileName: "destination", account: account)
        destination.directory = true
        for row in [folder, child, destination] {
            try manager.insertForTesting(row)
        }

        let observer = try await enumerateBufferedChanges([folder, child, destination], manager: manager) {
            _ = manager.renameDirectoryAndPropagateToChildren(ocId: "folder", newServerUrl: account.davFilesUrl + "/destination", newFileName: "a")
        }

        #expect(observer.changedItems.map(\.itemIdentifier.rawValue) == ["destination", "folder", "child"])
        #expect((observer.changedItems.last as? Item)?.metadata.serverUrl == account.davFilesUrl + "/destination/a")
    }

    @Test(arguments: [false, true], [false, true])
    func aMoveDuringConversionKeepsTheChildWithItsFolder(itemPage: Bool, reusePath: Bool) async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        var folder = DatabaseTestSuites.makeFile(ocId: "folder", fileName: "Docs", account: account)
        folder.directory = true
        var child = DatabaseTestSuites.makeFile(ocId: "child", fileName: "report.pdf", serverUrl: folder.remotePath(), account: account)
        child.downloaded = true
        try manager.insertForTesting(folder)
        try manager.insertForTesting(child)

        let remote = MockRemoteInterface(account: account, rootItem: MockRemoteItem.rootItem(account: account))
        // Conversion awaits capabilities after reading the page or batch and before resolving the parent.
        remote.capabilitiesHandler = { [folder] _, _ in
            guard manager.itemMetadata(ocId: folder.ocId)?.fileName == folder.fileName else { return }
            _ = manager.renameDirectoryAndPropagateToChildren(ocId: folder.ocId, newServerUrl: folder.serverUrl, newFileName: "Archive")
            if reusePath {
                var replacement = folder
                replacement.ocId = "replacement"
                manager.addItemMetadata(replacement)
            }
        }
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: account,
            remoteInterface: remote,
            dbManager: manager,
            log: FileProviderLogMock()
        )

        let items: [NSFileProviderItem]
        if itemPage {
            let page = MockEnumerationObserver(enumerator: enumerator)
            try await page.enumerateItems()
            items = page.items
        } else {
            let anchor = Enumerator.syncAnchor(at: Date(), storeIdentity: manager.storeIdentity)
            let key = try #require(String(data: anchor.rawValue, encoding: .utf8))
            enumerator.changeBuffer.prime(key: key, finalAnchorRawValue: anchor.rawValue, updated: [child], deleted: [])
            let changes = MockChangeObserver(enumerator: enumerator)
            try await changes.enumerateChanges(from: anchor)
            items = changes.changedItems
        }

        let delivered = try #require(items.first { $0.itemIdentifier.rawValue == child.ocId } as? Item)
        #expect(delivered.parentItemIdentifier.rawValue == folder.ocId)
        #expect(delivered.metadata.serverUrl == account.davFilesUrl + "/Archive")
        #expect(remote.readOperationCount == 0)
        if itemPage {
            let pending = try #require(manager.pendingWorkingSetChanges(since: .distantPast))
            #expect(!pending.updated.contains { $0.ocId == child.ocId })
        }
    }

    @Test func unchangedLocationsKeepDeliveryOrderWhenARowDisappears() async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let copy = DatabaseTestSuites.makeFile(ocId: "copy", fileName: "note (conflicted copy).txt", account: account)
        let removed = DatabaseTestSuites.makeFile(ocId: "removed", fileName: "removed.txt", account: account)
        let replacement = DatabaseTestSuites.makeFile(ocId: "replacement", fileName: "note.txt", account: account)
        let updates = [copy, removed, replacement]
        for row in updates {
            try manager.insertForTesting(row)
        }

        let observer = try await enumerateBufferedChanges(updates, manager: manager) {
            manager.removeItemMetadata(ocId: removed.ocId)
        }

        #expect(observer.changedItems.map(\.itemIdentifier.rawValue) == [copy.ocId, replacement.ocId])
    }

    @Test func rowsDeletedOrRemovedAfterBufferingAreLeftOut() async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        var folder = DatabaseTestSuites.makeFile(ocId: "folder", fileName: "folder", account: account)
        folder.directory = true
        let child = DatabaseTestSuites.makeFile(ocId: "child", fileName: "child.txt", serverUrl: account.davFilesUrl + "/folder", account: account)
        let kept = DatabaseTestSuites.makeFile(ocId: "kept", fileName: "kept.txt", account: account)
        for row in [kept, folder, child] {
            try manager.insertForTesting(row)
        }

        let observer = try await enumerateBufferedChanges([kept, folder, child], manager: manager) {
            var deletedChild = child
            deletedChild.deleted = true
            manager.addItemMetadata(deletedChild)
            manager.removeItemMetadata(ocId: "folder")
        }

        #expect(observer.changedItems.map(\.itemIdentifier.rawValue) == ["kept"])
    }
}
