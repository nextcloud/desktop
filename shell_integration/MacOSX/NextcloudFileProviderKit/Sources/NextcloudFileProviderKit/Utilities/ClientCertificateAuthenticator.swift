//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import NextcloudKit
import os

///
/// Presents the client certificates of accounts to servers which require mutual TLS.
///
final class ClientCertificateAuthenticator: NextcloudKitDelegate {
    static let shared = ClientCertificateAuthenticator()

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "", category: "ClientCertificateAuthenticator")
    private let credentials = OSAllocatedUnfairLock(uncheckedState: [String: URLCredential]())

    ///
    /// Present the client certificate of the account to its server and no other one.
    ///
    func useClientCertificate(of account: Account) {
        guard let url = URL(string: account.serverUrl),
              url.scheme == "https",
              let host = url.host,
              !account.clientCertificate.isEmpty || !account.clientKey.isEmpty
        else {
            return
        }

        guard let certificate = importItem(account.clientCertificate, typeID: SecCertificateGetTypeID()),
              let key = importItem(account.clientKey, typeID: SecKeyGetTypeID()),
              let identity = SecIdentityCreate(nil, certificate as! SecCertificate, key as! SecKey)
        else {
            logger.warning("The client certificate of the account cannot be used: it or its key is missing or unreadable, or the two do not match.")
            return
        }

        let credential = URLCredential(identity: identity, certificates: nil, persistence: .forSession)
        credentials.withLockUnchecked { $0["\(host):\(url.port ?? 443)"] = credential }
    }

    func authenticationChallenge(_: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @Sendable @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace

        guard space.authenticationMethod == NSURLAuthenticationMethodClientCertificate,
              let credential = credentials.withLockUnchecked({ $0["\(space.host):\(space.port)"] })
        else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        completionHandler(.useCredential, credential)
    }

    private func importItem(_ pem: String, typeID: CFTypeID) -> CFTypeRef? {
        var items: CFArray?
        SecItemImport(Data(pem.utf8) as CFData, nil, nil, nil, [], nil, nil, &items)
        return (items as? [CFTypeRef])?.first { CFGetTypeID($0) == typeID }
    }
}
