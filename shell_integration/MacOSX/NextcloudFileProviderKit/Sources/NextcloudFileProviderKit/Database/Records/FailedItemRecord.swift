//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import GRDB

/// Record of an item whose last create, modify or delete failed, so a restarted extension still reports it. See ``FileProviderExtension/failedItems``.
struct FailedItemRecord: Codable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "failedItem"

    /// The File Provider item identifier, which is the temporary one for an item that never reached the server.
    var itemIdentifier: String
    var relativePath: String
    var fileName: String
    /// Stored translated, so after a language change the old text stays until the item's next failed attempt.
    var reason: String
}
