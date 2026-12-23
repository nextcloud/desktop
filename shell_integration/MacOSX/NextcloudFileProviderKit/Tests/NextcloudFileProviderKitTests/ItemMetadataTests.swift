//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import Testing

struct ItemMetadataTests {
    @Test(arguments: ["__fp/fs/docID(401817)", "42oc"])
    func sharingResolvesFinderIdentifier(rawIdentifier: String) async throws {
        let selection = NSFileProviderItemIdentifier(rawIdentifier)
        let domain = NSFileProviderDomainIdentifier("test-domain")
        let url = URL(fileURLWithPath: "/Cloud/Team/A & B")
        let providerID = NSFileProviderItemIdentifier("42oc")
        let (path, identifier) = try await selection.resolveForSharing(
            in: domain,
            visibleURL: { selected in
                #expect(selected == selection)
                return url
            },
            identifierForURL: { visibleURL in
                #expect(visibleURL == url)
                return (providerID, domain)
            }
        )
        #expect(identifier == providerID)
        #expect(path == url)
    }

    @Test
    func sharingRejectsAnotherDomain() async {
        let selection = NSFileProviderItemIdentifier("__fp/fs/docID(401817)")
        do {
            _ = try await selection.resolveForSharing(
                in: NSFileProviderDomainIdentifier("first"),
                visibleURL: { _ in URL(fileURLWithPath: "/Cloud/file") },
                identifierForURL: { _ in (NSFileProviderItemIdentifier("42oc"), NSFileProviderDomainIdentifier("second")) }
            )
            Issue.record("Unexpectedly accepted an item from another domain")
        } catch {
            #expect((error as NSError).code == NSFileProviderError.noSuchItem.rawValue)
        }
    }

    @Test(arguments: [false, true])
    func finderSharingRoutesOnlyToTheRequestedDialog(directory: Bool) throws {
        let account = Account(user: "sam", id: "sam", serverUrl: "https://example.com/cloud", password: "")
        var metadata = SendableItemMetadata.rawRow(ocId: "42oc")
        metadata.account = account.ncKitAccount
        metadata.fileId = "42"
        metadata.fileName = "A & B"
        metadata.serverUrl = account.davFilesUrl + "/Team"
        metadata.directory = directory
        metadata.permissions = "R"
        metadata.uploaded = true
        metadata.downloaded = false
        let app = SyncStatusCapturingAppProxy()

        func route(unified: Bool, legacyEnabled: Bool = true) throws {
            try FileProviderExtension.routeSharing(
                metadata, account: account, localPath: "/Cloud/A & B",
                domainIdentifier: "domain", unified: unified, legacyEnabled: legacyEnabled, app: app
            )
        }

        #expect(throws: CocoaError(.featureUnsupported)) { try route(unified: false, legacyEnabled: false) }
        #expect(app.legacyItems.isEmpty)
        #expect(app.unifiedFileIds.isEmpty)
        try route(unified: true, legacyEnabled: false)
        #expect(app.unifiedFileIds == ["42"])
        #expect(app.legacyItems.isEmpty)
        try route(unified: false)
        let result = try #require(app.legacyItems.first)
        #expect(result["remotePath"] == "/Team/A & B")
        #expect(result["fileId"] == "42")
        #expect(result["directory"] == String(directory))
        #expect(result["status"] == "synced")
        metadata.uploaded = false
        for status in [Status.uploadError, .uploadAwaitingReconciliation] {
            metadata.status = status.rawValue
            try route(unified: false)
            #expect(app.legacyItems.last?["status"] == "error")
        }
        metadata.e2eEncrypted = true
        #expect(throws: CocoaError.self) { try route(unified: false) }
        metadata.e2eEncrypted = false
        metadata.fileId = "42oc"
        #expect(throws: NSFileProviderError.self) { try route(unified: true) }
        metadata.fileId = "42"
        metadata.serverUrl = account.trashUrl
        #expect(throws: CocoaError.self) { try route(unified: false) }
        metadata.serverUrl = account.davFilesUrl
        metadata.permissions = ""
        #expect(throws: CocoaError.self) { try route(unified: true) }
        metadata.permissions = "R"
        metadata.account = "another-account"
        #expect(throws: NSFileProviderError.self) { try route(unified: false) }
        #expect(app.unifiedFileIds == ["42"])
        #expect(app.legacyItems.count == 3)
    }

