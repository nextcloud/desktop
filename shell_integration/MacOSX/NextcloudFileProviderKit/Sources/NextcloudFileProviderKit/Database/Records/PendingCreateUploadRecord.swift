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
}
