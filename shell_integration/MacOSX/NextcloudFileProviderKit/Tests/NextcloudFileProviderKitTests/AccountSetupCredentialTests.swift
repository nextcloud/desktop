// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import Alamofire
import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
@testable import NextcloudKit
import os
import Testing

@Suite(
    .serialized,
    .enabled(
        if: LoginKeychainFixture.isUsable() || LoginKeychainFixture.isRequired,
        "The default keychain is not usable. Set NEXTCLOUD_REQUIRE_LOGIN_KEYCHAIN_TESTS=1 to fail instead of skipping."
    )
)
struct AccountSetupCredentialTests {
    private static let callbackTimeout: Duration = .seconds(15)
    private static let heldValidationTimeout: Duration = .seconds(45)

    enum ReplacementOutcome: CaseIterable {
        case accepted
        case unauthorized
        case databaseDirectoryUnavailable
    }

    private struct HeldValidationResponse: @unchecked Sendable {
        let request: URLRequest
        let respond: () -> Void
    }

    @Test(.timeLimit(.minutes(1)), arguments: ReplacementOutcome.allCases)
    func replacingPasswordKeepsTheExistingSession(outcome: ReplacementOutcome) async throws {
        try #require(LoginKeychainFixture.isUsable())
        let id = UUID().uuidString.lowercased()
        let host = id + ".invalid"
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(id), displayName: LoginKeychainFixture.label)
        let account = Account(user: id, id: "server-user", serverUrl: "https://" + host, password: "working-password")
        let replacementPassword = "replacement-password"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        let databaseDirectory = directory.appendingPathComponent("database", isDirectory: true)
        try FileManager.default.createDirectory(at: databaseDirectory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: directory)
            LoginKeychainFixture.removeAll(service: id)
            UserDefaults.standard.removeObject(forKey: id)
            MockHTTPURLProtocol.removeHandlers(forHost: host)
        }
        let setupDirectory = outcome == .databaseDirectoryUnavailable ? directory.appendingPathComponent("not-a-directory") : databaseDirectory
        if outcome == .databaseDirectoryUnavailable {
            try Data().write(to: setupDirectory)
        }

        let remote = NextcloudKit()
        Self.installSession(in: remote, account: account, key: account.ncKitAccount)
        let provider = FileProviderExtension(
            domain: domain,
            ncKit: remote,
            databaseDirectory: setupDirectory,
            accountValidationTimeout: Self.heldValidationTimeout,
            makeDAVValidationSession: { remote, account, _ in
                let key = UUID().uuidString
                Self.installSession(in: remote, account: account, key: key)
                return key
            }
        )
        defer { provider.invalidate() }
        let database = try FilesDatabaseManager(
            account: account,
            databaseDirectory: databaseDirectory,
            fileProviderDomainIdentifier: domain.identifier,
            log: FileProviderLogMock()
        )
        let session = AccountSyncSession(account: account, dbManager: database)
        provider.syncSession = session
        try #require(provider.keychain.savePassword(account.password, for: account.username))
        let setupGeneration = provider.setupGeneration
        let oldTransport = try #require(remote.nkCommonInstance.nksessions.session(forAccount: account.ncKitAccount)?.sessionData)
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let runningOperation = session.begin(cancellation: { cancelled.withLock { $0 = true } })
        let operation = try #require(runningOperation)
        defer { operation.finish() }

        let response = Data("""
        <d:multistatus xmlns:d="DAV:">
          <d:response>
            <d:href>\(URL(string: account.davFilesUrl)?.path ?? "")/</d:href>
            <d:propstat>
              <d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
        </d:multistatus>
        """.utf8)
        let capabilities = Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100,"message":"OK"},"data":{"version":{"string":"32.0.5","minor":0,"micro":5,"major":32},"capabilities":{}}}}"#.utf8)
        let (validationProbes, holdValidationProbe) = AsyncStream<HeldValidationResponse>.makeStream()
        let finderAuthorizations = OSAllocatedUnfairLock(initialState: [String?]())
        MockHTTPURLProtocol.setHandlers(
            forHost: host,
            start: { request in
                if request.request.httpMethod == "PROPFIND" {
                    holdValidationProbe.yield(HeldValidationResponse(request: request.request) {
                        if outcome == .unauthorized {
                            request.respond(status: 401)
                        } else {
                            request.respond(status: 207, body: response)
                        }
                    })
                } else if request.request.url?.path == "/ocs/v1.php/cloud/capabilities" {
                    finderAuthorizations.withLock {
                        $0.append(request.request.value(forHTTPHeaderField: "Authorization"))
                    }
                    request.respond(status: 200, body: capabilities)
                } else {
                    request.respond(status: 404)
                }
            },
            stop: { _ in }
        )

        let (setupResults, finishSetup) = AsyncStream<NSError?>.makeStream()
        provider.configureAccount(
            withUser: account.username,
            userId: account.id,
            serverUrl: account.serverUrl + "/",
            password: replacementPassword,
            userAgent: "FileProvider-test"
        ) { error in
            finishSetup.yield(error as NSError?)
            finishSetup.finish()
        }

        do {
            let probe = try #require(
                try? await nextTestValue(from: validationProbes, timeout: Self.callbackTimeout),
                "The mock server did not receive the DAV validation request."
            )
            defer { probe.respond() }
            let encodedCredentials = Data((account.username + ":" + replacementPassword).utf8).base64EncodedString()
            #expect(probe.request.value(forHTTPHeaderField: "Authorization") == "Basic " + encodedCredentials)
            #expect(provider.currentSession() === session)
            #expect(provider.keychain.getPassword(for: account.username) == account.password)

            let (finderResults, finishFinderRequest) = AsyncStream<(identifier: NSFileProviderItemIdentifier?, error: Error?)>.makeStream()
            let progress = provider.item(for: .rootContainer, request: NSFileProviderRequest()) { item, error in
                finishFinderRequest.yield((item?.itemIdentifier, error))
                finishFinderRequest.finish()
            }
            defer {
                if !progress.isFinished {
                    progress.cancel()
                }
            }
            let finderResult = try #require(
                try? await nextTestValue(from: finderResults, timeout: Self.callbackTimeout),
                "The Finder item request did not complete while DAV validation was pending."
            )
            #expect(finderResult.identifier == .rootContainer)
            #expect(finderResult.error == nil)
            let workingCredentials = Data((account.username + ":" + account.password).utf8).base64EncodedString()
            let authorizations = finderAuthorizations.withLock { $0 }
            #expect(authorizations == ["Basic " + workingCredentials])
        }

        let setupError = try #require(
            try? await nextTestValue(from: setupResults, timeout: Self.callbackTimeout),
            "Account setup did not complete after the validation response."
        )
        let expectedError = outcome == .unauthorized ? NSError(.invalidCredentials) : nil
        let expectedPassword = outcome == .unauthorized ? account.password : replacementPassword
        #expect(setupError == expectedError)
        #expect(provider.currentSession() === session)
        #expect(provider.setupGeneration == setupGeneration)
        #expect(session.isOpen)
        let receivedCancellation = cancelled.withLock { $0 }
        #expect(!receivedCancellation)
        #expect(session.account.password == expectedPassword)
        #expect(provider.keychain.getPassword(for: account.username) == expectedPassword)
        let transport = try #require(remote.nkCommonInstance.nksessions.session(forAccount: account.ncKitAccount))
        #expect(transport.password == expectedPassword)
        #expect(transport.sessionData === oldTransport)
    }

    private static func installSession(in remote: NextcloudKit, account: Account, key: String) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockHTTPURLProtocol.self]
        remote.nkCommonInstance.nksessions.append(NKSession(
            nkCommonInstance: remote.nkCommonInstance,
            urlBase: account.serverUrl,
            user: account.username,
            userId: account.id,
            password: account.password,
            account: key,
            userAgent: "FileProvider-test",
            groupIdentifier: "",
            httpMaximumConnectionsPerHost: 1,
            httpMaximumConnectionsPerHostInDownload: 1,
            httpMaximumConnectionsPerHostInUpload: 1,
            sessionDataOverride: Alamofire.Session(configuration: configuration)
        ))
    }
}
