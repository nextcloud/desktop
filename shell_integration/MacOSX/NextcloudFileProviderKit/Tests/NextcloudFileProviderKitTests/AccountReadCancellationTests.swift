// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import Alamofire
import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
@testable import NextcloudKit
import Testing

struct AccountReadCancellationTests {
    enum Read: CaseIterable {
        case item, contents
    }

    enum Cancellation: CaseIterable {
        case stop, caller
    }

    @Test(.timeLimit(.minutes(1)), arguments: Read.allCases, Cancellation.allCases)
    func interruptedReadReportsItsCancellationCause(read: Read, cancellation: Cancellation) async throws {
        let id = UUID().uuidString.lowercased()
        let host = id + ".invalid"
        let account = Account(user: id, id: "server-user", serverUrl: "https://" + host, password: "password")
        let domain = NSFileProviderDomain(identifier: .init(id), displayName: "Read cancellation")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        let databaseDirectory = directory.appendingPathComponent("database", isDirectory: true)
        try FileManager.default.createDirectory(at: databaseDirectory, withIntermediateDirectories: true)
        defer {
            MockHTTPURLProtocol.removeHandlers(forHost: host)
            try? FileManager.default.removeItem(at: directory)
        }

        let remote = NextcloudKit()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockHTTPURLProtocol.self]
        remote.nkCommonInstance.nksessions.append(NKSession(
            nkCommonInstance: remote.nkCommonInstance,
            urlBase: account.serverUrl,
            user: account.username,
            userId: account.id,
            password: account.password,
            account: account.ncKitAccount,
            userAgent: "FileProvider-test",
            groupIdentifier: "",
            httpMaximumConnectionsPerHost: 1,
            httpMaximumConnectionsPerHostInDownload: 1,
            httpMaximumConnectionsPerHostInUpload: 1,
            sessionDataOverride: Alamofire.Session(configuration: configuration)
        ))
        let provider = FileProviderExtension(domain: domain, ncKit: remote, databaseDirectory: databaseDirectory)
        defer { provider.invalidate() }
        let database = try FilesDatabaseManager(
            account: account,
            databaseDirectory: databaseDirectory,
            fileProviderDomainIdentifier: domain.identifier,
            log: FileProviderLogMock()
        )
        let lease = try #require(AccountSyncSession.Lease(at: directory.appendingPathComponent("lease")))
        let session = AccountSyncSession(account: account, dbManager: database, lease: lease)
        provider.syncSession = session

        let identifier = NSFileProviderItemIdentifier("report")
        let parentURL = read == .item ? account.davFilesUrl + "/uncached-parent" : account.davFilesUrl
        let metadata = DatabaseTestSuites.makeFile(
            ocId: identifier.rawValue,
            fileName: "report.txt",
            serverUrl: parentURL,
            account: account
        )
        try database.insertForTesting(metadata)

        let heldURL = try #require(URL(string: read == .item ? parentURL : metadata.remotePath()))
        let method = read == .item ? "PROPFIND" : "GET"
        let capabilities = Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100,"message":"OK"},"data":{"version":{"string":"32.0.5","minor":0,"micro":5,"major":32},"capabilities":{}}}}"#.utf8)
        let (requests, requestStarted) = AsyncStream<URLRequest>.makeStream()
        MockHTTPURLProtocol.setHandlers(
            forHost: host,
            start: { request in
                if request.request.url == heldURL {
                    requestStarted.yield(request.request)
                    requestStarted.finish()
                } else if request.request.url?.path == "/ocs/v1.php/cloud/capabilities" {
                    request.respond(status: 200, headers: ["Content-Type": "application/json"], body: capabilities)
                } else {
                    request.respond(status: 404)
                }
            },
            stop: { _ in }
        )

        let (replies, replyReceived) = AsyncStream<(receivedValue: Bool, error: Error?, heldLease: Bool)>.makeStream()
        let progress = switch read {
            case .item:
                provider.item(for: identifier, request: NSFileProviderRequest()) { item, error in
                    replyReceived.yield((item != nil, error, session.retainLease() != nil))
                    replyReceived.finish()
                }
            case .contents:
                provider.fetchContents(for: identifier, version: nil, request: NSFileProviderRequest()) { url, item, error in
                    replyReceived.yield((url != nil || item != nil, error, session.retainLease() != nil))
                    replyReceived.finish()
                }
        }
        defer { progress.cancel() }
        let request = try #require(try await nextTestValue(from: requests))
        #expect(request.httpMethod == method)

        let (stops, stopAcknowledged) = AsyncStream<Bool>.makeStream()
        switch cancellation {
            case .stop:
                provider.stopAccountSessionForgettingPassword(false) { stopped in
                    stopAcknowledged.yield(stopped)
                    stopAcknowledged.finish()
                }
            case .caller:
                progress.cancel()
        }

        let reply = try #require(try await nextTestValue(from: replies))
        #expect(!reply.receivedValue)
        #expect(reply.heldLease)
        #expect(database.itemMetadata(identifier)?.status == Status.normal.rawValue)
        switch cancellation {
            case .stop:
                #expect((reply.error as? NSFileProviderError)?.code == .serverUnreachable)
                #expect(!progress.isCancelled)
                #expect(try await nextTestValue(from: stops) == true)
                #expect(session.retainLease() == nil)
            case .caller:
                #expect((reply.error as? CocoaError)?.code == .userCancelled)
                #expect(progress.isCancelled)
        }
    }
}
