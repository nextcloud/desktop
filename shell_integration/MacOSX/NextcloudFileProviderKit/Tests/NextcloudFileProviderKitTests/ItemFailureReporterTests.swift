//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing

struct ItemFailureReporterTests {
    private let account = Account(user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd")
    private let dbManager: FilesDatabaseManager

    init() throws {
        dbManager = try FilesDatabaseManager(
            account: account,
            databaseDirectory: NextcloudFileProviderKitTestCase.makeDatabaseDirectory(),
            fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"),
            log: FileProviderLogMock()
        )
    }

    private func makeExtension() -> FileProviderExtension {
        let ext = FileProviderExtension(domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("test"), displayName: "Test"))
        ext.ncAccount = account
        ext.dbManager = dbManager
        return ext
    }

    private func addFolder(ocId: String, named name: String, in serverUrl: String) {
        var metadata = SendableItemMetadata(ocId: ocId, fileName: name, account: account)
        metadata.directory = true
        metadata.serverUrl = serverUrl
        dbManager.addItemMetadata(metadata)
    }

    @Test func reasonNamesTheCause() {
        let errors: [any Error] = [
            NSFileProviderError(.insufficientQuota),
            NSFileProviderError(.serverUnreachable),
            NSFileProviderError(.notAuthenticated),
            NSFileProviderError(.filenameCollision),
            CocoaError(.fileWriteOutOfSpace),
            NSFileProviderError(.cannotSynchronize)
        ]
        let reasons = errors.map { ItemFailureReporter.reason(for: $0) }
        #expect(Set(reasons).count == reasons.count, "Each cause has its own explanation.")
        // A catalog entry without an English value resolves to its key.
        #expect(!reasons.contains { $0.hasPrefix("ItemFailure.") }, "Each explanation is readable text.")
        #expect(ItemFailureReporter.reason(for: NSError(domain: "Other", code: 1)) == reasons.last)
    }

    @Test func locationOfNewItemIncludesParentFolders() {
        addFolder(ocId: "folder", named: "Folder", in: account.davFilesUrl)
        addFolder(ocId: "subfolder", named: "Sub", in: account.davFilesUrl + "/Folder")
        let ext = makeExtension()

        #expect(ext.failureLocation(ofItemNamed: "file.txt", in: .rootContainer).relativePath == "/file.txt")
        let nested = ext.failureLocation(ofItemNamed: "file.txt", in: NSFileProviderItemIdentifier("subfolder"))
        #expect(nested.relativePath == "/Folder/Sub/file.txt")
        #expect(nested.fileName == "file.txt")
        #expect(ext.failureLocation(ofItemNamed: "file.txt", in: NSFileProviderItemIdentifier("unknown")).relativePath == "/file.txt")
    }

    @Test func locationOfStoredItemUsesItsPath() {
        addFolder(ocId: "folder", named: "Folder", in: account.davFilesUrl)
        let ext = makeExtension()

        let stored = ext.failureLocation(ofStoredItem: NSFileProviderItemIdentifier("folder"))
        #expect(stored.relativePath == "/Folder")
        #expect(stored.fileName == "Folder")
        #expect(ext.failureLocation(ofStoredItem: NSFileProviderItemIdentifier("unknown")).fileName == "unknown")
    }
}
