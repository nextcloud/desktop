//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

let AccountDictUsernameKey = "usernameKey"
let AccountDictIdKey = "idKey"
let AccountDictPasswordKey = "passwordKey"
let AccountDictClientCertificateKey = "clientCertificateKey"
let AccountDictClientKeyKey = "clientKeyKey"
let AccountDictNcKitAccountKey = "ncKitAccountKey"
let AccountDictServerUrlKey = "serverUrlKey"
let AccountDictDavFilesUrlKey = "davFilesUrlKey"
let AccountDictTrashUrlKey = "trashUrlKey"
let AccountDictTrashRestoreUrlKey = "trashRestoreUrlKey"
let AccountDictFileNameKey = "fileNameKey"

///
/// Ephemeral data model which provides account information associated with a file provider domain.
///
public struct Account: CustomStringConvertible, Equatable, Sendable {
    public static let webDavFilesUrlSuffix = "/remote.php/dav/files/"
    public static let webDavTrashUrlSuffix = "/remote.php/dav/trashbin/"

    public let username: String
    public let id: String
    public let password: String

    /// The PEM encoded TLS client certificate and its private key, both empty if the account has none.
    let clientCertificate: String
    let clientKey: String

    public private(set) var ncKitAccount: String
    public let serverUrl: String
    public let davFilesUrl: String
    public let trashUrl: String
    public let trashRestoreUrl: String
    public let fileName: String

    public var description: String {
        ncKitAccount // Custom textual representation to avoid password leakage.
    }

    public static func ncKitAccountString(from username: String, serverUrl: String) -> String {
        username + " " + serverUrl
    }

    public init(user: String, id: String, serverUrl: String, password: String, clientCertificate: String = "", clientKey: String = "") {
        username = user
        self.id = id
        self.password = password
        self.clientCertificate = clientCertificate
        self.clientKey = clientKey
        ncKitAccount = Self.ncKitAccountString(from: user, serverUrl: serverUrl)
        self.serverUrl = serverUrl
        davFilesUrl = serverUrl + Self.webDavFilesUrlSuffix + id
        trashUrl = serverUrl + Self.webDavTrashUrlSuffix + id + "/trash"
        trashRestoreUrl = serverUrl + Self.webDavTrashUrlSuffix + id + "/restore"

        let sanitisedUrl = (URL(string: serverUrl)?.safeFilenameFromURLString() ?? "unknown")
        fileName = sanitise(string: id) + "_" + sanitisedUrl
    }

    /// Returns a copy with the key used to look up the domain's database records and NextcloudKit session.
    /// New domains use their domain identifier. Older domains keep the original login and server URL
    /// as their key so signing in with an alias still finds pending uploads.
    func preservingAccountKey(from config: FileProviderDomainDefaults) -> Account {
        var account = self
        account.ncKitAccount = config.accountKey(for: self) ?? ncKitAccount
        return account
    }

    /// Returns a remote path relative to this account's DAV files root.
    ///
    /// Paths outside the files root, such as trash paths, do not have a sync-relative path.
    public func filesRootRelativePath(for remotePath: String) -> String? {
        filesRootRelativePath(for: remotePath, sourceMetadata: nil)
    }

    func filesRootRelativePath(for remotePath: String, sourceMetadata: SendableItemMetadata?) -> String? {
        guard let root = matchingDAVReadRoot(for: remotePath, roots: [davFilesUrl], sourceMetadata: sourceMetadata) else {
            return nil
        }
        let prefix = (root + "/").utf8
        guard remotePath.utf8.starts(with: prefix) else { return nil }
        return String(decoding: remotePath.utf8.dropFirst(prefix.count), as: UTF8.self)
    }

    func ownsDAVReadURL(_ url: String, sourceMetadata: SendableItemMetadata? = nil) -> Bool {
        matchingDAVReadRoot(for: url, roots: [davFilesUrl, trashUrl], sourceMetadata: sourceMetadata) != nil
    }

    private func matchingDAVReadRoot(for url: String, roots: [String], sourceMetadata: SendableItemMetadata?) -> String? {
        func matches(_ root: String) -> Bool {
            url.utf8.elementsEqual(root.utf8) || url.utf8.starts(with: (root + "/").utf8)
        }

        if let root = roots.first(where: matches) {
            return root
        }

        // A normalized URL can coincide with a previous base. Use the row's account provenance to distinguish them.
        guard let sourceMetadata,
              sourceMetadata.urlBase.utf8.elementsEqual(serverUrl.utf8),
              sourceMetadata.userId.utf8.elementsEqual(id.utf8)
        else {
            return nil
        }

        return roots.lazy.flatMap { davResponseForms(of: $0) }.first(where: matches)
    }

