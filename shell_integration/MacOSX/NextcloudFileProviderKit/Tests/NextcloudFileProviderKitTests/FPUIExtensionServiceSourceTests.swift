//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing

struct FPUIExtensionServiceSourceTests {
    enum ItemLocation: CaseIterable {
        case files
        case fileWithLeadingCombiningMark
        case filesRoot
        case filesRootWithStoredPath
        case trash
    }

    @Test(arguments: ItemLocation.allCases)
    func itemServerPathReturnsOnlyPathsUnderTheFilesRoot(location: ItemLocation) async throws {
        let account = DatabaseTestSuites.account
        let domain = NSFileProviderDomain(identifier: .init(UUID().uuidString), displayName: "Item path test")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = try FilesDatabaseManager(
            account: account,
            databaseDirectory: directory,
            fileProviderDomainIdentifier: domain.identifier,
            log: FileProviderLogMock()
        )
        let provider = FileProviderExtension(domain: domain)
        defer { provider.invalidate() }
        try #require(provider.publishDatabaseManager(manager, generation: provider.setupGeneration))

        let isFilesRoot = location == .filesRoot || location == .filesRootWithStoredPath
        let identifier: NSFileProviderItemIdentifier = isFilesRoot ? .rootContainer : .init("report")
        let parentURL: String
        let fileName: String
        let expectedPath: String?
        switch location {
            case .files:
                parentURL = account.davFilesUrl + "/Team"
                fileName = "Report #1?.txt"
                expectedPath = "/Team/Report #1?.txt"
            case .fileWithLeadingCombiningMark:
                parentURL = account.davFilesUrl
                fileName = "\u{0301}Report.txt"
                expectedPath = "/" + fileName
            case .filesRoot:
                parentURL = account.davFilesUrl
                fileName = "/"
                expectedPath = "/"
            case .filesRootWithStoredPath:
                parentURL = account.davFilesUrl + "/Team"
                fileName = "/"
                expectedPath = "/Team/"
            case .trash:
                parentURL = account.trashUrl
                fileName = "Report.txt.d123"
                expectedPath = nil
        }

        var item = DatabaseTestSuites.makeFile(
            ocId: identifier.rawValue,
            fileName: fileName,
            serverUrl: parentURL,
            account: account
        )
        item.directory = isFilesRoot
        manager.addItemMetadata(item)
        try #require(manager.itemMetadata(identifier) != nil)

        let path = await FPUIExtensionServiceSource(fpExtension: provider).itemServerPath(identifier: identifier)
        #expect(path.map { $0 as String } == expectedPath)
    }
}
