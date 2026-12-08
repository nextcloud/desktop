//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import CryptoKit
import Foundation
import GRDB
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import os
import Testing

extension DatabaseTestSuites {
    ///
    /// Coverage for the schema the migrator creates and the query plans it supports.
    ///
    @Suite("Schema")
    struct DatabaseSchemaTests {
        let manager = DatabaseTestSuites.makeManager()

        @Test func migratorCreatesEveryTable() throws {
            let tables = try manager.writer.read { db in
                try DatabaseSchema.tableNames.map { try db.tableExists($0) }
            }

            #expect(!tables.contains(false))
            #expect(DatabaseSchema.tableNames.count == 9)
        }

        @Test func theSchemaIsPinned() throws {
            let schema = try manager.writer.read { db in
                var lines: [String] = []

                for table in try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'grdb_%' ORDER BY name") {
                    for column in try db.columns(in: table) {
                        lines.append("\(table).\(column.name) \(column.type) notNull=\(column.isNotNull) default=\(column.defaultValueSQL ?? "-") primaryKey=\(column.primaryKeyIndex)")
                    }

                    for index in try db.indexes(on: table).sorted(by: { $0.name < $1.name }) {
                        lines.append("\(table) index \(index.name) on \(index.columns) unique=\(index.isUnique)")
                    }
                }

                for trigger in try Row.fetchAll(db, sql: "SELECT name, sql FROM sqlite_master WHERE type = 'trigger' ORDER BY name") {
                    lines.append("trigger \(trigger["name"] as String): \(trigger["sql"] as String)")
                }

                return lines.joined(separator: "\n")
            }
            let digest = SHA256.hash(data: Data(schema.utf8)).map { String(format: "%02x", $0) }.joined()

            // A change of the schema changes this digest; update the expectation with it.
            #expect(digest == "9d10e57f46aaeb26816539bf02100ca398f6191f375f10432ab6b876ae284759", "Schema:\n\(schema)")
        }

        @Test func reopeningAnExistingDatabaseKeepsItsRows() throws {
            let directory = try #require(manager.databaseURL).deletingLastPathComponent()
            let domain = try #require(manager.databaseURL).deletingPathExtension().lastPathComponent
            manager.addItemMetadata(DatabaseTestSuites.makeFile(ocId: "kept", fileName: "kept.txt"))

            let reopened = try FilesDatabaseManager(
                account: DatabaseTestSuites.account,
                databaseDirectory: directory,
                fileProviderDomainIdentifier: .init(domain),
                log: FileProviderLogMock()
            )

            #expect(reopened.itemMetadata(ocId: "kept")?.fileName == "kept.txt")
            #expect(reopened.storeIdentity == manager.storeIdentity)
            let version = try reopened.writer.read { db in try Int.fetchOne(db, sql: "PRAGMA user_version") }
            #expect(version == StoreVersion.current)
        }

        @Test(arguments: [false, true])
        func migratingV1PreservesAnyCreateUploadJournal(legacyJournalExists: Bool) throws {
            let database = try DatabaseQueue()
            try DatabaseSchema.migrator.migrate(database, upTo: "v1_initial")
            #expect(try database.read { db in try !db.tableExists(PendingCreateUploadRecord.databaseTableName) })

            if legacyJournalExists {
                try database.write { db in
                    try db.execute(sql: """
                    CREATE TABLE pendingCreateUpload (
                        account TEXT NOT NULL,
                        itemIdentifier TEXT NOT NULL,
                        remotePath TEXT NOT NULL,
                        checksum TEXT NOT NULL,
                        attemptIdentifier TEXT NOT NULL UNIQUE,
                        startedAt DOUBLE NOT NULL,
                        PRIMARY KEY(account, itemIdentifier)
                    )
                    """)
                    try db.execute(sql: """
                    INSERT INTO pendingCreateUpload VALUES ('account', 'template', '/file.txt', 'checksum', 'attempt', 100)
                    """)
                }
            }

            try DatabaseSchema.migrator.migrate(database)
            let rows = try database.read { db in
                try PendingCreateUploadRecord.fetchAll(db)
            }
            #expect(rows.count == (legacyJournalExists ? 1 : 0))
            if legacyJournalExists {
                let row = try #require(rows.first)
                #expect(row.checksum == "checksum")
                #expect(row.attemptIdentifier == "attempt")
                #expect(row.baseOcId == nil)
                #expect(row.baseEtag == nil)
            }
        }

