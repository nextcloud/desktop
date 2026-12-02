// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB

extension FilesDatabaseManager {
    func pendingCreateUpload(itemIdentifier: String) -> PendingCreateUploadRecord? {
        read("Could not read the pending create upload.", [.item: itemIdentifier]) { db in
            try PendingCreateUploadRecord
                .filter(sql: "account = ? AND itemIdentifier = ?", arguments: [account.ncKitAccount, itemIdentifier])
                .fetchOne(db)
        } ?? nil
    }

    func pendingCreateUploadAttemptIdentifiers() -> [String] {
        read("Could not list pending create uploads.", [.account: account.ncKitAccount]) { db in
            try PendingCreateUploadRecord
                .filter(Column("account") == account.ncKitAccount)
                .select(Column("attemptIdentifier"), as: String.self)
                .fetchAll(db)
        } ?? []
    }

    func discardPendingCreateUploads(attemptIdentifiers: [String]) {
        write("Could not discard acknowledged create uploads.", [.account: account.ncKitAccount]) { db in
            for identifiers in attemptIdentifiers.chunked(into: Self.inClauseChunkSize) {
                _ = try PendingCreateUploadRecord
                    .filter(Column("account") == account.ncKitAccount && identifiers.contains(Column("attemptIdentifier")))
                    .deleteAll(db)
            }
        }
    }

    func recordPendingCreateUpload(
        _ attempt: PendingCreateUploadRecord,
        replacing previous: PendingCreateUploadRecord? = nil
    ) -> Bool {
        write("Could not record the pending create upload.", [.item: attempt.itemIdentifier]) { db in
            let current = try PendingCreateUploadRecord
                .filter(sql: "account = ? AND itemIdentifier = ?", arguments: [attempt.account, attempt.itemIdentifier])
                .fetchOne(db)
            guard current?.attemptIdentifier == previous?.attemptIdentifier else {
                return false
            }
            try attempt.upsert(db)
            return true
        } ?? false
    }

    func discardPendingCreateUpload(_ attempt: PendingCreateUploadRecord) {
        write("Could not discard the pending create upload.", [.item: attempt.itemIdentifier]) { db in
            _ = try PendingCreateUploadRecord.filter(Column("attemptIdentifier") == attempt.attemptIdentifier).deleteAll(db)
        }
    }

    func saveCreatedFile(_ metadata: SendableItemMetadata, attempt: PendingCreateUploadRecord?) -> Bool {
        write("Could not save the created file.", [.item: metadata.ocId]) { db in
            if let attempt {
                let removed = try PendingCreateUploadRecord
                    .filter(Column("attemptIdentifier") == attempt.attemptIdentifier)
                    .deleteAll(db)
                guard removed == 1 else { return false }
            }
            try insertItemMetadata(metadata, in: db)
            return true
        } ?? false
    }
}
