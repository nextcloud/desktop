//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB
@testable import NextcloudFileProviderKit
import NextcloudKit
import os
import Testing

extension DatabaseTestSuites {
    ///
    /// Coverage for the lock state and raw-location lookups of ``FilesDatabaseManager``.
    ///
    @Suite("Locks")
    struct FilesDatabaseManagerLockTests {
        let manager = DatabaseTestSuites.makeManager()
        let parentUrl = DatabaseTestSuites.account.davFilesUrl + "/Documents"

        private func makeLock(token: String = "token", etag: String? = nil) -> NKLock {
            NKLock(
                owner: "alice",
                ownerEditor: "text",
                ownerType: .app,
                ownerDisplayName: "Alice",
                time: Date(timeIntervalSince1970: 1_700_000_000),
                timeOut: Date(timeIntervalSince1970: 1_700_003_600),
                token: token,
                etag: etag
            )
        }

        private func seed(ocId: String = "doc", fileName: String = "Report.docx", etag: String = "etag-1", deleted: Bool = false) -> SendableItemMetadata {
            var metadata = DatabaseTestSuites.makeFile(ocId: ocId, fileName: fileName, serverUrl: parentUrl)
            metadata.etag = etag
            metadata.deleted = deleted
            metadata.syncTime = Date(timeIntervalSince1970: 0)
            manager.addItemMetadata(metadata)
            return metadata
        }

        @Test func applyingALockStoresEveryLockFieldAndStampsTheSyncTime() throws {
            _ = seed()

            #expect(try manager.applyLock(makeLock(), rawServerUrl: parentUrl, rawFileName: "Report.docx"))

            let stored = try #require(manager.itemMetadata(ocId: "doc"))
            #expect(stored.lock)
            #expect(stored.lockOwner == "alice")
            #expect(stored.lockOwnerDisplayName == "Alice")
            #expect(stored.lockOwnerEditor == "text")
            #expect(stored.lockOwnerType == NKLockType.app.rawValue)
            #expect(stored.lockTime == Date(timeIntervalSince1970: 1_700_000_000))
            #expect(stored.lockTimeOut == Date(timeIntervalSince1970: 1_700_003_600))
            #expect(stored.lockToken == "token")
            #expect(stored.syncTime > Date(timeIntervalSince1970: 0))
        }

        @Test func applyingALockWithAnEtagKeepsTheKnownContentVersion() throws {
            _ = seed(etag: "etag-1")

            #expect(try manager.applyLock(makeLock(etag: "etag-2"), rawServerUrl: parentUrl, rawFileName: "Report.docx"))
            var stored = try #require(manager.itemMetadata(ocId: "doc"))
            #expect(stored.etag == "etag-2")
            #expect(stored.fileProviderContentVersion == "etag-1")

            #expect(try manager.applyLock(makeLock(etag: "etag-3"), rawServerUrl: parentUrl, rawFileName: "Report.docx"))
            stored = try #require(manager.itemMetadata(ocId: "doc"))
            #expect(stored.etag == "etag-3")
            #expect(stored.fileProviderContentVersion == "etag-1", "The content version File Provider already knows survives further lock responses.")
        }

        @Test func applyingALockWithoutAnEtagLeavesTheEtagAlone() throws {
            _ = seed(etag: "etag-1")

            #expect(try manager.applyLock(makeLock(), rawServerUrl: parentUrl, rawFileName: "Report.docx"))

            let stored = try #require(manager.itemMetadata(ocId: "doc"))
            #expect(stored.etag == "etag-1")
            #expect(stored.fileProviderContentVersion == nil)
        }

        @Test func applyingALockToAnUnknownLocationReportsFalse() throws {
            _ = seed()

            #expect(try manager.applyLock(makeLock(), rawServerUrl: parentUrl, rawFileName: "Other.docx") == false)
            #expect(try manager.applyLock(makeLock(), rawServerUrl: parentUrl + "/Sub", rawFileName: "Report.docx") == false)
            #expect(manager.itemMetadata(ocId: "doc")?.lock == false)
        }

        @Test func clearingALockRemovesTheLockFieldsAndStampsTheSyncTime() throws {
            _ = seed()
            #expect(try manager.applyLock(makeLock(), rawServerUrl: parentUrl, rawFileName: "Report.docx"))
            let locked = try #require(manager.itemMetadata(ocId: "doc"))
            manager.markReported([locked])

            #expect(try manager.clearLock(rawServerUrl: parentUrl, rawFileName: "Report.docx"))

            let stored = try #require(manager.itemMetadata(ocId: "doc"))
            #expect(stored.lock == false)
            #expect(stored.lockOwner == nil)
            #expect(stored.lockOwnerDisplayName == nil)
            #expect(stored.lockOwnerEditor == nil)
            #expect(stored.lockOwnerType == nil)
            #expect(stored.lockTime == nil)
            #expect(stored.lockTimeOut == nil)
            #expect(stored.lockToken == nil)
            #expect(stored.syncTime > locked.syncTime, "The unlock reaches the system only through the working-set derivation, so it must look newer than the reported state.")
            #expect(!manager.isReportedForTesting(ocId: "doc"))
        }

