// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB

struct PendingCreateUploadRecord: Codable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "pendingCreateUpload"

    let account: String
    let itemIdentifier: String
    let remotePath: String
    let checksum: String
    let baseOcId: String?
    let baseEtag: String?
    let attemptIdentifier: String
    let startedAt: TimeInterval

    init(
        account: String,
        itemIdentifier: String,
        remotePath: String,
        checksum: String,
        baseOcId: String? = nil,
        baseEtag: String? = nil
    ) {
        self.account = account
        self.itemIdentifier = itemIdentifier
        self.remotePath = remotePath
        self.checksum = checksum
        self.baseOcId = baseOcId
        self.baseEtag = baseEtag
        attemptIdentifier = UUID().uuidString
        startedAt = Date().timeIntervalSince1970
    }

    /// Keep recovery proof for an acknowledged or ambiguous create when its DAV root moves.
    static func rebase(fromAccount previousAccount: String, serverUrl: String, userId: String, to account: Account, in db: Database) throws {
        let attempts = try filter(Column("account") == previousAccount).fetchAll(db)
        for attempt in attempts {
            let location = Account.storedDAVLocation(for: attempt.remotePath, serverUrl: serverUrl, userId: userId)
            guard location != attempt.remotePath,
                  location.hasPrefix("files:/"),
                  !Account.isFilesRootLocation(location)
            else { continue }

            let destination = Account.remoteURL(forStoredDAVLocation: location, serverUrl: account.serverUrl, userId: account.id)
            // A destination account may already hold proof for this identifier. Keep both attempts in that case.
            try db.execute(
                sql: "UPDATE OR IGNORE pendingCreateUpload SET account = ?, remotePath = ? WHERE attemptIdentifier = ?",
                arguments: [account.ncKitAccount, destination, attempt.attemptIdentifier]
            )
        }
    }
}
