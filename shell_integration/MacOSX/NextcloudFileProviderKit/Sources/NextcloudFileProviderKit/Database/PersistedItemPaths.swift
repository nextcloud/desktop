//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation

/// Both columns use `files:` and `trash:` to identify the DAV root. The column
/// determines how to expand the location. `serverUrl` gets the full URL and
/// `path` gets the decoded parent path without the origin, with a trailing slash
/// as returned by NextcloudKit.
struct PersistedItemPaths {
    static let filesParent = "filesParent:"

    let serverUrl: String
    let userId: String

    private var filesParentURL: String {
        let root = Account.remoteURL(forStoredDAVLocation: "files:", serverUrl: serverUrl, userId: userId)
        return String(root.dropLast(userId.count + 1))
    }

    private var installationPath: String {
        URL(string: serverUrl)?.path ?? ""
    }

    func storedParent(for url: String, fileName: String? = nil) -> String {
        guard !serverUrl.isEmpty, !userId.isEmpty else { return url }
        let location = Account.storedDAVLocation(for: url, serverUrl: serverUrl, userId: userId)
        if location == url,
           fileName == nil || fileName == userId,
           Account.storedDAVLocation(for: url + "/" + userId, serverUrl: serverUrl, userId: userId) == "files:"
        {
            return Self.filesParent
        }

        return location
    }

    func parentURL(for location: String) -> String {
        if location == Self.filesParent {
            return filesParentURL
        }

        return Account.remoteURL(forStoredDAVLocation: location, serverUrl: serverUrl, userId: userId)
    }

    func storedPath(for path: String) -> String {
        let slash = UInt8(ascii: "/")
        guard path.utf8.first == slash else { return path }
        guard let url = URL(string: serverUrl), let scheme = url.scheme, let host = url.host else { return path }

        // NextcloudKit already decoded the path. Add the origin without reinterpreting any characters.
        let port = url.port.map { ":\($0)" } ?? ""
        let absolutePath = "\(scheme)://\(host)\(port)" + path
        if path.utf8.last == slash,
           storedParent(for: String(decoding: absolutePath.utf8.dropLast(), as: UTF8.self)) == Self.filesParent
        {
            return Self.filesParent
        }
        let location = storedParent(for: absolutePath)
        return location == absolutePath ? path : location
    }

    func path(for location: String) -> String {
        if location == Self.filesParent {
            return installationPath + Account.webDavFilesUrlSuffix
        }

        return Account.remoteURL(forStoredDAVLocation: location, serverUrl: installationPath, userId: userId)
    }

    /// Builds the metadata `path` from the full URL of the containing folder.
    /// For a listing entry such as `/remote.php/dav/files/alice/Team%20Docs/report.pdf`,
    /// NextcloudKit puts `/remote.php/dav/files/alice/Team Docs/` in `path` and
    /// stores `report.pdf` separately as the filename.
    ///
    /// A local lock file has no listing entry. Its caller already has the full
    /// folder URL with the folder name as plain text. This method drops the
    /// scheme, host, and port, keeps the folder name as given, and adds the
    /// trailing slash so `path` can use the same DAV root prefixes as `serverUrl`.
    /// Returns an empty string if the folder cannot be matched to the account's DAV roots.
    func ncKitPath(forParentURL url: String) -> String {
        let location = storedParent(for: url + "/")
        return Self.isManagedParent(location) ? path(for: location) : ""
    }

    static func forMetadata(_ metadata: any ItemMetadata) -> Self {
        if !metadata.urlBase.isEmpty, !metadata.userId.isEmpty {
            return Self(serverUrl: metadata.urlBase, userId: metadata.userId)
        }

        if let identity = legacySyntheticIdentity(ocId: metadata.ocId, account: metadata.account, parentURL: metadata.serverUrl) {
            return Self(serverUrl: identity.serverUrl, userId: identity.userId)
        }
        return Self(serverUrl: metadata.urlBase, userId: metadata.userId)
    }

    static func isManagedParent(_ location: String) -> Bool {
        Account.isStoredDAVLocation(location) || location == filesParent
    }

    /// Legacy synthetic containers did not fill in the server URL or backend user ID fields.
    static func legacySyntheticIdentity(ocId: String, account: String, parentURL: String) -> (serverUrl: String, userId: String)? {
        let isRoot = ocId == NSFileProviderItemIdentifier.rootContainer.rawValue
        guard isRoot || ocId == NSFileProviderItemIdentifier.trashContainer.rawValue else { return nil }
        let scheme = account.range(of: "://")?.lowerBound ?? account.endIndex
        guard let separator = account[..<scheme].lastIndex(of: " ") else { return nil }

        let serverUrl = String(account[account.index(after: separator)...])
        let suffix = isRoot ? Account.webDavFilesUrlSuffix : Account.webDavTrashUrlSuffix
        guard let dav = parentURL.range(of: suffix, options: .backwards) else { return nil }

        var userId = parentURL[dav.upperBound...]
        if !isRoot {
            guard userId.hasSuffix("/trash") else { return nil }
            userId = userId.dropLast("/trash".count)
        }
        guard !userId.isEmpty, !userId.contains("/") else { return nil }

        let location = Account.storedDAVLocation(for: parentURL, serverUrl: serverUrl, userId: String(userId))
        guard location == (isRoot ? "files:" : "trash:") else { return nil }
        return (serverUrl, String(userId))
    }
}