        @Test func clearingALockAtAnUnknownLocationReportsFalse() throws {
            #expect(try manager.clearLock(rawServerUrl: parentUrl, rawFileName: "Report.docx") == false)
        }

        @Test(arguments: [
            ("Cafe\u{0301}", "Report.docx"),
            ("Projects", "Re\u{0301}sume\u{0301}.docx")
        ])
        func updatingALockRequiresAByteExactLocation(folder: String, fileName: String) throws {
            let serverUrl = parentUrl + "/" + folder
            let file = DatabaseTestSuites.makeFile(ocId: "nfd", fileName: fileName, serverUrl: serverUrl)
            try manager.insertForTesting(file, normalizedServerUrl: serverUrl, normalizedFileName: fileName)

            let equivalentUrl = serverUrl.precomposedStringWithCanonicalMapping
            let equivalentName = fileName.precomposedStringWithCanonicalMapping
            #expect(manager.repairPersistedLogicalAddresses().repaired == 1)
            #expect(manager.itemMetadata(account: file.account, locatedAtRemoteUrl: file.remotePath())?.ocId == file.ocId)
            #expect(manager.itemMetadata(rawServerUrl: serverUrl, rawFileName: fileName)?.ocId == file.ocId)
            #expect(manager.itemMetadata(rawServerUrl: equivalentUrl, rawFileName: equivalentName) == nil)

            #expect(try manager.applyLock(makeLock(), rawServerUrl: equivalentUrl, rawFileName: equivalentName) == false)
            #expect(manager.itemMetadata(ocId: file.ocId)?.lock == false)
            try #require(try manager.applyLock(makeLock(), rawServerUrl: serverUrl, rawFileName: fileName))
            #expect(try manager.clearLock(rawServerUrl: equivalentUrl, rawFileName: equivalentName) == false)
            #expect(manager.itemMetadata(ocId: file.ocId)?.lock == true)
            #expect(try manager.clearLock(rawServerUrl: serverUrl, rawFileName: fileName))
            #expect(manager.itemMetadata(ocId: file.ocId)?.lock == false)
        }

        @Test func rawLocationLookupComparesTheStoredBytesWithoutNormalization() {
            let decomposed = "Re\u{0301}sume\u{0301}.docx"
            let precomposed = decomposed.precomposedStringWithCanonicalMapping
            _ = seed(ocId: "nfd", fileName: decomposed)

            #expect(manager.itemMetadata(rawServerUrl: parentUrl, rawFileName: decomposed)?.ocId == "nfd")
            #expect(manager.itemMetadata(rawServerUrl: parentUrl, rawFileName: precomposed) == nil)
            #expect(manager.itemMetadata(rawServerUrl: parentUrl, rawFileName: "report.docx") == nil)
        }

        @Test func rawLocationLookupReturnsDeletedItems() {
            _ = seed(ocId: "gone", fileName: "Old.docx", deleted: true)

            #expect(manager.itemMetadata(rawServerUrl: parentUrl, rawFileName: "Old.docx")?.deleted == true)
        }

        @Test func applyingALockUsesTheLocationIndex() throws {
            _ = seed()
            let lookupSQL = OSAllocatedUnfairLock<String?>(initialState: nil)
            manager.writer.writeWithoutTransaction { db in
                db.trace { event in
                    if case let .statement(statement) = event, statement.sql.hasPrefix(#"SELECT * FROM "itemMetadata" WHERE"#) {
                        let sql = statement.expandedSQL
                        lookupSQL.withLock { $0 = sql }
                    }
                }
            }
            defer { manager.writer.writeWithoutTransaction { $0.trace(options: []) } }

            try #require(try manager.applyLock(makeLock(), rawServerUrl: parentUrl, rawFileName: "Report.docx"))
            let sql = try #require(lookupSQL.withLock { $0 })
            let plan = try manager.writer.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql)
                    .map { $0["detail"] as String }
                    .joined(separator: " | ")
            }
            #expect(plan.contains("itemMetadata_on_location"), "Plan: \(plan)")
            #expect(!plan.contains("SCAN itemMetadata"), "Plan: \(plan)")
        }
    }
}
