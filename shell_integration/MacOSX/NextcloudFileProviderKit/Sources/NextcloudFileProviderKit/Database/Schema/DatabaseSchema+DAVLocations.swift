//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB

extension DatabaseSchema {
    /// Migrate absolute addresses using each row's original account.
    static func migrateDAVLocations(in db: Database) throws {
        let selectItems = "SELECT ocId, account, serverUrl, fileName, path, urlBase, userId FROM itemMetadata"
        let batchSize = FilesDatabaseManager.inClauseChunkSize
        let update = try db.cachedStatement(sql: """
        UPDATE itemMetadata
        SET serverUrl = ?, normalizedServerUrl = ?, path = ?, urlBase = ?, user = coalesce(?, user), userId = ?
        WHERE ocId = ?
        """)

        // Close each read cursor before updating its rows, and keep only one batch in memory.
        var rows = try Row.fetchAll(db, sql: selectItems + " ORDER BY ocId LIMIT ?", arguments: [batchSize])
        while let last = rows.last {
            for row in rows {
                try migrateDAVLocation(row, update: update)
            }
            let lastId: String = try last.decode(forColumn: "ocId")
            rows = try Row.fetchAll(
                db,
                sql: selectItems + " WHERE ocId > ? ORDER BY ocId LIMIT ?",
                arguments: [lastId, batchSize]
            )
        }

        let selectSnapshots = "SELECT * FROM changeDeliveryItem"
        var snapshots = try ChangeDeliveryItemRecord.fetchAll(
            db,
            sql: selectSnapshots + " ORDER BY sessionId, sequence LIMIT ?",
            arguments: [batchSize]
        )
        while let last = snapshots.last {
            for var snapshot in snapshots {
                if let converted = try ChangeDeliveryItemRecord.migrateMetadata(snapshot.metadataData) {
                    snapshot.metadataData = converted
                    try snapshot.update(db)
                }
            }
            snapshots = try ChangeDeliveryItemRecord.fetchAll(
                db,
                sql: selectSnapshots + " WHERE (sessionId, sequence) > (?, ?) ORDER BY sessionId, sequence LIMIT ?",
                arguments: [last.sessionId, last.sequence, batchSize]
            )
        }
    }

    private static func migrateDAVLocation(_ row: Row, update: Statement) throws {
        let ocId: String = try row.decode(forColumn: "ocId")
        let account: String = try row.decode(forColumn: "account")
        let parentURL: String = try row.decode(forColumn: "serverUrl")
        let fileName: String = try row.decode(forColumn: "fileName")
        let path: String = try row.decode(forColumn: "path")
        var serverUrl: String = try row.decode(forColumn: "urlBase")
        var userId: String = try row.decode(forColumn: "userId")
        var username: String?
        if serverUrl.isEmpty,
           userId.isEmpty,
           let identity = PersistedItemPaths.legacySyntheticIdentity(ocId: ocId, account: account, parentURL: parentURL)
        {
            serverUrl = identity.serverUrl
            userId = identity.userId
            username = String(account.dropLast(serverUrl.count + 1))
        }

        let paths = PersistedItemPaths(serverUrl: serverUrl, userId: userId)
        let location = paths.storedParent(for: parentURL, fileName: fileName)
        let storedPath = paths.storedPath(for: path)
        if location != parentURL || storedPath != path {
            try update.execute(arguments: [
                location,
                location.precomposedStringWithCanonicalMapping,
                storedPath,
                serverUrl,
                username,
                userId,
                ocId
            ])
        }
    }
}