        @Test func oldPendingCreateUploadSurvivesReopeningAndRejectsStaleChanges() throws {
            let account = DatabaseTestSuites.account
            let attempt = PendingCreateUploadRecord(
                account: account.ncKitAccount,
                itemIdentifier: "template-id",
                remotePath: account.davFilesUrl + "/file.txt",
                checksum: "SHA256:" + String(repeating: "a", count: 64)
            )
            try #require(manager.recordPendingCreateUpload(attempt))
            try markCreateAttemptAsOld(attempt)
            #expect(manager.pendingCreateUpload(itemIdentifier: attempt.itemIdentifier)?.attemptIdentifier == attempt.attemptIdentifier)
            let unrelatedAttempt = makePendingCreateAttempt(for: "other-item")
            try #require(manager.recordPendingCreateUpload(unrelatedAttempt))

            let databaseURL = try #require(manager.databaseURL)
            let reopened = try FilesDatabaseManager(
                account: account,
                databaseDirectory: databaseURL.deletingLastPathComponent(),
                fileProviderDomainIdentifier: .init(databaseURL.deletingPathExtension().lastPathComponent),
                log: FileProviderLogMock(),
                defaults: DatabaseTestSuites.defaults
            )
            let persisted = try #require(reopened.pendingCreateUpload(itemIdentifier: attempt.itemIdentifier))
            #expect(persisted.attemptIdentifier == attempt.attemptIdentifier)
            #expect(persisted.remotePath == attempt.remotePath)
            #expect(persisted.checksum == attempt.checksum)
            #expect(reopened.pendingCreateUpload(itemIdentifier: unrelatedAttempt.itemIdentifier)?.attemptIdentifier == unrelatedAttempt.attemptIdentifier)
            #expect(reopened.itemMetadata(ocId: attempt.itemIdentifier) == nil)

            let newer = PendingCreateUploadRecord(
                account: account.ncKitAccount,
                itemIdentifier: attempt.itemIdentifier,
                remotePath: account.davFilesUrl + "/renamed.txt",
                checksum: "SHA256:" + String(repeating: "b", count: 64),
                baseOcId: "original",
                baseEtag: "original-etag"
            )
            #expect(!reopened.recordPendingCreateUpload(newer))
            try #require(reopened.recordPendingCreateUpload(newer, replacing: attempt))
            let newerPersisted = try #require(manager.pendingCreateUpload(itemIdentifier: attempt.itemIdentifier))
            #expect(newerPersisted.checksum == newer.checksum)
            #expect(newerPersisted.baseOcId == "original")
            #expect(newerPersisted.baseEtag == "original-etag")
            #expect(!manager.recordPendingCreateUpload(newer, replacing: attempt))
            try #require(manager.recordPendingCreateUpload(attempt, replacing: newer))
            #expect(reopened.pendingCreateUpload(itemIdentifier: attempt.itemIdentifier)?.attemptIdentifier == attempt.attemptIdentifier)
            try #require(reopened.recordPendingCreateUpload(newer, replacing: attempt))
            manager.discardPendingCreateUpload(attempt)
            #expect(reopened.pendingCreateUpload(itemIdentifier: attempt.itemIdentifier)?.attemptIdentifier == newer.attemptIdentifier)

            let originalFile = DatabaseTestSuites.makeFile(ocId: "original", fileName: "file.txt")
            #expect(!manager.saveCreatedFile(originalFile, attempt: attempt))
            #expect(manager.itemMetadata(ocId: originalFile.ocId) == nil)
            #expect(reopened.pendingCreateUpload(itemIdentifier: attempt.itemIdentifier)?.attemptIdentifier == newer.attemptIdentifier)

            let renamedFile = DatabaseTestSuites.makeFile(ocId: "renamed", fileName: "renamed.txt")
            #expect(reopened.saveCreatedFile(renamedFile, attempt: newer))
            #expect(manager.itemMetadata(ocId: renamedFile.ocId)?.fileName == "renamed.txt")
            #expect(manager.pendingCreateUpload(itemIdentifier: attempt.itemIdentifier) == nil)
        }

