//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

/// A directory verified at the path of cached descendants but not yet seen in the paged listing.
struct PendingDirectoryMount: Codable, Sendable {
    let name: String
    let fileId: String
    var skippedNames = Set<String>()
}
