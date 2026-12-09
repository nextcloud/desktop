//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB

/// The single row naming the database file: a random identity minted when the file is first opened.
struct StoreIdentityRecord: Codable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "storeIdentity"

    var id = 1
    var identity: String

    private struct RebindRequiresStopping: Error {}

    /// Scope both persisted paths and outstanding sync anchors to this domain account.
    static func bind(to account: Account, in db: Database, allowDAVRebind: Bool = true) throws -> String {
        let identity = try ensure(in: db)
        let binding = try JSONEncoder().encode([
            account.ncKitAccount,
            account.serverUrl,
            account.id
        ])
        let previous = try Data.fetchOne(db, sql: "SELECT accountBinding FROM storeIdentity WHERE id = 1")
        if previous == binding {
            return identity
        }

        guard allowDAVRebind || previous == nil else { throw RebindRequiresStopping() }

        try db.execute(
            sql: """
            UPDATE itemMetadata
            SET account = ?, urlBase = ?, user = ?,
                fileName = CASE WHEN serverUrl = 'filesParent:' THEN ? ELSE fileName END,
                fileNameView = CASE WHEN serverUrl = 'filesParent:' THEN ? ELSE fileNameView END,
                normalizedFileName = CASE WHEN serverUrl = 'filesParent:' THEN ? ELSE normalizedFileName END,
                userId = ?
            WHERE (serverUrl IN ('files:', 'trash:', 'filesParent:') OR serverUrl GLOB 'files:/*' OR serverUrl GLOB 'trash:/*')
                AND (account <> ? OR urlBase <> ? OR user <> ? OR userId <> ?)
            """,
            arguments: [
                account.ncKitAccount,
                account.serverUrl,
                account.username,
                account.id,
                account.id,
                account.id.precomposedStringWithCanonicalMapping,
                account.id,
                account.ncKitAccount,
                account.serverUrl,
                account.username,
                account.id
            ]
        )
        let reboundRows = db.changesCount > 0
        let reboundDelivery = if previous == nil, !reboundRows {
            try hasDeliveryForDifferentAccount(account, in: db)
        } else {
            false
        }

        guard allowDAVRebind || (!reboundRows && !reboundDelivery) else { throw RebindRequiresStopping() }

        if let previous {
            let previousBinding = try JSONDecoder().decode([String].self, from: previous)
            guard previousBinding.count == 3 else {
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid stored DAV account binding."))
            }
            try PendingCreateUploadRecord.rebase(
                fromAccount: previousBinding[0],
                serverUrl: previousBinding[1],
                userId: previousBinding[2],
                to: account,
                in: db
            )
        }

        var boundIdentity = identity
        if previous != nil || reboundRows || reboundDelivery {
            // Old changes may contain deletions inferred using the previous DAV base.
            _ = try ChangeDeliveryItemRecord.deleteAll(db)
            _ = try ChangeDeliverySessionRecord.deleteAll(db)
            boundIdentity = UUID().uuidString
        }

        try db.execute(
            sql: "UPDATE storeIdentity SET accountBinding = ?, identity = ? WHERE id = 1",
            arguments: [binding, boundIdentity]
        )
        return boundIdentity
    }

    private static func hasDeliveryForDifferentAccount(_ account: Account, in db: Database) throws -> Bool {
        let snapshots = try ChangeDeliveryItemRecord.fetchCursor(db)
        let decoder = JSONDecoder()
        while let snapshot = try snapshots.next() {
            guard let metadata = try? decoder.decode(SendableItemMetadata.self, from: snapshot.metadataData) else { continue }
            let managed = PersistedItemPaths.isManagedParent(metadata.serverUrl)
            if snapshot.deleted, !managed, !account.ownsDAVReadURL(metadata.serverUrl) {
                return true
            }
            let differentAccount = !metadata.account.utf8.elementsEqual(account.ncKitAccount.utf8)
                || !metadata.urlBase.utf8.elementsEqual(account.serverUrl.utf8)
                || !metadata.userId.utf8.elementsEqual(account.id.utf8)
            if managed || snapshot.deleted, differentAccount {
                return true
            }
        }
        return false
    }

    /// The file's identity, minting one when the row is missing.
    static func ensure(in db: Database) throws -> String {
        if let record = try fetchOne(db) {
            return record.identity
        }

        let record = StoreIdentityRecord(identity: UUID().uuidString)
        try record.insert(db)
        return record.identity
    }
}