        @Test(arguments: [false, true], [false, true])
        func createBarrierRemovesOnlyUnchangedSnapshotAfterSuccess(fails: Bool, finishedAttemptIsOld: Bool) throws {
            let (cleanup, barriers) = makeCreateUploadJournalCleanup()
            defer { cleanup.invalidate() }
            let finishedAttempt = makePendingCreateAttempt(for: "finished-item")
            let oldAttempt = makePendingCreateAttempt(for: "edited-item")
            let foreignAttempt = makePendingCreateAttempt(for: "foreign-item", account: "other-account")
            try #require(manager.recordPendingCreateUpload(finishedAttempt))
            if finishedAttemptIsOld {
                try markCreateAttemptAsOld(finishedAttempt)
            }
            try #require(manager.recordPendingCreateUpload(oldAttempt))
            try manager.writer.write { db in
                try foreignAttempt.insert(db)
            }

            cleanup.setDatabase(manager)
            cleanup.schedule()
            let completeBarrier = try #require(barriers.withLock { $0.first })

            let editedAttempt = makePendingCreateAttempt(for: oldAttempt.itemIdentifier)
            try #require(manager.recordPendingCreateUpload(editedAttempt, replacing: oldAttempt))
            let newAttempt = makePendingCreateAttempt(for: "new-item")
            try #require(manager.recordPendingCreateUpload(newAttempt))
            completeBarrier(fails ? URLError(.notConnectedToInternet) : nil)

            let remainingAttempts = try manager.writer.read { db in
                try Set(PendingCreateUploadRecord.fetchAll(db).map(\.attemptIdentifier))
            }
            var expectedAttempts = Set([editedAttempt, newAttempt, foreignAttempt].map(\.attemptIdentifier))
            if fails {
                expectedAttempts.insert(finishedAttempt.attemptIdentifier)
            }
            #expect(remainingAttempts == expectedAttempts)
        }

        @Test(arguments: [false, true])
        func createStartedDuringBarrierDefersCleanupUntilAnotherSuccess(finishesBeforeReply: Bool) throws {
            let (cleanup, barriers) = makeCreateUploadJournalCleanup()
            defer { cleanup.invalidate() }
            let attempt = makePendingCreateAttempt(for: "pending-item")
            try #require(manager.recordPendingCreateUpload(attempt))

            cleanup.setDatabase(manager)
            cleanup.schedule()
            let firstBarrier = try #require(barriers.withLock { $0.first })
            cleanup.createStarted()
            if finishesBeforeReply {
                cleanup.createFinished()
            }
            #expect(barriers.withLock { $0.count } == 1)
            firstBarrier(nil)

            #expect(manager.pendingCreateUpload(itemIdentifier: attempt.itemIdentifier)?.attemptIdentifier == attempt.attemptIdentifier)
            if !finishesBeforeReply {
                #expect(barriers.withLock { $0.count } == 1)
                cleanup.createFinished()
            }
            #expect(barriers.withLock { $0.count } == 2)
            let secondBarrier = try #require(barriers.withLock { $0.last })
            secondBarrier(nil)

            #expect(manager.pendingCreateUpload(itemIdentifier: attempt.itemIdentifier) == nil)
        }

        @Test(arguments: [false, true])
        func createBarrierFromOldDatabaseCannotRemoveAttempts(invalidate: Bool) throws {
            let (cleanup, barriers) = makeCreateUploadJournalCleanup()
            defer { cleanup.invalidate() }
            let attempt = makePendingCreateAttempt(for: "pending-item")
            try #require(manager.recordPendingCreateUpload(attempt))
            cleanup.setDatabase(manager)
            cleanup.schedule()
            let oldBarrier = try #require(barriers.withLock { $0.first })

            if invalidate {
                cleanup.invalidate()
            } else {
                cleanup.setDatabase(DatabaseTestSuites.makeManager())
            }
            oldBarrier(nil)

            #expect(manager.pendingCreateUpload(itemIdentifier: attempt.itemIdentifier)?.attemptIdentifier == attempt.attemptIdentifier)
        }

        private typealias BarrierCompletion = @Sendable ((any Error)?) -> Void

