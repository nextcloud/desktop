//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing

extension DatabaseTestSuites {
    ///
    /// Coverage for deciding once per domain how it identifies its items: only a domain without any history mints its own identifiers.
    ///
    @Suite("Item identifier scheme")
    struct ItemIdentifierSchemeTests {
        let directory: URL
        let domain = NSFileProviderDomainIdentifier("scheme-\(UUID().uuidString)")

        init() throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ItemIdentifierSchemeTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        var domainDefaults: FileProviderDomainDefaults {
            FileProviderDomainDefaults(identifier: domain, log: FileProviderLogMock(), defaults: DatabaseTestSuites.defaults)
        }

        func open(_ schemeForNewDomain: ItemIdentifierScheme = .ocId) throws -> FilesDatabaseManager {
            try FilesDatabaseManager(
                account: DatabaseTestSuites.account,
                databaseDirectory: directory,
                fileProviderDomainIdentifier: domain,
                log: FileProviderLogMock(),
                defaults: DatabaseTestSuites.defaults,
                identifierSchemeForNewDomain: schemeForNewDomain
            )
        }

        @Test func aDomainWithoutHistoryTakesTheRequestedSchemeForGood() throws {
            #expect(try open(.uuid).identifierScheme == .uuid)
            #expect(domainDefaults.itemIdentifierScheme == .uuid)
            #expect(try open(.ocId).identifierScheme == .uuid, "The scheme is decided once.")
        }

        @Test func aNewDomainIsIdentifiedByOcIdUnlessToldOtherwise() throws {
            #expect(try open().identifierScheme == .ocId)
        }

        @Test(arguments: ["sqlite", "sqlite.unreadable-2026-12-09T10:00:00Z", "realm.imported"])
        func filesOfAnEarlierStoreShowAnExistingDomain(suffix: String) throws {
            FileManager.default.createFile(atPath: directory.appendingPathComponent(domain.rawValue + "." + suffix).path, contents: nil)

            #expect(try open(.uuid).identifierScheme == .ocId)
            #expect(domainDefaults.itemIdentifierScheme == .ocId)
        }

        @Test func aRecordedStoreVersionShowsAnExistingDomain() throws {
            var defaults = domainDefaults
            defaults.latestSeenDatabaseVersion = 1

            #expect(try open(.uuid).identifierScheme == .ocId)
        }

        @Test func aRecordedExtensionVersionShowsAnExistingDomain() throws {
            var defaults = domainDefaults
            defaults.lastSeenExtensionVersion = "35.0.0"

            #expect(try open(.uuid).identifierScheme == .ocId)
        }

        @Test func withoutARecordedSchemeRowsWithOwnIdentifiersShowAMintingDomain() throws {
            var row = DatabaseTestSuites.makeFile(ocId: "file", fileName: "file.txt")
            row.itemIdentifier = "minted"
            try open(.uuid).insertForTesting(row)
            var defaults = domainDefaults
            defaults.itemIdentifierScheme = nil

            #expect(try open(.ocId).identifierScheme == .uuid)
            #expect(domainDefaults.itemIdentifierScheme == .uuid)
        }

        @Test func withoutARecordedSchemeRowsIdentifiedByOcIdShowAnOcIdDomain() throws {
            try open(.ocId).insertForTesting(DatabaseTestSuites.makeFile(ocId: "file", fileName: "file.txt"))
            var defaults = domainDefaults
            defaults.itemIdentifierScheme = nil

            #expect(try open(.uuid).identifierScheme == .ocId)
        }
    }
}
