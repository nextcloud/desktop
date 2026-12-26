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

    private func makeWorkingSetObserver(updated: [SendableItemMetadata], manager: FilesDatabaseManager, remoteInterface: MockRemoteInterface) throws -> (observer: MockChangeObserver, anchor: NSFileProviderSyncAnchor) {
        let anchor = Enumerator.syncAnchor(at: Date().addingTimeInterval(-300), storeIdentity: manager.storeIdentity)
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: manager,
            log: FileProviderLogMock()
        )
        try enumerator.changeBuffer.prime(key: #require(String(data: anchor.rawValue, encoding: .utf8)), finalAnchorRawValue: anchor.rawValue, updated: updated, deleted: [])
        return (MockChangeObserver(enumerator: enumerator), anchor)
    }

    @Test func onlyUpdatesBelowParentsMissingOnTheServerAreLeftOut() async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let first = DatabaseTestSuites.makeFile(ocId: "first", fileName: "a.txt", serverUrl: account.davFilesUrl + "/gone", account: account)
        let nested = DatabaseTestSuites.makeFile(ocId: "nested", fileName: "b.txt", serverUrl: account.davFilesUrl + "/gone/sub", account: account)
        let second = DatabaseTestSuites.makeFile(ocId: "second", fileName: "c.txt", serverUrl: account.davFilesUrl + "/missing", account: account)
        let similarName = DatabaseTestSuites.makeFile(ocId: "similarName", fileName: "gone-too.txt", account: account)
        let updates = [first, nested, second, similarName]
        for row in updates {
            try manager.insertForTesting(row)
        }

        let remoteInterface = MockRemoteInterface(account: account, rootItem: MockRemoteItem.rootItem(account: account))
        let (observer, anchor) = try makeWorkingSetObserver(updated: updates, manager: manager, remoteInterface: remoteInterface)
        try await observer.enumerateChanges(from: anchor)

        #expect(observer.changedItems.map(\.itemIdentifier.rawValue) == ["similarName"])
        #expect(observer.finishes.count == 1)
        #expect(manager.itemMetadata(ocId: "first")?.deleted == false)
    }

    @Test func everyMissingParentOnTheServerIsRecovered() async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        let rootItem = MockRemoteItem.rootItem(account: account)
        var updates = [SendableItemMetadata]()
        for name in ["one", "two"] {
            let folder = MockRemoteItem(
                identifier: name,
                name: name,
                remotePath: account.davFilesUrl + "/" + name,
                directory: true,
                account: account.ncKitAccount,
                username: account.username,
                userId: account.id,
                serverUrl: account.serverUrl
            )
            folder.parent = rootItem
            rootItem.children.append(folder)
            let child = DatabaseTestSuites.makeFile(ocId: name + "-child", fileName: "child.txt", serverUrl: account.davFilesUrl + "/" + name, account: account)
            try manager.insertForTesting(child)
            updates.append(child)
        }

        let (observer, anchor) = try makeWorkingSetObserver(updated: updates, manager: manager, remoteInterface: MockRemoteInterface(account: account, rootItem: rootItem))
        try await observer.enumerateChanges(from: anchor)

        #expect(Set(observer.changedItems.map(\.itemIdentifier.rawValue)) == ["one", "two", "one-child", "two-child"])
    }
}