        private func makeCreateUploadJournalCleanup() -> (CreateUploadJournalCleanup, OSAllocatedUnfairLock<[BarrierCompletion]>) {
            let barriers = OSAllocatedUnfairLock(initialState: [BarrierCompletion]())
            let cleanup = CreateUploadJournalCleanup { completion in
                barriers.withLock { $0.append(completion) }
            }
            return (cleanup, barriers)
        }

        private func makePendingCreateAttempt(for itemIdentifier: String, account: String = DatabaseTestSuites.account.ncKitAccount) -> PendingCreateUploadRecord {
            PendingCreateUploadRecord(
                account: account,
                itemIdentifier: itemIdentifier,
                remotePath: DatabaseTestSuites.account.davFilesUrl + "/\(itemIdentifier).txt",
                checksum: "SHA256:" + String(repeating: "a", count: 64)
            )
        }

        private func markCreateAttemptAsOld(_ attempt: PendingCreateUploadRecord) throws {
            try manager.writer.write { db in
                try db.execute(
                    sql: "UPDATE pendingCreateUpload SET startedAt = 1 WHERE attemptIdentifier = ?",
                    arguments: [attempt.attemptIdentifier]
                )
            }
        }

        @Test func failedCreateMetadataWriteKeepsTheJournal() throws {
            let account = DatabaseTestSuites.account
            let attempt = PendingCreateUploadRecord(
                account: account.ncKitAccount,
                itemIdentifier: "template-id",
                remotePath: account.davFilesUrl + "/file.txt",
                checksum: "SHA256:" + String(repeating: "a", count: 64)
            )
            try #require(manager.recordPendingCreateUpload(attempt))
            try manager.breakTableForTesting(ItemMetadataRecord.databaseTableName)

            let file = DatabaseTestSuites.makeFile(ocId: "file-id", fileName: "file.txt")
            #expect(!manager.saveCreatedFile(file, attempt: attempt))
            #expect(manager.pendingCreateUpload(itemIdentifier: attempt.itemIdentifier)?.attemptIdentifier == attempt.attemptIdentifier)
        }

