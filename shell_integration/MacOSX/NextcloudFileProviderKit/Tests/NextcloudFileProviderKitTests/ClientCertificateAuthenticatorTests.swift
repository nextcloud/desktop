//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
@testable import NextcloudKit
import os
import Testing

@Suite("Client certificates", .timeLimit(.minutes(1)))
struct ClientCertificateAuthenticatorTests {
    private final class ChallengeSender: NSObject, URLAuthenticationChallengeSender {
        func use(_: URLCredential, for _: URLAuthenticationChallenge) {}
        func continueWithoutCredential(for _: URLAuthenticationChallenge) {}
        func cancel(_: URLAuthenticationChallenge) {}
    }

    private let host = UUID().uuidString.lowercased() + ".invalid"

    private func makeAccount(port: Int = 443) -> Account {
        Account(user: "user", id: "id", serverUrl: "https://\(host):\(port)/nextcloud", password: "password", clientCertificate: Self.certificate, clientKey: Self.key)
    }

    private func credential(from kit: NextcloudKit, host: String, port: Int = 443, method: String = NSURLAuthenticationMethodClientCertificate) async throws -> URLCredential? {
        let delegate = try #require(kit.nkCommonInstance.delegate)
        let space = URLProtectionSpace(host: host, port: port, protocol: NSURLProtectionSpaceHTTPS, realm: nil, authenticationMethod: method)
        let challenge = URLAuthenticationChallenge(protectionSpace: space, proposedCredential: nil, previousFailureCount: 0, failureResponse: nil, error: nil, sender: ChallengeSender())

        return await withCheckedContinuation { continuation in
            delegate.authenticationChallenge(.shared, didReceive: challenge) { disposition, credential in
                #expect(disposition == (credential == nil ? .performDefaultHandling : .useCredential))
                continuation.resume(returning: credential)
            }
        }
    }

    @Test func sessionPresentsTheCertificateToTheServerOfTheAccount() async throws {
        let kit = NextcloudKit()
        kit.appendSession(account: makeAccount(), userAgent: "test")

        #expect(try await credential(from: kit, host: host)?.identity != nil)
    }

    @Test func validationSessionPresentsTheCertificate() async throws {
        let kit = NextcloudKit()
        let key = kit.makeDAVValidationSession(account: makeAccount(), userAgent: "test")
        defer { kit.removeDAVValidationSession(key) }

        #expect(try await credential(from: kit, host: host)?.identity != nil)
    }

    @Test func otherChallengesGetTheDefaultHandling() async throws {
        let kit = NextcloudKit()
        kit.appendSession(account: makeAccount(port: 8443), userAgent: "test")

        #expect(try await credential(from: kit, host: host, port: 8443) != nil)
        #expect(try await credential(from: kit, host: "other." + host, port: 8443) == nil)
        #expect(try await credential(from: kit, host: host, port: 443) == nil)
        #expect(try await credential(from: kit, host: host, port: 8443, method: NSURLAuthenticationMethodServerTrust) == nil)
    }

    @Test func extensionSetsUpTheAccountWithTheReceivedCertificate() async {
        let (accounts, continuation) = AsyncStream<Account>.makeStream()
        let provider = FileProviderExtension(
            domain: NSFileProviderDomain(identifier: .init(host), displayName: "Test"),
            ncKit: NextcloudKit(),
            makeDAVValidationSession: { _, account, _ in
                continuation.yield(account)
                return ""
            }
        )
        defer { provider.invalidate() }
        let account = makeAccount()

        provider.configureAccount(withUser: account.username, userId: account.id, serverUrl: account.serverUrl, password: account.password, clientCertificate: Self.certificate, clientKey: Self.key, userAgent: "test")

        var iterator = accounts.makeAsyncIterator()
        #expect(await iterator.next() == account)
    }

    @Test func emptyPasswordKeepsTheCertificate() async throws {
        let kit = NextcloudKit()
        let provider = FileProviderExtension(domain: NSFileProviderDomain(identifier: .init(host), displayName: "Test"), ncKit: kit)
        defer { provider.invalidate() }
        let account = makeAccount()
        kit.appendSession(account: account, userAgent: "test")
        provider.ncAccount = account

        provider.configureAccount(withUser: account.username, userId: account.id, serverUrl: account.serverUrl, password: "", clientCertificate: "", clientKey: "", userAgent: "test")

        #expect(provider.ncAccount == account)
        #expect(try await credential(from: kit, host: host) != nil)
    }

    @Test func userInterfaceExtensionReceivesTheCertificate() async throws {
        let provider = FileProviderExtension(domain: NSFileProviderDomain(identifier: .init(host), displayName: "Test"), ncKit: NextcloudKit())
        defer { provider.invalidate() }
        provider.ncAccount = makeAccount()

        let credentials = try #require(await FPUIExtensionServiceSource(fpExtension: provider).credentials() as? [String: String])

        #expect(Account(dictionary: credentials) == makeAccount())
    }

    // MARK: - Self-signed certificate made for these tests

    private static let certificate = """
    -----BEGIN CERTIFICATE-----
    MIIBMTCB2AIJAOBVFI0VMtRPMAoGCCqGSM49BAMCMCAxHjAcBgNVBAMMFW5leHRj
    bG91ZC10ZXN0LWNsaWVudDAgFw0yNjEyMjMwOTI1MDFaGA8yMTI2MTEyOTA5MjUw
    MVowIDEeMBwGA1UEAwwVbmV4dGNsb3VkLXRlc3QtY2xpZW50MFkwEwYHKoZIzj0C
    AQYIKoZIzj0DAQcDQgAEVHvw1BPmgMs9QugOYDNGi6IZNgQeMYZCikmD/oJkSUSi
    684AFUhXzmQSQrShVwyo5c73lkQYlh9nNLg5fvCC8jAKBggqhkjOPQQDAgNIADBF
    AiEA0PPwoGUk0XwchznQZSxuaxlTLLOkm9acBiZAjcdD2G8CICC8krkAgqmkVSgU
    M7tI/iBcgR2rve919AanuuN1yc/Y
    -----END CERTIFICATE-----
    """

    private static let key = """
    -----BEGIN EC PRIVATE KEY-----
    MHcCAQEEIKl8s6cAVijjFXACGgZGK8Z76DwpY/WEwR31c9V7H6e2oAoGCCqGSM49
    AwEHoUQDQgAEVHvw1BPmgMs9QugOYDNGi6IZNgQeMYZCikmD/oJkSUSi684AFUhX
    zmQSQrShVwyo5c73lkQYlh9nNLg5fvCC8g==
    -----END EC PRIVATE KEY-----
    """
}
