//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

///
/// A sync folder of the desktop client that shared files can be sent to.
///
/// Decoded from the client's `targets.json`, written by `ShareExtensionInbox::writeTargets()`
/// in src/gui/macOS/shareextensioninbox.cpp.
///
struct ShareTarget: Codable, Hashable, Identifiable {
    /// Alias of the sync folder in the client.
    let id: String
    /// Account display name, for example "alice@cloud.example.com".
    let account: String
    /// Local path of the sync folder as the client shows it, for example "Nextcloud".
    let folder: String
    /// Server folder the sync folder is connected to, for example "/" or "/Uploads".
    let remotePath: String
    /// Whether the server lets the client create a public link without a password.
    let canCreateLink: Bool

    var displayName: String {
        remotePath == "/" ? folder : "\(folder) (\(remotePath))"
    }
}