        @Test func openingAVersionTwoStoreAddsTheBundleBaseAndKeepsItsRows() throws {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("DatabaseSchemaTests-v2-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let domain = "version-two-store"
            let url = directory.appendingPathComponent(domain).appendingPathExtension(DatabaseSchema.fileExtension)
            let versionTwo = try DatabasePool(path: url.path)
            try DatabaseSchema.migrator.migrate(versionTwo, upTo: "v2_pendingCreateUpload")
            try versionTwo.write { db in
                try ItemMetadataRecord(DatabaseTestSuites.makeFile(ocId: "kept", fileName: "kept.txt")).insert(db)
                try db.execute(sql: "PRAGMA user_version = 2")
            }
            try versionTwo.close()

            let reopened = try FilesDatabaseManager(
                account: DatabaseTestSuites.account,
                databaseDirectory: directory,
                fileProviderDomainIdentifier: .init(domain),
                log: FileProviderLogMock(),
                defaults: DatabaseTestSuites.defaults
            )

            #expect(reopened.itemMetadata(ocId: "kept")?.fileName == "kept.txt")
            #expect(reopened.setBundleSyncBaseEntry(ocId: "kept", path: "Index.zip", entry: ("etag", false, 5, 1_700_000_000), durability: .full))
            #expect(reopened.bundleSyncBase(ocId: "kept")?["Index.zip"]?.etag == "etag")
            let version = try reopened.writer.read { db in try Int.fetchOne(db, sql: "PRAGMA user_version") }
            #expect(version == StoreVersion.current)
        }

        @Test func removingABundleEntryRemovesExactlyItsSubtree() {
            for path in ["", "Data", "Data/x", "Data/x/y", "Data0", "DataX", "Index.zip"] {
                #expect(manager.setBundleSyncBaseEntry(ocId: "bundle", path: path, entry: ("", true, 0, 0)))
            }

            #expect(manager.setBundleSyncBaseEntry(ocId: "other", path: "Data", entry: ("", true, 0, 0)))
            #expect(manager.removeBundleSyncBaseEntries(ocId: "bundle", path: "Data"))

            #expect(Set(manager.bundleSyncBase(ocId: "bundle")?.keys ?? [:].keys) == ["", "Data0", "DataX", "Index.zip"])
            #expect(manager.bundleSyncBase(ocId: "other")?.keys.contains("Data") == true)
        }

        @Test func deletingAnItemRemovesItsBundleBase() {
            manager.addItemMetadata(DatabaseTestSuites.makeFile(ocId: "bundle", fileName: "test.key"))
            #expect(manager.setBundleSyncBaseEntry(ocId: "bundle", path: "", entry: ("version", true, 0, 0)))

            #expect(manager.deleteItemMetadata(ocId: "bundle"))

            #expect(manager.bundleSyncBase(ocId: "bundle")?.isEmpty == true)
        }

        @Test func deletingADirectoryRemovesTheBundleBaseOfItAndOfFoldersBelowIt() {
            var bundle = DatabaseTestSuites.makeFile(ocId: "bundle", fileName: "test.key")
            bundle.directory = true
            var nested = DatabaseTestSuites.makeFile(ocId: "nested", fileName: "Inner.key")
            nested.directory = true
            nested.serverUrl = bundle.serverUrl + "/" + bundle.fileName
            manager.addItemMetadata(bundle)
            manager.addItemMetadata(nested)
            #expect(manager.setBundleSyncBaseEntry(ocId: "bundle", path: "", entry: ("version", true, 0, 0)))
            #expect(manager.setBundleSyncBaseEntry(ocId: "nested", path: "", entry: ("version", true, 0, 0)))

            #expect(manager.deleteDirectoryAndSubdirectoriesMetadata(ocId: "bundle") != nil)

            #expect(manager.bundleSyncBase(ocId: "bundle")?.isEmpty == true)
            #expect(manager.bundleSyncBase(ocId: "nested")?.isEmpty == true)
        }

        @Test func aCorruptDatabaseFileIsSetAsideAndReplaced() throws {
            let url = try #require(manager.databaseURL)
            let directory = url.deletingLastPathComponent()
            let domain = url.deletingPathExtension().lastPathComponent
            manager.checkpointForShutdown()
            try Data((0 ..< 8192).map { _ in UInt8.random(in: 0 ... 255) }).write(to: url)

            let reopened = try FilesDatabaseManager(
                account: DatabaseTestSuites.account,
                databaseDirectory: directory,
                fileProviderDomainIdentifier: .init(domain),
                log: FileProviderLogMock()
            )

            reopened.addItemMetadata(DatabaseTestSuites.makeFile(ocId: "fresh", fileName: "fresh.txt"))
            #expect(reopened.itemMetadata(ocId: "fresh") != nil)
            #expect(reopened.writer is DatabasePool, "The replacement is a file on disk, not an in-memory fallback.")
            #expect(reopened.storeIdentity != manager.storeIdentity, "The replacement expires every anchor of the old file.")
            let setAside = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.contains(".unreadable-") }
            #expect(!setAside.isEmpty)
        }

        @Test func openingInADirectoryNothingCanBeWrittenToThrows() throws {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("DatabaseSchemaTests-readonly-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }

            #expect(throws: FilesDatabaseManager.OpenError.self) {
                try FilesDatabaseManager(
                    account: DatabaseTestSuites.account,
                    databaseDirectory: directory,
                    fileProviderDomainIdentifier: .init("readonly"),
                    log: FileProviderLogMock(),
                    defaults: DatabaseTestSuites.defaults
                )
            }
            #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("readonly.sqlite").path) == false)
        }

        @Test func theRevisionColumnsAreOutsideTheRecord() throws {
            let columns = try manager.writer.read { db in
                try db.columns(in: ItemMetadataRecord.databaseTableName).filter { ["revision", "reportedRevision"].contains($0.name) }
            }

            #expect(columns.map(\.name) == ["revision", "reportedRevision"])
            #expect(columns.map(\.type) == ["INTEGER", "INTEGER"])
            #expect(columns.map(\.isNotNull) == [true, false])
            #expect(!ItemMetadataRecord.Columns.allCases.map(\.rawValue).contains { ["revision", "reportedRevision"].contains($0) }, "The record's upsert must not reset either.")
        }

