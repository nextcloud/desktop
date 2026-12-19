//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import GRDB

extension FilesDatabaseManager {
    /// The stored failed items, or none when the database cannot be read.
    func failedItems() -> [NSFileProviderItemIdentifier: ItemFailureReporter.Failure] {
        let records = read("Could not read failed items.") { db in try FailedItemRecord.fetchAll(db) } ?? []
        return Dictionary(records.map {
            (NSFileProviderItemIdentifier($0.itemIdentifier), ItemFailureReporter.Failure(relativePath: $0.relativePath, fileName: $0.fileName, reason: $0.reason))
        }) { first, _ in first }
    }

    /// Stores or replaces the failure of `itemIdentifier`.
    @discardableResult
    func storeFailedItem(_ failure: ItemFailureReporter.Failure, of itemIdentifier: NSFileProviderItemIdentifier) -> Bool {
        write("Could not store failed item.", [.item: itemIdentifier]) { db in
            try FailedItemRecord(itemIdentifier: itemIdentifier.rawValue, relativePath: failure.relativePath, fileName: failure.fileName, reason: failure.reason).upsert(db)
            return true
        } ?? false
    }

    /// Removes the stored failures of `itemIdentifiers`; identifiers without one are ignored.
    @discardableResult
    func removeFailedItems(_ itemIdentifiers: some Collection<NSFileProviderItemIdentifier>) -> Bool {
        write("Could not remove failed items.", [.name: "\(itemIdentifiers.count) items"]) { db in
            for chunk in itemIdentifiers.map(\.rawValue).chunked(into: Self.inClauseChunkSize) {
                _ = try FailedItemRecord.deleteAll(db, keys: chunk)
            }
            return true
        } ?? false
    }
}
