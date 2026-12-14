//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing

///
/// Coverage for the reimport the extension requests when the metadata database of a domain which mints its own item identifiers was replaced.
///
/// Every launch is an extension and a database manager of their own on the same files and defaults, as after a restart of the process.
///
@Suite("Store reimport")
final class FileProviderExtensionStoreReimportTests {
    private let suiteName = "com.nextcloud.FileProviderExtensionStoreReimportTests.\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let directory: URL
    private let domain = NSFileProviderDomainIdentifier("reimport-\(UUID().uuidString)")

    /// The items below which a reimport was requested, across all launches.
    private var requests = [NSFileProviderItemIdentifier]()

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suiteName))
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileProviderExtensionStoreReimportTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func openManager(identifierSchemeForNewDomain: ItemIdentifierScheme = .uuid) throws -> FilesDatabaseManager {
        try FilesDatabaseManager(
            account: DatabaseTestSuites.account,
            databaseDirectory: directory,
            fileProviderDomainIdentifier: domain,
            log: FileProviderLogMock(),
            defaults: defaults,
            identifierSchemeForNewDomain: identifierSchemeForNewDomain
        )
    }

    private func deleteDatabaseFiles(of manager: FilesDatabaseManager) throws {
        manager.checkpointForShutdown()
        let path = try #require(manager.databaseURL).path

        for path in [path, path + "-wal", path + "-shm"] where FileManager.default.fileExists(atPath: path) {
            try FileManager.default.removeItem(atPath: path)
        }
    }

    ///
    /// Start the extension on the domain's database, as a successful account setup does.
    ///
    /// - Parameter answer: What the system answers to a reimport request, or `nil` to let it stop the extension without an answer.
    ///
    private func launch(answeringWith answer: Result<Void, Error>? = .success(())) throws {
        let manager = try openManager()
        let fileProviderExtension = FileProviderExtension(
            domain: NSFileProviderDomain(identifier: domain, displayName: "Test"),
            ncKit: .shared,
            globalDefaults: defaults
        )
        fileProviderExtension.requestReimport = { [unowned self] identifier, completion in
            requests.append(identifier)

            switch answer {
                case .success: completion(nil)
                case let .failure(error): completion(error)
                case nil: break
            }
        }

        fileProviderExtension.reimportIfIdentifiersWereLost(manager)
        manager.checkpointForShutdown()
    }

    @Test func aReplacedStoreOfAUUIDDomainRequestsOneRootReimport() throws {
        try deleteDatabaseFiles(of: openManager())

        try launch()

        #expect(requests == [.rootContainer])
    }

    @Test func aReplacedStoreOfAnOcIdDomainRequestsNothing() throws {
        try deleteDatabaseFiles(of: openManager(identifierSchemeForNewDomain: .ocId))

        try launch()

        #expect(requests.isEmpty)
    }

    @Test func anUnchangedStoreRequestsNothing() throws {
        try launch()
        try launch()

        #expect(requests.isEmpty)
    }

    @Test func aSuccessfulRequestIsNotMadeAgain() throws {
        try deleteDatabaseFiles(of: openManager())

        try launch()
        try launch()

        #expect(requests == [.rootContainer])
    }

    @Test func aFailedRequestIsMadeAgainOnTheNextLaunch() throws {
        try deleteDatabaseFiles(of: openManager())

        try launch(answeringWith: .failure(NSFileProviderError(.serverUnreachable)))
        try launch()
        try launch()

        #expect(requests == [.rootContainer, .rootContainer])
    }

    @Test func aRequestTheSystemHasNothingForIsNotMadeAgain() throws {
        try deleteDatabaseFiles(of: openManager())

        try launch(answeringWith: .failure(NSFileProviderError(.noSuchItem)))
        try launch()

        #expect(requests == [.rootContainer])
    }

    @Test func aRequestWithoutAnAnswerIsNotMadeAgain() throws {
        try deleteDatabaseFiles(of: openManager())

        try launch(answeringWith: nil)
        try launch()

        #expect(requests == [.rootContainer])
    }

    ///
    /// The system offers the items of a reimport to the extension's `createItem`, so the options must reach the matching.
    ///
    /// The account has no session in `NextcloudKit`, so every server request fails and only the stored row can answer.
    ///
    @Test func theExtensionAdoptsAReimportedItemFromItsStoredRow() async throws {
        let account = Account(user: "reimport-\(UUID().uuidString)", id: "reimport", serverUrl: "https://example.invalid", password: "password")
        let manager = DatabaseTestSuites.makeManager(account: account, identifierScheme: .uuid)
        var stored = DatabaseTestSuites.makeFile(ocId: "file", fileName: "file.txt", account: account)
        stored.itemIdentifier = "stored"
        try manager.insertForTesting(stored)
        let fileProviderExtension = FileProviderExtension(domain: NSFileProviderDomain(identifier: domain, displayName: "Test"), ncKit: .shared, globalDefaults: defaults)
        defer { fileProviderExtension.invalidate() }
        fileProviderExtension.ncAccount = account
        fileProviderExtension.ignoredFiles = IgnoredFilesMatcher(ignoreList: [], log: FileProviderLogMock())
        fileProviderExtension.dbManager = manager
        let template = MockFileProviderItem(identifier: NSFileProviderItemIdentifier("system-\(UUID().uuidString)"), filename: "file.txt", isUploaded: false)

        let (identifier, error) = await withCheckedContinuation { (continuation: CheckedContinuation<(String?, Error?), Never>) in
            _ = fileProviderExtension.createItem(basedOn: template, fields: [], contents: nil, options: .mayAlreadyExist, request: NSFileProviderRequest()) { item, _, _, error in
                continuation.resume(returning: (item?.itemIdentifier.rawValue, error))
            }
        }

        #expect(error == nil)
        #expect(identifier == "stored")
    }
}