        @Test func theRevisionTriggerWatchesEveryRecordColumn() throws {
            let sql = try #require(try manager.writer.read { db in
                try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type = 'trigger' AND name = 'itemMetadata_revision'")
            })

            #expect(sql.contains("AFTER UPDATE OF " + ItemMetadataRecord.Columns.allCases.map(\.rawValue).joined(separator: ", ") + " ON"), "SQL: \(sql)")
        }

        @Test func theScannedRemoteStateColumnIsNullableTextOutsideTheRecord() throws {
            let column = try manager.writer.read { db in
                try db.columns(in: ItemMetadataRecord.databaseTableName).first { $0.name == "scannedRemoteState" }
            }

            #expect(try #require(column).type == "TEXT")
            #expect(try #require(column).isNotNull == false)
            #expect(!ItemMetadataRecord.Columns.allCases.map(\.rawValue).contains("scannedRemoteState"), "The record's upsert must not reset the scan's state.")
        }

        @Test func markingUsesThePrimaryKey() throws {
            let plans = try manager.writer.read { db in
                try [FilesDatabaseManager.storedStateSQL, FilesDatabaseManager.markReportedSQL, FilesDatabaseManager.markUnreportedSQL].map { sql in
                    try Row
                        .fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: StatementArguments(sql.filter { $0 == "?" }.map { _ in "x" }))
                        .map { $0["detail"] as String }
                        .joined(separator: " | ")
                }
            }

            for plan in plans {
                #expect(plan.contains("sqlite_autoindex_itemMetadata_1"), "Plan: \(plan)")
                #expect(!plan.contains("SCAN itemMetadata"), "Plan: \(plan)")
            }
        }

        @Test func fileIdLookupsUseTheFileIdIndex() throws {
            let plan = try manager.writer.read { db in
                let statement = try ItemMetadataRecord
                    .filter(["1", "2", "3"].contains(ItemMetadataRecord.Columns.fileId))
                    .makePreparedRequest(db).statement
                return try Row
                    .fetchAll(db, sql: "EXPLAIN QUERY PLAN " + statement.sql, arguments: statement.arguments)
                    .map { $0["detail"] as String }
                    .joined(separator: " | ")
            }

            #expect(plan.contains("itemMetadata_on_fileId"), "Plan: \(plan)")
            #expect(!plan.contains("SCAN itemMetadata"), "Plan: \(plan)")
        }

        @Test func writesSetTheRequestedDurabilityOnTheWriter() throws {
            let row = DatabaseTestSuites.makeFile(ocId: "pinned", fileName: "pinned.txt")

            manager.addItemMetadata(row)
            #expect(try manager.synchronousLevelForTesting() == 2, "Local writes commit with FULL.")

            var changed = row
            changed.etag = "updated-etag"
            let page = try #require(manager.persistPaginatedMetadata(target: nil, children: [changed]))
            #expect(page.count == 1)
            let saved = try #require(page.first)
            #expect(saved.etag == changed.etag)
            #expect(manager.itemMetadata(ocId: row.ocId)?.etag == changed.etag)
            #expect(try manager.synchronousLevelForTesting() == 1, "Server-derived bulk writes commit with NORMAL.")

            _ = try manager.set(keepDownloaded: true, for: saved)
            #expect(try manager.synchronousLevelForTesting() == 2)
            #expect(manager.itemMetadata(ocId: "pinned")?.keepDownloaded == true)
        }

        @Test func locationQueriesUseTheLocationIndex() throws {
            let plans = try manager.writer.read { db in
                try [
                    ItemMetadataRecord.filter(ItemMetadataRecord.hasLocation(serverUrl: "https://a/b", fileName: "c")),
                    ItemMetadataRecord.filter(ItemMetadataRecord.hasServerUrl(equalTo: "https://a/b", includingDescendants: false)),
                    ItemMetadataRecord.filter(ItemMetadataRecord.hasServerUrl(equalTo: "https://a/b", includingDescendants: true))
                ].map { request -> String in
                    let statement = try request.makePreparedRequest(db).statement
                    return try Row
                        .fetchAll(db, sql: "EXPLAIN QUERY PLAN " + statement.sql, arguments: statement.arguments)
                        .map { $0["detail"] as String }
                        .joined(separator: " | ")
                }
            }

            for plan in plans {
                #expect(plan.contains("itemMetadata_on_location"), "Plan: \(plan)")
                #expect(!plan.contains("SCAN itemMetadata"), "Plan: \(plan)")
            }
        }
    }
}
