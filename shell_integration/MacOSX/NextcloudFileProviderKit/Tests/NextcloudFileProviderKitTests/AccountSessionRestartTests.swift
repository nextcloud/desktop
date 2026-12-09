// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import Alamofire
import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
@testable import NextcloudKit
import Testing
import TestInterface

struct AccountSessionRestartTests {
    @Test(
        arguments: [false, true],
        [
            ("", "/instance/./nextcloud", "/instance/nextcloud"),
            ("", "/instance/./\u{0301}cloud", "/instance/\u{0301}cloud"),
            ("reader@", "/instance/nextcloud", "/instance/nextcloud")
        ]
    )
    func normalizingConfiguredDAVRootRebindsExistingStore(
        hasSavedPreferences: Bool,
        root: (userinfo: String, legacyPath: String, canonicalPath: String)
    ) async throws {
        let id = UUID().uuidString.lowercased()
        let host = id + ".invalid"
        let legacy = Account(
            user: id,
            id: "server-user",
            serverUrl: "https://" + root.userinfo + host + root.legacyPath,
            password: "working-password"
        )
        let canonical = Account(
            user: legacy.username,
            id: legacy.id,
            serverUrl: "https://" + host + root.canonicalPath,
            password: legacy.password
        )
        let domain = NSFileProviderDomain(identifier: .init(id), displayName: "DAV root normalization")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        let databaseDirectory = directory.appendingPathComponent("database", isDirectory: true)
        try FileManager.default.createDirectory(at: databaseDirectory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults.standard.removeObject(forKey: id)
            MockHTTPURLProtocol.removeHandlers(forHost: host)
        }

        let log = FileProviderLogMock()
        let legacyStore = try FilesDatabaseManager(
            account: legacy,
            databaseDirectory: databaseDirectory,
            fileProviderDomainIdentifier: domain.identifier,
            log: log
        )
        let item = MockRemoteItem(
            identifier: "report",
            name: "report.txt",
            remotePath: legacy.davFilesUrl + "/report.txt",
            directory: false,
            account: legacy.ncKitAccount,
            username: legacy.username,
            userId: legacy.id,
            serverUrl: legacy.serverUrl
        )
        var metadata = item.toItemMetadata(account: legacy)
        metadata.keepDownloaded = true
        legacyStore.addItemMetadata(metadata)
        if hasSavedPreferences {
            var defaults = FileProviderDomainDefaults(identifier: domain.identifier, log: log)
            defaults.serverUrl = legacy.serverUrl
            defaults.user = legacy.username
            defaults.userId = legacy.id
        }

        Self.acceptDAV(of: canonical, at: host)
        let provider = Self.makeExtension(domain: domain, databaseDirectory: databaseDirectory)
        defer { provider.invalidate() }

        let beforeStop = await configure(provider, account: legacy) as NSError?
        try #require(beforeStop?.domain == FileProviderAccountSetupErrorDomain)
        #expect(beforeStop?.code == FileProviderAccountSetupErrorCode.stopRequired.rawValue)
        #expect(provider.currentSession() == nil)
        #expect(legacyStore.isForCurrentDAVAccount())

        let token = try #require(await stop(provider))
        try #require(await configure(provider, account: legacy, afterStop: token) == nil)
        let session = try #require(provider.currentSession())
        #expect(session.account == canonical)
        #expect(session.dbManager.databaseURL == legacyStore.databaseURL)
        #expect(session.dbManager.storeIdentity != legacyStore.storeIdentity)
        let rebound = try #require(session.dbManager.itemMetadata(ocId: item.identifier))
        #expect(rebound.remotePath() == canonical.davFilesUrl + "/report.txt")
        #expect(rebound.keepDownloaded)
        #expect(await configure(provider, account: legacy) == nil)
        #expect(provider.currentSession() === session)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func configuringADifferentBindingRequiresStopping(cold: Bool) async throws {
        let id = UUID().uuidString.lowercased()
        let host = id + ".invalid"
        let account = Account(user: id, id: "server-user", serverUrl: "https://" + host, password: "working-password")
        let replacement = Account(user: id, id: account.id, serverUrl: "https://new-" + host, password: "replacement-password")
        let replacementDAV = try #require(URL(string: replacement.davFilesUrl + "/"))
        let domain = NSFileProviderDomain(identifier: .init(id), displayName: "Account binding test")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        let databaseDirectory = directory.appendingPathComponent("database", isDirectory: true)
        try FileManager.default.createDirectory(at: databaseDirectory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults.standard.removeObject(forKey: id)
            MockHTTPURLProtocol.removeHandlers(forHost: host)
            MockHTTPURLProtocol.removeResponse(for: replacementDAV)
        }

        Self.acceptDAV(of: account, at: host)
        MockHTTPURLProtocol.setResponse(for: replacementDAV, statusCode: 401, body: Data())

        var provider = Self.makeExtension(domain: domain, databaseDirectory: databaseDirectory)
        defer { provider.invalidate() }
        try #require(await configure(provider, account: account) == nil)
        let previous = try #require(provider.currentSession())
        if cold {
            provider.invalidate()
            provider = Self.makeExtension(domain: domain, databaseDirectory: databaseDirectory)
        }

        let error = await configure(provider, account: replacement) as NSError?
        #expect(error?.domain == "com.nextcloud.desktopclient.FileProvider.AccountSetup")
        #expect(error?.code == 1)
        #expect(MockHTTPURLProtocol.requests(for: replacementDAV).isEmpty)

        if cold {
            #expect(provider.currentSession() == nil)
            try #require(await configure(provider, account: account) == nil)
            #expect(provider.currentSession()?.dbManager.storeIdentity == previous.dbManager.storeIdentity)
        } else {
            #expect(await configure(provider, account: account) == nil)
            MockHTTPURLProtocol.setHandlers(forHost: host, start: { $0.respond(status: 401) }, stop: { _ in })
            let refresh = Account(user: account.username, id: account.id, serverUrl: account.serverUrl, password: "wrong-password")
            let refreshError = await configure(provider, account: refresh) as NSError?
            #expect(refreshError == NSError(.invalidCredentials))
            #expect(provider.currentSession() === previous)
            #expect(previous.isOpen)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func restartWaitsForOldWorkAndSurvivesExtensionInvalidation() async throws {
        let id = UUID().uuidString.lowercased()
        let oldHost = "old-" + id + ".invalid"
        let newHost = "new-" + id + ".invalid"
        let account = Account(user: id, id: "server-user", serverUrl: "https://" + oldHost, password: "old-password")
        let replacement = Account(user: id, id: account.id, serverUrl: "https://" + newHost, password: "new-password")
        let domain = NSFileProviderDomain(identifier: .init(id), displayName: "Account restart test")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        let databaseDirectory = directory.appendingPathComponent("database", isDirectory: true)
        try FileManager.default.createDirectory(at: databaseDirectory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults.standard.removeObject(forKey: id)
            MockHTTPURLProtocol.removeHandlers(forHost: oldHost)
            MockHTTPURLProtocol.removeHandlers(forHost: newHost)
        }

        Self.acceptDAV(of: account, at: oldHost)
        Self.acceptDAV(of: replacement, at: newHost)
        let provider = Self.makeExtension(domain: domain, databaseDirectory: databaseDirectory)
        let setupError = await configure(provider, account: account)
        try #require(setupError == nil)
        let previous = try #require(provider.currentSession())
        let mutation = try #require(previous.begin())
        defer { mutation.finish() }

        // The stop closes admission immediately, but an outstanding write prevents a successful reply.
        let stoppedWhileWriting = await stop(provider)
        #expect(stoppedWhileWriting == nil)
        #expect(provider.currentSession() == nil)
        #expect(previous.begin() == nil)
        mutation.finish()
        let firstStop = await stop(provider)
        let firstToken = try #require(firstStop)
        provider.invalidate()

        let restarted = Self.makeExtension(domain: domain, databaseDirectory: databaseDirectory)
        defer { restarted.invalidate() }
        let cachedSetupError: NSError? = await withCheckedContinuation { continuation in
            restarted.setupDomainAccount(
                user: account.username, userId: account.id, serverUrl: account.serverUrl, password: account.password,
                completionHandler: { continuation.resume(returning: $0) }
            )
        }
        #expect(cachedSetupError?.domain == "com.nextcloud.desktopclient.FileProvider.AccountSetup")
        #expect(cachedSetupError?.code == 1)
        #expect(restarted.currentSession() == nil)

        let newestStop = await stop(restarted)
        let newestToken = try #require(newestStop)
        try #require(newestToken != firstToken)

        let staleError = await configure(restarted, account: replacement, afterStop: firstToken) as NSError?
        #expect(staleError?.domain == "com.nextcloud.desktopclient.FileProvider.AccountSetup")
        #expect(staleError?.code == 3)
        #expect(restarted.currentSession() == nil)

        let replacementError = await configure(restarted, account: replacement, afterStop: newestToken)
        try #require(replacementError == nil)
        let current = try #require(restarted.currentSession())
        #expect(current.account == replacement)
        #expect(current.dbManager.databaseURL == previous.dbManager.databaseURL)
        #expect(current.dbManager.storeIdentity != previous.dbManager.storeIdentity)
        #expect(previous.begin() == nil)
    }

    private static func makeExtension(domain: NSFileProviderDomain, databaseDirectory: URL) -> FileProviderExtension {
        FileProviderExtension(
            domain: domain,
            ncKit: NextcloudKit(),
            databaseDirectory: databaseDirectory,
            makeDAVValidationSession: { remote, account, userAgent in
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
            },
            saveAccountCredentials: { _, _, bind in try bind() }
        )
    }

    private static func acceptDAV(of account: Account, at host: String) {
        let root = URL(string: account.davFilesUrl)?.path ?? ""
        let body = Data("""
        <d:multistatus xmlns:d="DAV:">
          <d:response>
            <d:href>\(root)/</d:href>
            <d:propstat>
              <d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
        </d:multistatus>
        """.utf8)
        MockHTTPURLProtocol.setHandlers(
            forHost: host,
            start: { request in request.respond(status: 207, body: body) },
            stop: { _ in }
        )
    }

    private func configure(_ provider: FileProviderExtension, account: Account, afterStop: String? = nil) async -> Error? {
        await withCheckedContinuation { continuation in
            provider.configureAccount(
                withUser: account.username, userId: account.id, serverUrl: account.serverUrl, password: account.password,
                userAgent: "FileProvider-test", afterStop: afterStop, completionHandler: { continuation.resume(returning: $0) }
            )
        }
    }

    private func stop(_ provider: FileProviderExtension) async -> String? {
        await withCheckedContinuation { continuation in
            provider.stopAccountSessionForgettingPassword(false, completionHandler: { continuation.resume(returning: $0) })
        }
    }
}
