// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Alamofire
import Foundation
@testable import NextcloudKit
@testable import ShareExtCore
import Testing

struct ShareTransferTests {
    private static let davRootPath = "/cloud%20space/remote.php/dav/files/dav-user"
    private static let ocsSharePath = "/cloud space/ocs/v2.php/apps/files_sharing/api/v1/shares"

    @Test func listsUnencryptedChildFoldersUnderTheAccountWebroot() async throws {
        let root = Self.davRootPath
        let folder = root + "/A%20%2B%20B"
        let fixture = try Fixture { request in
            #expect(request.request.httpMethod == "PROPFIND")
            #expect(request.request.value(forHTTPHeaderField: "Depth") == "1")
            let path = request.request.url?.path(percentEncoded: false)
            if path == root.removingPercentEncoding {
                Self.respondListing(
                    request,
                    entries: [
                        Self.directory(root),
                        Self.directory(folder),
                        Self.directory(root + "/encrypted", encrypted: true),
                        Self.directory(root + "/excluded/child"),
                        Self.directory(root + "/encoded%2Fslash")
                    ]
                )
            } else if path == folder.removingPercentEncoding {
                Self.respondListing(request, entries: [Self.directory(folder), Self.directory(folder + "/Budget")])
            } else {
                request.respond(status: 404)
                Issue.record("Unexpected folder URL")
            }
        }
        defer { fixture.cleanUp() }

        let folders = try await fixture.transfer.listFolders()
        #expect(folders.map(\.pathComponents) == [["A + B"]])
        let folderToBrowse = try #require(folders.first)
        let subfolders = try await fixture.transfer.listFolders(in: folderToBrowse)
        #expect(subfolders.map(\.pathComponents) == [["A + B", "Budget"]])
    }

    @Test func putCreatesOnlyIfAbsentAndSharesTheFinalRemoteName() async throws {
        let root = Self.davRootPath
        let finalName = "Prices 100% (2).pdf"
        let fixture = try Fixture { request in
            let path = request.request.url?.path(percentEncoded: false)
            switch request.request.httpMethod {
            case "PROPFIND":
                #expect(request.request.value(forHTTPHeaderField: "Depth") == "0")
                Self.respondListing(request, entries: [Self.directory(root)])
            case "PUT":
                #expect(request.request.value(forHTTPHeaderField: "If-None-Match") == "*")
                #expect(request.request.value(forHTTPHeaderField: "Authorization") == "Basic bG9naW46cGFzc3dvcmQ=")
                if path?.hasSuffix("/Prices 100%.pdf") == true {
                    request.respond(status: 412)
                } else {
                    #expect(path?.hasSuffix("/" + finalName) == true)
                    request.respond(status: 201)
                }
            case "POST":
                #expect(path == Self.ocsSharePath)
                #expect(request.request.value(forHTTPHeaderField: "OCS-APIRequest") == "true")
                let body = Self.readBody(request.request)
                let parameters = URLComponents(string: "?" + body)?.queryItems ?? []
                #expect(parameters.contains(URLQueryItem(name: "path", value: "/" + finalName)))
                #expect(parameters.contains(URLQueryItem(name: "shareType", value: "3")))
                #expect(parameters.contains(URLQueryItem(name: "permissions", value: "1")))
                request.respond(
                    status: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(#"{"ocs":{"meta":{"statuscode":200},"data":{"url":"https://share.example.invalid/s/token"}}}"#.utf8)
                )
            default:
                request.respond(status: 500)
                Issue.record("Unexpected upload request")
            }
        }
        defer { fixture.cleanUp() }

        let file = try fixture.file()
        let uploaded = try await fixture.transfer.upload(file: file, named: "Prices 100%.pdf", to: .root)
        #expect(uploaded.fileName == finalName)
        let link = try await fixture.transfer.createLink(for: uploaded)
        #expect(link.absoluteString == "https://share.example.invalid/s/token")
    }

    @Test(arguments: [true, false]) func refusesEncryptedAndReadOnlyTargets(encrypted: Bool) async throws {
        let path = Self.davRootPath + "/restricted"
        let fixture = try Fixture { request in
            #expect(request.request.httpMethod == "PROPFIND")
            Self.respondListing(
                request,
                entries: [Self.directory(path, encrypted: encrypted, permissions: encrypted ? "CK" : "G")]
            )
        }
        defer { fixture.cleanUp() }
        let file = try fixture.file()
        let expected: ShareTransfer.TransferError = encrypted ? .encryptedFolder : .readOnlyFolder
        await #expect(throws: expected) {
            try await fixture.transfer.upload(file: file, named: "file.txt", to: ShareRemoteFolder(pathComponents: ["restricted"]))
        }
    }

