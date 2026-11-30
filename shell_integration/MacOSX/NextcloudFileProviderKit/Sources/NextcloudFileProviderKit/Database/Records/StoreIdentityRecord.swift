//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB

/// The row that identifies this database. The identifier changes when the database switches DAV accounts.
struct StoreIdentityRecord: Codable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "storeIdentity"

    var id = 1
    var identity: String
    /// The JSON-encoded login and DAV root details saved at the last successful account setup.
    var accountBinding: Data?

    /// Record the domain's DAV account and invalidate results derived from the previous DAV root.
    /// Item paths already omit that root, so the new manager can use them without rewriting them.
    /// Live replacement interrupts transfers even when only the credentials change.
    static func updateDatabaseForCurrentDAVAccount(
        _ account: Account,
        interruptActiveTransfers: Bool = false,
        in db: Database
    ) throws -> String {
        var store = try fetchOne(db) ?? StoreIdentityRecord(identity: UUID().uuidString)
        let currentAccount = account.davAccountIdentity
        let previousAccount = store.accountBinding
            .flatMap { try? JSONDecoder().decode([String].self, from: $0) }
            .flatMap(DAVAccountIdentity.init(serializedFields:))
        let bindingMatches = previousAccount?.matchesByteForByte(currentAccount) == true
        let changedDAVAccount = !bindingMatches && store.accountBinding != nil

        if interruptActiveTransfers || changedDAVAccount {
            try ItemMetadataRecord
                .filter(ItemMetadataRecord.hasActiveTransfer)
                .updateAll(db, ItemMetadataRecord.interruptedTransferAssignments)
        }

        guard !bindingMatches else { return store.identity }

        if changedDAVAccount {
            // A URL-only change points to the same Nextcloud instance.
            if previousAccount?.matchesUser(currentAccount) != true {
                let lockToken = ItemMetadataRecord.Columns.lockToken
                try ItemMetadataRecord.filter(lockToken != nil).updateAll(db, lockToken.set(to: nil))
            }
            // Old changes may contain deletions inferred using the previous DAV base.
            _ = try ChangeDeliveryItemRecord.deleteAll(db)
            _ = try ChangeDeliverySessionRecord.deleteAll(db)
            store.identity = UUID().uuidString
        }

        store.accountBinding = try JSONEncoder().encode(currentAccount.serializedFields)
        try store.upsert(db)
        return store.identity
    }
}
