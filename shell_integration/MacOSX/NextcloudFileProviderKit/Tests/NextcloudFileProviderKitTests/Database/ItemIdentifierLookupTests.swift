//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
@testable import NextcloudFileProviderKit
import Testing

extension DatabaseTestSuites {
    ///
    /// Coverage for ``FilesDatabaseManager/itemIdentifier(ocId:remotePath:)``, which the main app asks to open a server item it knows only by `ocId` and path.
    ///
    @Suite("Item identifier lookup")
    struct ItemIdentifierLookupTests {
        let filesUrl = DatabaseTestSuites.account.davFilesUrl

        func row(_ ocId: String, _ itemIdentifier: String, at remotePath: String, deleted: Bool = false) -> SendableItemMetadata {
            let fileName = String(remotePath.split(separator: "/").last!)
            let parent = remotePath.split(separator: "/").dropLast().joined(separator: "/")
            var metadata = DatabaseTestSuites.makeFile(ocId: ocId, fileName: fileName, serverUrl: parent.isEmpty ? filesUrl : filesUrl + "/" + parent)
            metadata.itemIdentifier = itemIdentifier
            metadata.deleted = deleted
            return metadata
        }

        @Test func anOcIdDomainAnswersTheOcId() {
            let manager = DatabaseTestSuites.makeManager()
            manager.addItemMetadata(row("file", "file", at: "Folder/file.txt"))

            #expect(manager.itemIdentifier(ocId: "file", remotePath: "Folder/file.txt") == "file")
            #expect(manager.itemIdentifier(ocId: "file", remotePath: "Elsewhere/file.txt") == "file")
        }

        @Test func aUUIDDomainAnswersTheMountAtThePath() throws {
            let manager = DatabaseTestSuites.makeManager(identifierScheme: .uuid)
            try manager.insertForTesting(row("shared", "mount-a", at: "Talk/20250825_174132.png"))
            try manager.insertForTesting(row("shared", "mount-b", at: "Talk/2025 Archive/20250825_174132.png"))

            #expect(manager.itemIdentifier(ocId: "shared", remotePath: "Talk/20250825_174132.png") == "mount-a")
            #expect(manager.itemIdentifier(ocId: "shared", remotePath: "Talk/2025 Archive/20250825_174132.png") == "mount-b")
        }

        @Test func anUnknownOcIdHasNoIdentifier() throws {
            let manager = DatabaseTestSuites.makeManager(identifierScheme: .uuid)
            try manager.insertForTesting(row("other", "local-other", at: "file.txt"))

            #expect(manager.itemIdentifier(ocId: "unknown", remotePath: "file.txt") == nil)
        }

        @Test func aPathWithoutTheOcIdFallsBackToALiveRowOfTheOcId() throws {
            let manager = DatabaseTestSuites.makeManager(identifierScheme: .uuid)
            try manager.insertForTesting(row("file", "local-file", at: "Moved/file.txt"))
            try manager.insertForTesting(row("other", "local-other", at: "Folder/file.txt"))

            #expect(manager.itemIdentifier(ocId: "file", remotePath: "Folder/file.txt") == "local-file")
            #expect(manager.itemIdentifier(ocId: "file", remotePath: "Unknown/file.txt") == "local-file")
        }

        @Test func aDeletedRowIsNotAnswered() throws {
            let manager = DatabaseTestSuites.makeManager(identifierScheme: .uuid)
            try manager.insertForTesting(row("file", "local-tombstone", at: "Folder/file.txt", deleted: true))

            #expect(manager.itemIdentifier(ocId: "file", remotePath: "Folder/file.txt") == nil)

            try manager.insertForTesting(row("file", "local-live", at: "Moved/file.txt"))

            #expect(manager.itemIdentifier(ocId: "file", remotePath: "Folder/file.txt") == "local-live")
        }
    }
}