    @Test(arguments: [false, true])
    func remoteMergePreservesLocalStateAcrossMoves(storedValue: Bool) {
        var existing = SendableItemMetadata.rawRow(ocId: "existing")
        existing.directory = true
        existing.serverUrl = "https://example.com/old-parent"
        existing.fileName = "old-name.txt"
        existing.downloaded = storedValue
        existing.keepDownloaded = storedValue
        existing.visitedDirectory = storedValue
        existing.lockToken = storedValue ? "stored-lock" : nil
        existing.etag = "old-etag"

        var incoming = SendableItemMetadata.rawRow(ocId: "incoming")
        incoming.directory = true
        incoming.serverUrl = "https://example.com/new-parent"
        incoming.fileName = "new-name.txt"
        incoming.etag = "new-etag"
        incoming.size = 1024
        incoming.downloaded = !storedValue
        incoming.keepDownloaded = !storedValue
        incoming.visitedDirectory = !storedValue
        incoming.lockToken = "incoming-lock"
        incoming.status = Status.uploadError.rawValue
        incoming.chunkUploadId = "incoming-upload"
        incoming.sessionError = "incoming-error"

        let merged = existing.mergingRemoteMetadata(
            incoming, preserveVisitedDirectory: true, preserveDownloadState: true, lock: .preserveLocal
        )

        #expect(merged.downloaded == storedValue)
        #expect(merged.keepDownloaded == storedValue)
        #expect(merged.visitedDirectory == storedValue)
        #expect(merged.lockToken == existing.lockToken)
        #expect(merged.ocId == incoming.ocId)
        #expect(merged.serverUrl == incoming.serverUrl)
        #expect(merged.fileName == incoming.fileName)
        #expect(merged.etag == incoming.etag)
        #expect(merged.size == incoming.size)
        #expect(merged.status == incoming.status)
        #expect(merged.chunkUploadId == incoming.chunkUploadId)
        #expect(merged.sessionError == incoming.sessionError)
    }

    @Test(arguments: [false, true], [false, true])
    func remoteMergeRespectsVisitedDirectoryPreservation(directory: Bool, preserveVisitedDirectory: Bool) {
        var existing = SendableItemMetadata.rawRow(ocId: "item")
        existing.directory = directory
        existing.visitedDirectory = true
        var incoming = existing
        incoming.visitedDirectory = false

        let merged = existing.mergingRemoteMetadata(
            incoming, preserveVisitedDirectory: preserveVisitedDirectory,
            preserveDownloadState: true, lock: .preserveLocal
        )

        #expect(merged.visitedDirectory == (directory && preserveVisitedDirectory))
    }

    @Test(arguments: [false, true], [nil, "stored-content-version"] as [String?])
    func remoteMergePreservesContentVersionOnlyForUnchangedEtag(unchangedEtag: Bool, storedContentVersion: String?) {
        var existing = SendableItemMetadata.rawRow(ocId: "item")
        existing.etag = "stored-etag"
        existing.fileProviderContentVersion = storedContentVersion
        var incoming = existing
        incoming.etag = unchangedEtag ? existing.etag : "new-etag"
        incoming.fileProviderContentVersion = "incoming-content-version"

        let merged = existing.mergingRemoteMetadata(
            incoming, preserveVisitedDirectory: true, preserveDownloadState: true, lock: .preserveLocal
        )

        #expect(merged.fileProviderContentVersion == (unchangedEtag ? storedContentVersion : incoming.fileProviderContentVersion))
        #expect(merged.etag == incoming.etag)
    }

    @Test(arguments: [false, true], [false, true])
    func remoteMergeRespectsDownloadStatePolicy(preserveDownloadState: Bool, incomingDownloaded: Bool) {
        var existing = SendableItemMetadata.rawRow(ocId: "item")
        existing.downloaded = !incomingDownloaded
        var incoming = existing
        incoming.downloaded = incomingDownloaded

        let merged = existing.mergingRemoteMetadata(
            incoming, preserveVisitedDirectory: true,
            preserveDownloadState: preserveDownloadState, lock: .preserveLocal
        )

        #expect(merged.downloaded == (preserveDownloadState ? existing.downloaded : incomingDownloaded))
    }

