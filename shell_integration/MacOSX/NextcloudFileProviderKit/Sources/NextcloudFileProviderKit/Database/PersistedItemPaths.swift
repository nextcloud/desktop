//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation

/// Translates persisted DAV locations without changing the URLs and SDK paths exposed to callers.
struct PersistedItemPaths {
    static let filesParent = "filesParent:"
    static let filesParentPath = "filesParentPath:"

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
        let location = Account.storedDAVLocation(for: url, serverUrl: serverUrl, userId: userId)
        if location == url,
           !serverUrl.isEmpty,
           !userId.isEmpty,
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
        guard !path.isEmpty else { return path }

        if path.hasPrefix("/") {
            let relative: String
            if let url = URL(string: serverUrl), let scheme = url.scheme, let host = url.host {
                // The SDK path is the decoded DAV href without its origin.
                let port = url.port.map { ":\($0)" } ?? ""
                let absolutePath = "\(scheme)://\(host)\(port)" + path
                if path.hasSuffix("/"), storedParent(for: String(absolutePath.dropLast())) == Self.filesParent {
                    return Self.filesParentPath
                }
                relative = Account.storedDAVLocation(for: absolutePath, serverUrl: serverUrl, userId: userId)
            } else {
                relative = Account.storedDAVLocation(for: path, serverUrl: installationPath, userId: userId)
            }
            if relative.hasPrefix("files:") {
                return "filesPath:" + relative.dropFirst("files:".count)
            }
            if relative.hasPrefix("trash:") {
                return "trashPath:" + relative.dropFirst("trash:".count)
            }
        }

        return storedParent(for: path)
    }

    func path(for location: String) -> String {
        if location == Self.filesParentPath {
            return installationPath + Account.webDavFilesUrlSuffix
        }

        if location.hasPrefix("filesPath:") {
            return installationPath + Account.webDavFilesUrlSuffix + userId + location.dropFirst("filesPath:".count)
        }
        if location.hasPrefix("trashPath:") {
            return installationPath + Account.webDavTrashUrlSuffix + userId + "/trash" + location.dropFirst("trashPath:".count)
        }

        return parentURL(for: location)
    }

    static func forMetadata(_ metadata: any ItemMetadata, domainAccount: Account?) -> Self? {
        if let domainAccount, metadata.account != domainAccount.ncKitAccount {
            return nil
        }
        if !metadata.urlBase.isEmpty, !metadata.userId.isEmpty {
            return Self(serverUrl: metadata.urlBase, userId: metadata.userId)
        }

        if let domainAccount {
            let paths = Self(serverUrl: domainAccount.serverUrl, userId: domainAccount.id)
            if isManagedParent(paths.storedParent(for: metadata.serverUrl, fileName: metadata.fileName)) {
                return paths
            }
        }
        if let identity = legacySyntheticIdentity(ocId: metadata.ocId, account: metadata.account, parentURL: metadata.serverUrl) {
            return Self(serverUrl: identity.serverUrl, userId: identity.userId)
        }
        return nil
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
