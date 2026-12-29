//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing
@testable import TestInterface

///
/// Coverage for which action replies count as handing item state to the system.
///
@Suite("Extension reply marking")
@MainActor
struct FileProviderExtensionReportingTests {
    let manager = DatabaseTestSuites.makeManager()
    let remoteInterface = MockRemoteInterface(account: DatabaseTestSuites.account)

    private func makeItem(
        _ metadata: SendableItemMetadata,
        parent: NSFileProviderItemIdentifier = .rootContainer
    ) -> Item {
        Item(
            metadata: metadata,
            parentItemIdentifier: parent,
            account: DatabaseTestSuites.account,
            remoteInterface: remoteInterface,
            dbManager: manager,
            displayFileActions: false,
            remoteSupportsTrash: false,
            log: FileProviderLogMock()
        )
    }

    private func storedRow() -> SendableItemMetadata {
        let row = DatabaseTestSuites.makeFile(ocId: "created", fileName: "created.txt")
        manager.addItemMetadata(row)
        return row
    }

    @Test(arguments: [
        (NSFileProviderCreateItemOptions(), NSFileProviderError.Code.excludedFromSync),
        (.mayAlreadyExist, .cannotSynchronize),
        (.deletionConflicted, .cannotSynchronize)
    ])
    func onlyNewItemsCreatedInTrashAreExcluded(
        options: NSFileProviderCreateItemOptions,
        expected: NSFileProviderError.Code
    ) async throws {
        let domain = NSFileProviderDomain(identifier: .init(UUID().uuidString), displayName: "Trash test")
        let provider = FileProviderExtension(domain: domain, ncKit: .shared)
        defer { provider.invalidate() }
        provider.ncAccount = DatabaseTestSuites.account
        provider.dbManager = manager
        provider.ignoredFiles = IgnoredFilesMatcher(ignoreList: [], log: FileProviderLogMock())
        let metadata = DatabaseTestSuites.makeFile(ocId: "local", fileName: "backup.bak")
        let item = makeItem(metadata, parent: .trashContainer)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let contents = Data("Local backup".utf8)
        try contents.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let error = await withCheckedContinuation { continuation in
            _ = provider.createItem(
                basedOn: item, fields: [.contents, .filename, .parentItemIdentifier],
                contents: url, options: options, request: NSFileProviderRequest()
            ) { _, _, _, error in
                continuation.resume(returning: error)
            }
        }

        #expect((error as? NSFileProviderError)?.code == expected)
        #expect(manager.itemMetadata(ocId: metadata.ocId) == nil)
        #expect(try Data(contentsOf: url) == contents)
    }

    @Test func submittingAConflictCopyLeavesItsQueuedRenameAndMovePending() async throws {
        remoteInterface.rootItem = MockRemoteItem.rootItem(account: DatabaseTestSuites.account)
        remoteInterface.uploadIdentifierOverride = "accepted-copy"
        var copy = DatabaseTestSuites.makeFile(ocId: "original", fileName: "report (conflicted copy).txt")
        copy.status = Status.uploadConflictCopy.rawValue
        copy.uploaded = false
        manager.addItemMetadata(copy)
        let previous = makeItem(copy)
        var wanted = copy
        wanted.fileName = "renamed.txt"
        let target = makeItem(wanted, parent: .init("destination"))
        let contents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("Unsynced edit".utf8).write(to: contents)
        defer { try? FileManager.default.removeItem(at: contents) }
        let fields: NSFileProviderItemFields = [.contents, .filename, .parentItemIdentifier]

        let (modified, error) = await previous.modify(
            itemTarget: target,
            baseVersion: previous.itemVersion,
            changedFields: fields,
            contents: contents,
            dbManager: manager
        )

        #expect(error == nil)
        let uploaded = try #require(modified)
        #expect(uploaded.itemIdentifier.rawValue == "accepted-copy")
        #expect(uploaded.filename == previous.filename)
        #expect(uploaded.parentItemIdentifier == previous.parentItemIdentifier)
        let stillPending = FileProviderExtension.pendingConflictCopyLocationFields(
            changedFields: fields,
            requestedItem: target,
            previousItem: previous,
            modifiedItem: uploaded,
            error: error
        )
        #expect(stillPending == [.filename, .parentItemIdentifier])
        let alreadyApplied = FileProviderExtension.pendingConflictCopyLocationFields(
            changedFields: fields,
            requestedItem: uploaded,
            previousItem: previous,
            modifiedItem: uploaded,
            error: error
        )
        #expect(alreadyApplied.isEmpty)
    }

    @Test func aSuccessfulReplyIsMarked() {
        let row = storedRow()

        FileProviderExtension.markReported(makeItem(row), error: nil, dbManager: manager)

        #expect(manager.isReportedForTesting(ocId: row.ocId))
    }

    ///
    /// A reply can carry a value captured before a page delivered and marked newer state. The reply reaches
    /// the system last, so the newer state must be reported again.
    ///
    @Test func aReplyOlderThanAPageLeavesTheNewerStatePending() throws {
        var row = storedRow()
        row.downloaded = true
        row.syncTime = Date().addingTimeInterval(-120)
        var newer = row
        newer.etag = "newer"
        newer.syncTime = row.syncTime.addingTimeInterval(60)
        manager.addItemMetadata(newer)
        manager.markReported([newer])
        let anchor = newer.syncTime.addingTimeInterval(30)
        #expect(try #require(manager.pendingWorkingSetChanges(since: anchor)).updated.isEmpty)

        FileProviderExtension.markReported(makeItem(row), error: nil, dbManager: manager)

        #expect(manager.pendingWorkingSetChanges(since: anchor)?.updated.map(\.ocId) == [row.ocId])
    }

    @Test func aReplyWithAnErrorIsNotMarked() {
        let row = storedRow()

        FileProviderExtension.markReported(makeItem(row), error: NSFileProviderError(.serverUnreachable), dbManager: manager)

        #expect(manager.revisionsForTesting(ocId: row.ocId)?.reported == nil)
    }

    @Test func aTemplateWhichIsNotAnItemIsNotMarked() {
        let row = storedRow()
        let template = MockFileProviderItem(identifier: .init(row.ocId), filename: row.fileName, isUploaded: false)

        FileProviderExtension.markReported(template, error: nil, dbManager: manager)

        #expect(manager.revisionsForTesting(ocId: row.ocId)?.reported == nil)
    }

    @Test func theSynthesisedContainersAreNotMarked() throws {
        let root = Item.rootContainer(account: DatabaseTestSuites.account, remoteInterface: remoteInterface, dbManager: manager, remoteSupportsTrash: true, log: FileProviderLogMock())
        try manager.insertForTesting(root.metadata)

        FileProviderExtension.markReported(root, error: nil, dbManager: manager)

        #expect(manager.revisionsForTesting(ocId: root.itemIdentifier.rawValue)?.reported == nil)
    }

    @Test func withoutADatabaseNothingHappens() {
        FileProviderExtension.markReported(makeItem(storedRow()), error: nil, dbManager: nil)

        #expect(manager.revisionsForTesting(ocId: "created")?.reported == nil)
    }
}
