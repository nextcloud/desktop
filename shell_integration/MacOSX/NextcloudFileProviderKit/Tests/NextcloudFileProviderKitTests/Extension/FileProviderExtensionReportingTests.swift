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

    private func makeItem(_ metadata: SendableItemMetadata) -> Item {
        Item(
            metadata: metadata,
            parentItemIdentifier: .rootContainer,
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