    @Test func rejectsMalformedFolderDataAndUnsafePaths() async throws {
        let fixture = try Fixture { request in
            #expect(request.request.httpMethod == "PROPFIND")
            request.respond(status: 207, headers: ["Content-Type": "application/xml"], body: Data("<bad/>".utf8))
        }
        defer { fixture.cleanUp() }
        await #expect(throws: ShareTransfer.TransferError.invalidFolderResponse) {
            try await fixture.transfer.listFolders()
        }
        await #expect(throws: ShareTransfer.TransferError.invalidName) {
            try await fixture.transfer.listFolders(in: ShareRemoteFolder(pathComponents: [".."]))
        }
        let file = try fixture.file()
        await #expect(throws: ShareTransfer.TransferError.invalidName) {
            try await fixture.transfer.upload(file: file, named: "other/file.txt", to: .root)
        }
    }

    @Test func serverPutFailureDoesNotRetryOnAnotherName() async throws {
        let fixture = try Fixture { request in
            switch request.request.httpMethod {
            case "PROPFIND":
                Self.respondListing(request, entries: [Self.directory(Self.davRootPath)])
            case "PUT":
                #expect(request.request.url?.lastPathComponent == "file.txt")
                request.respond(status: 403)
            default:
                request.respond(status: 500)
                Issue.record("Unexpected upload request")
            }
        }
        defer { fixture.cleanUp() }
        let file = try fixture.file()
        await #expect(throws: ShareTransfer.TransferError.self) {
            try await fixture.transfer.upload(file: file, named: "file.txt", to: .root)
        }
    }

    @Test(.enabled(if: chunkedStorageAvailable)) func largeAttachmentsAssembleWithOverwriteDisabled() async throws {
        let root = Self.davRootPath
        let chunkPrefix = "/cloud space/remote.php/dav/uploads/dav-user/"
        let fixture = try Fixture { request in
            let path = request.request.url?.path(percentEncoded: false) ?? ""
            switch request.request.httpMethod {
            case "PROPFIND" where path.hasPrefix(chunkPrefix):
                request.respond(status: 404)
            case "PROPFIND":
                #expect(request.request.value(forHTTPHeaderField: "Depth") == "1")
                Self.respondListing(request, entries: [Self.directory(root), Self.directory(root + "/movie.mov")])
            case "MKCOL", "PUT":
                #expect(path.hasPrefix(chunkPrefix))
                request.respond(status: 201)
            case "MOVE":
                #expect(path.hasPrefix(chunkPrefix))
                #expect(request.request.value(forHTTPHeaderField: "Overwrite") == "F")
                let destination = request.request.value(forHTTPHeaderField: "Destination").flatMap(URL.init(string:))
                #expect(destination?.lastPathComponent == "movie (2).mov")
                #expect(destination?.deletingLastPathComponent().pathComponents == URL(string: "https://example.invalid" + root)?.pathComponents)
                request.respond(status: 201, headers: ["OC-FileID": "00000123ocid"])
            default:
                request.respond(status: 500)
                Issue.record("Unexpected chunked upload request")
            }
        }
        defer { fixture.cleanUp() }
        let file = try fixture.file(size: 101 * 1024 * 1024)
        let uploaded = try await fixture.transfer.upload(file: file, named: "movie.mov", to: .root)
        #expect(uploaded.fileName == "movie (2).mov")
    }

    private static var chunkedStorageAvailable: Bool {
        let directory = FileManager.default.temporaryDirectory
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        let minimumStorage = 3 * 101 * 1024 * 1024
        return values?.volumeAvailableCapacityForImportantUsage ?? 0 > minimumStorage
    }

    @Test(.timeLimit(.minutes(1))) func cancellingAnUploadStopsItsNetworkTask() async throws {
        let (started, writer) = AsyncStream<Void>.makeStream()
        let (stopped, stopWriter) = AsyncStream<Void>.makeStream()
        let fixture = try Fixture(
            start: { request in
                if request.request.httpMethod == "PROPFIND" {
                    Self.respondListing(request, entries: [Self.directory(Self.davRootPath)])
                } else {
                    #expect(request.request.httpMethod == "PUT")
                    writer.yield()
                }
            },
            stop: { request in
                if request.httpMethod == "PUT" {
                    stopWriter.yield()
                }
            }
        )
        defer { fixture.cleanUp() }
        let file = try fixture.file()
        let upload = Task {
            defer { writer.finish() }
            return try await fixture.transfer.upload(file: file, named: "file.txt", to: .root)
        }
        defer { upload.cancel() }
        var startEvents = started.makeAsyncIterator()
        guard await startEvents.next() != nil else {
            _ = try await upload.value
            Issue.record("The upload did not start a PUT")
            return
        }
        upload.cancel()
        await #expect(throws: CancellationError.self) { try await upload.value }
        var stopEvents = stopped.makeAsyncIterator()
        #expect(await stopEvents.next() != nil)
    }

    private static func respondListing(_ request: ShareTransferHTTPStub, entries: [String]) {
        let body = "<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\" xmlns:nc=\"http://nextcloud.org/ns\">"
            + entries.joined() + "</d:multistatus>"
        request.respond(status: 207, headers: ["Content-Type": "application/xml"], body: Data(body.utf8))
    }

    private static func directory(_ path: String, encrypted: Bool = false, permissions: String = "RDNVCK") -> String {
        """
        <d:response><d:href>\(path)/</d:href><d:propstat>
            <d:prop><d:resourcetype><d:collection/></d:resourcetype>
                <oc:permissions>\(permissions)</oc:permissions>
                <nc:is-encrypted>\(encrypted ? 1 : 0)</nc:is-encrypted></d:prop>
            <d:status>HTTP/1.1 200 OK</d:status>
        </d:propstat></d:response>
        """
    }

    private static func readBody(_ request: URLRequest) -> String {
        if let body = request.httpBody {
            return String(decoding: body, as: UTF8.self)
        }
        guard let stream = request.httpBodyStream else { return "" }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var bytes = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&bytes, maxLength: bytes.count)
            guard count > 0 else { break }
            body.append(contentsOf: bytes.prefix(count))
        }
        return String(decoding: body, as: UTF8.self)
    }

    private struct Fixture {
        let host = UUID().uuidString.lowercased() + ".example.invalid"
        let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        let transfer: ShareTransfer

        init(start: @escaping @Sendable (ShareTransferHTTPStub) -> Void, stop: @escaping @Sendable (URLRequest) -> Void = { _ in }) throws {
            let id = UUID()
            let server = "https://" + host + "/cloud%20space/"
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ShareTransferHTTPStub.self]
            let kit = NextcloudKit()
            kit.nkCommonInstance.nksessions.append(NKSession(
                nkCommonInstance: kit.nkCommonInstance,
                urlBase: server,
                user: "login",
                userId: "dav-user",
                password: "password",
                account: id.uuidString,
                userAgent: "ShareTransferTests",
                groupIdentifier: "",
                httpMaximumConnectionsPerHost: 1,
                httpMaximumConnectionsPerHostInDownload: 1,
                httpMaximumConnectionsPerHostInUpload: 1,
                sessionDataOverride: Alamofire.Session(configuration: configuration)
            ))
            let credentials = ShareCredentials(
                serverURL: server,
                username: "login",
                userID: "dav-user",
                password: "password",
                userAgent: "ShareTransferTests",
                canCreateLink: true
            )
            transfer = try ShareTransfer(credentials: credentials, kit: kit, transferID: id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            ShareTransferHTTPStub.install(.init(start: start, stop: stop), for: host)
        }

        func file(size: UInt64? = nil) throws -> URL {
            let file = folder.appending(component: "attachment.txt")
            try Data("document".utf8).write(to: file)
            if let size {
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                try handle.truncate(atOffset: size)
            }
            return file
        }

        func cleanUp() {
            ShareTransferHTTPStub.remove(for: host)
            try? FileManager.default.removeItem(at: folder)
        }
    }
}
