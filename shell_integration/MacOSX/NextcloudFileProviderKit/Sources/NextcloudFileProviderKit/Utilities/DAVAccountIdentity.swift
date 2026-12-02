//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

/// The login, server URL and backend user ID used for Finder setup retries.
/// Realm import needs these fields to identify the previous account's DAV roots even after
/// its Keychain password is deleted or replaced.
struct DAVAccountIdentity: Equatable, Sendable {
    let username: String
    let serverBaseURL: String
    let backendUserID: String

    /// NextcloudKit's key combines the login and server URL. The WebDAV files URL uses the backend user ID.
    var accountKey: String {
        Account.ncKitAccountString(from: username, serverUrl: serverBaseURL)
    }

    var serializedFields: [String] {
        [username, serverBaseURL, backendUserID]
    }

    init(username: String, serverBaseURL: String, backendUserID: String) {
        self.username = username
        self.serverBaseURL = serverBaseURL
        self.backendUserID = backendUserID
    }

    init?(serializedFields: [String]) {
        guard serializedFields.count == 3 else { return nil }
        self.init(
            username: serializedFields[0],
            serverBaseURL: serializedFields[1],
            backendUserID: serializedFields[2]
        )
    }

    /// A backend user ID is scoped to one login on a given server instance.
    func matchesUser(_ other: Self) -> Bool {
        username.utf8.elementsEqual(other.username.utf8)
            && backendUserID.utf8.elementsEqual(other.backendUserID.utf8)
    }

    /// Match the server URL and backend user recorded in item metadata.
    func matchesDAVLocation(of metadata: SendableItemMetadata) -> Bool {
        serverBaseURL.utf8.elementsEqual(metadata.urlBase.utf8)
            && backendUserID.utf8.elementsEqual(metadata.userId.utf8)
    }

    /// Compare the configured login and DAV location byte for byte.
    func matchesByteForByte(_ other: Self) -> Bool {
        matchesUser(other) && serverBaseURL.utf8.elementsEqual(other.serverBaseURL.utf8)
    }
}
