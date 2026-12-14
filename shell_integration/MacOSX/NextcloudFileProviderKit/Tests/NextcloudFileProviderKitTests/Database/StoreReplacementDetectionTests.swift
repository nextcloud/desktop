//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing

///
/// Coverage for telling a domain's metadata database apart from the one it was served from before.
///
/// Serialized because the tests share one defaults suite which they clear.
///
@Suite("Store replacement detection", .serialized)
struct StoreReplacementDetectionTests {
    static let suiteName = "com.nextcloud.NextcloudFileProviderKitTests.StoreReplacementDetectionTests"

    let defaults: UserDefaults
    let directory: URL
    let domain = NSFileProviderDomainIdentifier("replaced-\(UUID().uuidString)")

    init() throws {
        defaults = try #require(UserDefaults(suiteName: Self.suiteName))
        defaults.removePersistentDomain(forName: Self.suiteName)
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("StoreReplacementDetectionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    var databaseURL: URL {
        directory.appendingPathComponent(domain.rawValue).appendingPathExtension(DatabaseSchema.fileExtension)
    }

    var domainDefaults: FileProviderDomainDefaults {
        FileProviderDomainDefaults(identifier: domain, log: FileProviderLogMock(), defaults: defaults)
    }

    func openManager() throws -> FilesDatabaseManager {
        try FilesDatabaseManager(account: DatabaseTestSuites.account, databaseDirectory: directory, fileProviderDomainIdentifier: domain, log: FileProviderLogMock(), defaults: defaults)
    }

    func deleteDatabaseFiles() throws {
        for path in [databaseURL.path, databaseURL.path + "-wal", databaseURL.path + "-shm"] where FileManager.default.fileExists(atPath: path) {
            try FileManager.default.removeItem(atPath: path)
        }
    }

    @Test func firstOpenIsNoReplacementAndRecordsTheIdentity() throws {
        let manager = try openManager()

        #expect(manager.storeWasReplaced == false)
        #expect(domainDefaults.lastSeenStoreIdentity == manager.storeIdentity)
    }

    @Test func reopeningTheSameFileIsNoReplacement() throws {
        let earlier = try openManager()
        earlier.checkpointForShutdown()

        let reopened = try openManager()

        #expect(reopened.storeIdentity == earlier.storeIdentity)
        #expect(reopened.storeWasReplaced == false)
    }

    @Test func aDeletedFileIsAReplacement() throws {
        let earlier = try openManager()
        earlier.checkpointForShutdown()
        try deleteDatabaseFiles()

        let replacement = try openManager()

        #expect(replacement.storeIdentity != earlier.storeIdentity)
        #expect(replacement.storeWasReplaced)
        #expect(replacement.replacedStoreIdentity == earlier.storeIdentity)
        #expect(domainDefaults.lastSeenStoreIdentity == replacement.storeIdentity)
    }

    @Test func aCorruptFileSetAsideIsAReplacement() throws {
        let earlier = try openManager()
        earlier.checkpointForShutdown()
        try Data((0 ..< 8192).map { _ in UInt8.random(in: 0 ... 255) }).write(to: databaseURL)

        let replacement = try openManager()

        #expect(replacement.storeIdentity != earlier.storeIdentity)
        #expect(replacement.storeWasReplaced)
    }

    @Test func aDowngradeResetIsAReplacement() throws {
        let earlier = try openManager()
        var marker = domainDefaults
        marker.latestSeenDatabaseVersion = StoreVersion.current + 1

        let replacement = try openManager()

        #expect(replacement.storeIdentity != earlier.storeIdentity)
        #expect(replacement.storeWasReplaced)
    }

    @Test func aReplacementIsReportedOnlyOnce() throws {
        _ = try openManager()
        try deleteDatabaseFiles()
        let replacement = try openManager()
        replacement.checkpointForShutdown()

        let reopened = try openManager()

        #expect(replacement.storeWasReplaced)
        #expect(reopened.storeWasReplaced == false)
    }

    @Test func aReplacementIsReportedAgainAfterAFailedReimportRequest() throws {
        let earlier = try openManager()
        try deleteDatabaseFiles()
        let replacement = try openManager()
        replacement.checkpointForShutdown()

        replacement.reportReplacementAgainOnNextOpen()
        let reopened = try openManager()

        #expect(reopened.storeWasReplaced)
        #expect(reopened.replacedStoreIdentity == earlier.storeIdentity)
    }

    @Test func reportingAgainWithoutAReplacementChangesNothing() throws {
        let manager = try openManager()
        manager.checkpointForShutdown()

        manager.reportReplacementAgainOnNextOpen()

        #expect(domainDefaults.lastSeenStoreIdentity == manager.storeIdentity)
        #expect(try openManager().storeWasReplaced == false)
    }

    @Test func lostDefaultsAreNoReplacement() throws {
        _ = try openManager()
        try deleteDatabaseFiles()
        defaults.removePersistentDomain(forName: Self.suiteName)

        let replacement = try openManager()

        #expect(replacement.storeWasReplaced == false)
        #expect(domainDefaults.lastSeenStoreIdentity == replacement.storeIdentity)
    }

    @Test func aMigratedVersionOneStoreIsNoReplacement() throws {
        let fixture = try DatabaseTestSuites.ItemIdentifierMigrationTests()
        try fixture.makeVersionOneStore(rows: [("file", "file.txt", false, 1, nil)])
        var recorded = FileProviderDomainDefaults(identifier: fixture.domain, log: FileProviderLogMock(), defaults: DatabaseTestSuites.defaults)
        recorded.lastSeenStoreIdentity = "version-one"

        let manager = try fixture.openManager()

        #expect(manager.storeIdentity == "version-one")
        #expect(manager.storeWasReplaced == false)
    }
}