    @Test(arguments: [nil, "stored-lock"] as [String?], [nil, "incoming-lock"] as [String?])
    func remoteMergeRespectsLockTokenMergePolicy(storedLockToken: String?, incomingLockToken: String?) {
        var existing = SendableItemMetadata.rawRow(ocId: "item")
        existing.lockToken = storedLockToken
        var incoming = existing
        incoming.lockToken = incomingLockToken

        let cases: [(policy: LockTokenMergePolicy, expected: String?)] = [
            (.preserveLocal, storedLockToken),
            (.useIncoming, incomingLockToken),
            (.clear, nil)
        ]
        for (policy, expected) in cases {
            let merged = existing.mergingRemoteMetadata(
                incoming, preserveVisitedDirectory: true, preserveDownloadState: true, lock: policy
            )

            #expect(merged.lockToken == expected)
        }
    }

    @Test func thumbnailUrlCorrect() {
        let account =
            Account(user: "user", id: "id", serverUrl: "https://examplecloud.com", password: "bla")
        var item = SendableItemMetadata(ocId: "ec-test", fileName: "test.txt", account: account)
        item.fileId = "test"
        item.hasPreview = true
        let expectedUrl = URL(string: "https://examplecloud.com/index.php/core/preview?fileId=test&x=250.0&y=250.0&a=true")
        #expect(expectedUrl != nil)
        #expect(item.thumbnailUrl(size: .init(width: 250, height: 250)) == expectedUrl)
    }

    @Test func canonicalEquivalentLocationsCompareEqual() {
        let account = Account(user: "user", id: "id", serverUrl: "https://examplecloud.com", password: "bla")
        var nfcItem = SendableItemMetadata(ocId: "nfc", fileName: "pr\u{00EA}t.pdf", account: account)
        var nfdItem = SendableItemMetadata(ocId: "nfd", fileName: "pre\u{0302}t.pdf", account: account)

        nfcItem.serverUrl = account.davFilesUrl
        nfdItem.serverUrl = account.davFilesUrl

        #expect(nfcItem.hasSameLocation(as: nfdItem))
    }

    @Test func differentLocationsDoNotCompareEqual() {
        let account = Account(user: "user", id: "id", serverUrl: "https://examplecloud.com", password: "bla")
        let first = SendableItemMetadata(ocId: "first", fileName: "one.txt", account: account)
        let second = SendableItemMetadata(ocId: "second", fileName: "two.txt", account: account)

        #expect(!first.hasSameLocation(as: second))
    }

    @Test func canonicalEquivalentServerUrlsCompareEqual() {
        let account = Account(user: "user", id: "id", serverUrl: "https://examplecloud.com", password: "bla")
        var nfcItem = SendableItemMetadata(ocId: "nfc", fileName: "file.txt", account: account)
        var nfdItem = SendableItemMetadata(ocId: "nfd", fileName: "file.txt", account: account)
        nfcItem.serverUrl = "\(account.davFilesUrl)/pr\u{00EA}t"
        nfdItem.serverUrl = "\(account.davFilesUrl)/pre\u{0302}t"

        #expect(nfcItem.hasSameLocation(as: nfdItem))
    }

    @Test func canonicalEquivalentRemotePathsCompareEqual() {
        let account = Account(user: "user", id: "id", serverUrl: "https://examplecloud.com", password: "bla")
        var item = SendableItemMetadata(ocId: "item", fileName: "pr\u{00EA}t.pdf", account: account)
        item.serverUrl = account.davFilesUrl

        #expect(item.hasSameRemotePath(as: "\(account.davFilesUrl)/pre\u{0302}t.pdf"))
    }

    @Test func canonicalEquivalentRemotePathsIdentifyDescendants() {
        let account = Account(user: "user", id: "id", serverUrl: "https://examplecloud.com", password: "bla")
        var item = SendableItemMetadata(ocId: "item", fileName: "document.txt", account: account)
        item.serverUrl = "\(account.davFilesUrl)/pre\u{0302}t"

        #expect(item.isDescendant(of: "\(account.davFilesUrl)/pr\u{00EA}t"))
    }
}