    /// Match a parsed DAV path against the configured request URL while checking the row's provenance.
    func matchesDAVResponsePath(_ responsePath: String, to requestPath: String, sourceMetadata: any ItemMetadata) -> Bool {
        davResponseForms(of: requestPath, sourceMetadata: sourceMetadata).contains { $0.utf8.elementsEqual(responsePath.utf8) }
    }

    /// Only accept normalized paths from the account that owns the request.
    func davResponseForms(of requestPath: String, sourceMetadata: any ItemMetadata) -> [String] {
        guard sourceMetadata.account.utf8.elementsEqual(ncKitAccount.utf8),
              sourceMetadata.urlBase.utf8.elementsEqual(serverUrl.utf8),
              sourceMetadata.userId.utf8.elementsEqual(id.utf8),
              ownsDAVReadURL(requestPath)
        else { return [] }
        return davResponseForms(of: requestPath)
    }

    /// Returns ``davResponseForms(of:below:)`` for a URL below this account's server URL.
    func davResponseForms(of url: String) -> [String] {
        Self.davResponseForms(of: url, below: serverUrl)
    }

    /// Returns the forms in which the DAV response parser can return a URL below the server URL, the URL itself first.
    ///
    /// A URL outside the server URL has no other form.
    static func davResponseForms(of url: String, below serverUrl: String) -> [String] {
        // NextcloudKit joins the scheme, host and port with the decoded DAV parent path.
        guard url.utf8.starts(with: (serverUrl + "/").utf8),
              let configuredURL = URL(string: serverUrl),
              let scheme = configuredURL.scheme,
              let host = configuredURL.host
        else {
            return [url]
        }

        // Like NSString.deletingLastPathComponent in the DAV parser, collapse separators before decoding.
        let pathComponents = configuredURL.path(percentEncoded: true).split(separator: "/")
        let port = configuredURL.port.map { ":\($0)" } ?? ""
        let origin = "\(scheme)://\(host)\(port)"
        let davPath = String(decoding: url.utf8.dropFirst(serverUrl.utf8.count), as: UTF8.self)

        // A reverse proxy can resolve dot segments in the webroot before forwarding the request.
        let canonicalComponents = pathComponents.reduce(into: [Substring]()) { components, component in
            switch component {
                case ".":
                    break
                case "..":
                    _ = components.popLast()
                default:
                    components.append(component)
            }
        }
        let webroots = canonicalComponents == pathComponents ? [pathComponents] : [pathComponents, canonicalComponents]

        return [url] + webroots.compactMap { components in
            components.joined(separator: "/").removingPercentEncoding.map { path in
                (path.isEmpty ? origin : origin + "/" + path) + davPath
            }
        }
    }

    public init?(dictionary: [String: String]) {
        guard let username = dictionary[AccountDictUsernameKey],
              let id = dictionary[AccountDictIdKey],
              let password = dictionary[AccountDictPasswordKey],
              let clientCertificate = dictionary[AccountDictClientCertificateKey],
              let clientKey = dictionary[AccountDictClientKeyKey],
              let ncKitAccount = dictionary[AccountDictNcKitAccountKey],
              let serverUrl = dictionary[AccountDictServerUrlKey],
              let davFilesUrl = dictionary[AccountDictDavFilesUrlKey],
              let trashUrl = dictionary[AccountDictTrashUrlKey],
              let trashRestoreUrl = dictionary[AccountDictTrashRestoreUrlKey],
              let fileName = dictionary[AccountDictFileNameKey]
        else {
            return nil
        }

        self.username = username
        self.id = id
        self.password = password
        self.clientCertificate = clientCertificate
        self.clientKey = clientKey
        self.ncKitAccount = ncKitAccount
        self.serverUrl = serverUrl
        self.davFilesUrl = davFilesUrl
        self.trashUrl = trashUrl
        self.trashRestoreUrl = trashRestoreUrl
        self.fileName = fileName
    }

    public func dictionary() -> [String: String] {
        [
            AccountDictUsernameKey: username,
            AccountDictIdKey: id,
            AccountDictPasswordKey: password,
            AccountDictClientCertificateKey: clientCertificate,
            AccountDictClientKeyKey: clientKey,
            AccountDictNcKitAccountKey: ncKitAccount,
            AccountDictServerUrlKey: serverUrl,
            AccountDictDavFilesUrlKey: davFilesUrl,
            AccountDictTrashUrlKey: trashUrl,
            AccountDictTrashRestoreUrlKey: trashRestoreUrl,
            AccountDictFileNameKey: fileName
        ]
    }
}
