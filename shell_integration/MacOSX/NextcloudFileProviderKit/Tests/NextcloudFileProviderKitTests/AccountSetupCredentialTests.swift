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
    .enabled(
        if: LoginKeychainFixture.isUsable() || LoginKeychainFixture.isRequired,
        "The default keychain is not usable. Set NEXTCLOUD_REQUIRE_LOGIN_KEYCHAIN_TESTS=1 to fail instead of skipping."
    )
)
struct AccountSetupCredentialTests {
    enum ReplacementOutcome: CaseIterable {
        case accepted
        case unauthorized
        case databaseUnavailable
    }

    private struct HeldValidationResponse: @unchecked Sendable {
        let request: URLRequest
        let respond: () -> Void
    }

    @Test(.timeLimit(.minutes(1)), arguments: ReplacementOutcome.allCases, [false, true])
    func validatesReplacementBeforeUsingItForFinderRequests(outcome: ReplacementOutcome, usingAlias: Bool) async throws {
        try #require(LoginKeychainFixture.isUsable())
        let id = UUID().uuidString.lowercased()
        let host = id + ".invalid"
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(id), displayName: LoginKeychainFixture.label)
        let account = Account(user: id, id: "server-user", serverUrl: "https://" + host, password: "working-password")
        let replacementLogin = usingAlias ? id + "@alias.invalid" : account.username
        let replacementPassword = "replacement-password"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            try? FileManager.default.removeItem(at: directory)
            LoginKeychainFixture.removeAll(service: id)
            UserDefaults.standard.removeObject(forKey: id)
            MockHTTPURLProtocol.removeHandlers(forHost: host)
        }
        let setupDirectory = outcome == .databaseUnavailable ? directory.appendingPathComponent("not-a-directory") : directory
        if outcome == .databaseUnavailable {
            try Data().write(to: setupDirectory)
        }

        let remote = NextcloudKit()
        Self.installSession(in: remote, account: account, key: account.ncKitAccount)
        let provider = FileProviderExtension(
            domain: domain,
            ncKit: remote,
            databaseDirectory: setupDirectory,
            makeDAVValidationSession: { remote, account, _ in
                let key = UUID().uuidString
                Self.installSession(in: remote, account: account, key: key)
                return key
            }
        )
        defer { provider.invalidate() }
        let database = try FilesDatabaseManager(
            account: account,
            databaseDirectory: directory,
            fileProviderDomainIdentifier: domain.identifier,
            log: FileProviderLogMock()
        )
        provider.dbManager = database
        try #require(provider.publishAccount(account, generation: provider.setupGeneration, userAgent: "FileProvider-test") == nil)

        var edit = DatabaseTestSuites.makeFile(ocId: "edited", fileName: "edited.txt", account: account)
        edit.status = Status.uploadError.rawValue
        edit.uploaded = false
        database.addItemMetadata(edit)
        let create = PendingCreateUploadRecord(
            account: account.ncKitAccount,
            itemIdentifier: "created",
            remotePath: account.davFilesUrl + "/created.txt",
            checksum: "SHA256:" + String(repeating: "a", count: 64)
        )
        try #require(database.recordPendingCreateUpload(create))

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
        provider.setupDomainAccount(
            user: replacementLogin,
            userId: account.id,
            serverUrl: account.serverUrl,
            password: replacementPassword
        ) { error in
            finishSetup.yield(error)
            finishSetup.finish()
        }

        do {
            var validationIterator = validationProbes.makeAsyncIterator()
            let probe = try #require(await validationIterator.next())
            defer { probe.respond() }
            let encodedCredentials = Data((replacementLogin + ":" + replacementPassword).utf8).base64EncodedString()
            #expect(probe.request.value(forHTTPHeaderField: "Authorization") == "Basic " + encodedCredentials)
            let livePassword = remote.nkCommonInstance.nksessions.session(forAccount: account.ncKitAccount)?.password
            #expect(livePassword == account.password)
            #expect(provider.keychain.getPassword(for: account.username) == account.password)

            let (finderResults, finishFinderRequest) = AsyncStream<(identifier: NSFileProviderItemIdentifier?, error: Error?)>.makeStream()
            _ = provider.item(for: .rootContainer, request: NSFileProviderRequest()) { item, error in
                finishFinderRequest.yield((item?.itemIdentifier, error))
                finishFinderRequest.finish()
            }
            var finderIterator = finderResults.makeAsyncIterator()
            let finderResult = try #require(await finderIterator.next())
            #expect(finderResult.identifier == .rootContainer)
            #expect(finderResult.error == nil)
            let finderRequests = finderAuthorizations.withLock { $0 }
            let workingCredentials = Data((account.username + ":" + account.password).utf8).base64EncodedString()
            #expect(finderRequests == ["Basic " + workingCredentials])
        }

        var setupIterator = setupResults.makeAsyncIterator()
        let setupError = try #require(await setupIterator.next())
        let expectedError: NSError? = switch outcome {
            case .accepted: nil
            case .unauthorized: NSError(.invalidCredentials)
            case .databaseUnavailable: NSError(.databaseUnavailable)
        }
        #expect(setupError == expectedError)
        let expectedPassword = outcome == .accepted ? replacementPassword : account.password
        let expectedLogin = outcome == .accepted ? replacementLogin : account.username
        let session = try #require(remote.nkCommonInstance.nksessions.session(forAccount: account.ncKitAccount))
        #expect(session.user == expectedLogin)
        #expect(session.password == expectedPassword)
        #expect(provider.keychain.getPassword(for: expectedLogin) == expectedPassword)
        #expect(provider.config.user == expectedLogin)
        #expect(remote.nkCommonInstance.delegate is ClientCertificateAuthenticator)
        #expect(provider.ncAccount?.ncKitAccount == account.ncKitAccount)
        #expect(provider.dbManager?.workingSetPendingUploads()?.map(\.ocId) == [edit.ocId])
        #expect(provider.dbManager?.pendingCreateUpload(itemIdentifier: create.itemIdentifier)?.attemptIdentifier == create.attemptIdentifier)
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
