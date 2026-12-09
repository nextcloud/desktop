// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import Alamofire
import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
@testable import NextcloudKit
import os
import Testing

struct AccountValidationDeadlineTests {
    @Test(.timeLimit(.minutes(1)))
    func deadlineCancelsSharedValidationAndAllowsRetryWithTheSameStopToken() async throws {
        let id = UUID().uuidString.lowercased()
        let host = id + ".invalid"
        let account = Account(user: id, id: "server-user", serverUrl: "https://" + host, password: "test-password")
        let domain = NSFileProviderDomain(identifier: .init(id), displayName: "Account validation deadline test")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        let databaseDirectory = directory.appendingPathComponent("database", isDirectory: true)
        try FileManager.default.createDirectory(at: databaseDirectory, withIntermediateDirectories: true)
        defer {
            MockHTTPURLProtocol.removeHandlers(forHost: host)
            UserDefaults.standard.removeObject(forKey: id)
            try? FileManager.default.removeItem(at: directory)
        }

        let provider = FileProviderExtension(
            domain: domain,
            ncKit: NextcloudKit(),
            databaseDirectory: databaseDirectory,
            accountValidationTimeout: .seconds(2),
            makeDAVValidationSession: Self.makeValidationSession,
            saveAccountCredentials: { _, _, bind in try bind() }
        )
        defer { provider.invalidate() }
        let stopped: String? = await withCheckedContinuation { continuation in
            provider.stopAccountSessionForgettingPassword(false, completionHandler: { continuation.resume(returning: $0) })
        }
        let stopToken = try #require(stopped)

        let davRoot = try #require(URL(string: account.davFilesUrl)).path
        let body = Data("""
        <d:multistatus xmlns:d="DAV:">
          <d:response>
            <d:href>\(davRoot)/</d:href>
            <d:propstat>
              <d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
        </d:multistatus>
        """.utf8)
        let probes = OSAllocatedUnfairLock(initialState: (count: 0, canRespond: false))
        let (started, start) = AsyncStream<URLRequest>.makeStream()
        let (cancelled, cancel) = AsyncStream<URLRequest>.makeStream()
        MockHTTPURLProtocol.setHandlers(
            forHost: host,
            start: { probe in
                let canRespond = probes.withLock {
                    $0.count += 1
                    return $0.canRespond
                }
                if canRespond {
                    probe.respond(status: 207, body: body)
                } else {
                    start.yield(probe.request)
                }
            },
            stop: { cancel.yield($0) }
        )

        let firstSetup = configure(provider, account: account, afterStop: stopToken)
        let request = try #require(try await nextTestValue(from: started))
        #expect(request.httpMethod == "PROPFIND")

        let duplicateSetup = configure(provider, account: account, afterStop: stopToken)
        for setup in [firstSetup, duplicateSetup] {
            let error = try #require(try await nextTestValue(from: setup))
            #expect(error?.domain == "com.nextcloud.desktopclient.FileProvider.AccountSetup")
            #expect(error?.code == 2)
        }
        let cancelledRequest = try #require(try await nextTestValue(from: cancelled))
        #expect(cancelledRequest.url == request.url)
        #expect(probes.withLock { $0.count } == 1)
        #expect(provider.currentSession() == nil)

        probes.withLock { $0.canRespond = true }
        let retry = configure(provider, account: account, afterStop: stopToken)
        let retryResult = try #require(try await nextTestValue(from: retry))
        #expect(retryResult == nil)
        #expect(provider.currentSession()?.account == account)
        #expect(probes.withLock { $0.count } == 2)

        let replay = configure(provider, account: account, afterStop: stopToken)
        let replayResult = try #require(try await nextTestValue(from: replay))
        #expect(replayResult == nil)
        #expect(probes.withLock { $0.count } == 2)
    }

    private static func makeValidationSession(_ remote: NextcloudKit, _ account: Account, _ userAgent: String) -> String {
        let key = UUID().uuidString
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockHTTPURLProtocol.self]
        remote.nkCommonInstance.nksessions.append(NKSession(
            nkCommonInstance: remote.nkCommonInstance,
            urlBase: account.serverUrl,
            user: account.username,
            userId: account.id,
            password: account.password,
            account: key,
            userAgent: userAgent,
            groupIdentifier: "",
            httpMaximumConnectionsPerHost: 1,
            httpMaximumConnectionsPerHostInDownload: 1,
            httpMaximumConnectionsPerHostInUpload: 1,
            sessionDataOverride: Alamofire.Session(configuration: configuration)
        ))
        return key
    }

    private func configure(_ provider: FileProviderExtension, account: Account, afterStop stopToken: String) -> AsyncStream<NSError?> {
        let (results, continuation) = AsyncStream<NSError?>.makeStream()
        provider.configureAccount(
            withUser: account.username, userId: account.id, serverUrl: account.serverUrl, password: account.password,
            userAgent: "FileProvider-test", afterStop: stopToken,
            completionHandler: { error in
                continuation.yield(error as NSError?)
                continuation.finish()
            }
        )
        return results
    }
}
