//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing

extension DatabaseTestSuites {
    ///
    /// Coverage for opening a store written with version 1 of the schema, which keyed items by `ocId`, with a build which keys them by item identifier.
    ///
    @Suite("Item identifier migration")
    struct ItemIdentifierMigrationTests {
        typealias VersionOneRow = (ocId: String, fileName: String, deleted: Bool, revision: Int64, reportedRevision: Int64?)

        let directory: URL
        let domain = NSFileProviderDomainIdentifier("migrated-\(UUID().uuidString)")

        init() throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ItemIdentifierMigrationTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        var databaseURL: URL {
            directory.appendingPathComponent(domain.rawValue).appendingPathExtension(DatabaseSchema.fileExtension)
        }

        /// Write a store as `v1_initial` created it, with the given rows and exclusion markers, and record it as store version 1.
        func makeVersionOneStore(rows: [VersionOneRow], excluded: [String] = []) throws {
            let queue = try DatabaseQueue(path: databaseURL.path)
            try DatabaseSchema.migrator.migrate(queue, upTo: "v1_initial")

            try queue.write { db in
                let serverUrl = DatabaseTestSuites.account.davFilesUrl

                for row in rows {
                    try db.execute(
                        sql: """
                        INSERT INTO itemMetadata (ocId, fileName, serverUrl, normalizedFileName, normalizedServerUrl, deleted, creationDate, date, syncTime, trashbinDeletionTime, uploadDate, revision, reportedRevision)
                        VALUES (?, ?, ?, ?, ?, ?, 0, 0, 0, 0, 0, ?, ?)
                        """,
                        arguments: [row.ocId, row.fileName, serverUrl, row.fileName, serverUrl, row.deleted, row.revision, row.reportedRevision]
                    )
                }

                for ocId in excluded {
                    try db.execute(sql: "INSERT INTO excludedFromSyncItem (ocId) VALUES (?)", arguments: [ocId])
                }

                try db.execute(sql: "INSERT INTO storeIdentity (id, identity) VALUES (1, 'version-one')")
                try db.execute(sql: "PRAGMA user_version = 1")
            }

            try queue.close()
            var domainDefaults = FileProviderDomainDefaults(identifier: domain, log: FileProviderLogMock(), defaults: DatabaseTestSuites.defaults)
            domainDefaults.latestSeenDatabaseVersion = 1
        }

        func openManager() throws -> FilesDatabaseManager {
            try FilesDatabaseManager(
                account: DatabaseTestSuites.account,
                databaseDirectory: directory,
                fileProviderDomainIdentifier: domain,
                log: FileProviderLogMock(),
                defaults: DatabaseTestSuites.defaults
            )
        }

        @Test func everyRowKeepsItsOcIdAsItemIdentifier() throws {
            try makeVersionOneStore(rows: [
                ("file", "file.txt", false, 1, nil),
                ("gone", "gone.txt", true, 1, nil)
            ])

            let manager = try openManager()

            let keys = try manager.writer.read { db in
                try Row.fetchAll(db, sql: "SELECT itemIdentifier, ocId FROM itemMetadata ORDER BY ocId").map { [$0["itemIdentifier"] as String, $0["ocId"] as String] }
            }
            #expect(keys == [["file", "file"], ["gone", "gone"]])
            #expect(manager.itemMetadata(ocId: "file")?.fileName == "file.txt")
            #expect(manager.itemMetadata(ocId: "gone")?.deleted == true)
            #expect(manager.storeIdentity == "version-one", "The store is migrated, not replaced.")
            #expect(try manager.writer.read { db in try Int.fetchOne(db, sql: "PRAGMA user_version") } == StoreVersion.current)
            #expect(FileProviderDomainDefaults(identifier: domain, log: FileProviderLogMock(), defaults: DatabaseTestSuites.defaults).latestSeenDatabaseVersion == StoreVersion.current)
        }

        @Test func revisionMarksSurviveAndTheTriggerFollowsTheNewKey() throws {
            try makeVersionOneStore(rows: [
                ("reported", "reported.txt", false, 5, 5),
                ("pending", "pending.txt", false, 3, nil)
            ])

            let manager = try openManager()

            let reported = try #require(manager.revisionsForTesting(ocId: "reported"))
            #expect(reported.current == 5 && reported.reported == 5)

            try manager.writer.write { db in
                try db.execute(sql: "UPDATE itemMetadata SET etag = 'changed' WHERE itemIdentifier = 'pending'")
            }

            let pending = try #require(manager.revisionsForTesting(ocId: "pending"))
            #expect(pending.current == 4 && pending.reported == nil)
            let untouched = try #require(manager.revisionsForTesting(ocId: "reported"))
            #expect(untouched.current == 5, "Only the written row is a new revision.")
        }

        @Test func exclusionMarkersSurvive() throws {
            try makeVersionOneStore(rows: [("excluded", "excluded.txt", false, 1, nil)], excluded: ["excluded"])

            let manager = try openManager()

            #expect(try manager.excludedFromSyncMarkerExists(itemIdentifier: "excluded"))
            #expect(manager.removeExcludedFromSyncMarker(itemIdentifier: "excluded"))
            #expect(try !manager.excludedFromSyncMarkerExists(itemIdentifier: "excluded"))
        }

        @Test func severalRowsMayShareAnOcId() throws {
            try makeVersionOneStore(rows: [("shared", "first.txt", false, 1, nil)])
            let manager = try openManager()

            var second = DatabaseTestSuites.makeFile(ocId: "shared", fileName: "second.txt")
            second.itemIdentifier = "second-mount"
            try manager.insertForTesting(second)

            let count = try manager.writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM itemMetadata WHERE ocId = 'shared'") }
            #expect(count == 2)
        }

        @Test func aFailedMigrationLeavesTheVersionOneStoreInPlace() throws {
            try makeVersionOneStore(rows: [("kept", "kept.txt", false, 1, nil)])
            let blocker = try DatabaseQueue(path: databaseURL.path)
            try blocker.write { db in try db.execute(sql: "CREATE TABLE itemMetadata_v2 (blocker INTEGER)") }
            try blocker.close()

            #expect(throws: FilesDatabaseManager.OpenError.self) { try openManager() }

            let reopened = try DatabaseQueue(path: databaseURL.path)
            let version = try reopened.read { db in try Int.fetchOne(db, sql: "PRAGMA user_version") }
            let rows = try reopened.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM itemMetadata WHERE ocId = 'kept'") }
            #expect(version == 1)
            #expect(rows == 1)
        }
    }
}
