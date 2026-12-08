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
                if path == root.removingPercentEncoding {
                    Self.respondListing(request, entries: [Self.directory(root)])
                } else {
                    #expect(path?.hasSuffix("/" + finalName) == true)
                    Self.respondListing(request, entries: [Self.fileEntry(root + "/Prices%20100%25%20%282%29.pdf", id: 123)])
                }
            case "PUT" where path == Self.ocsSharePath + "/7":
                Self.respondPublicLinkUpdate(request, fileID: 123)
            case "PUT":
                #expect(request.request.value(forHTTPHeaderField: "If-None-Match") == "*")
                #expect(request.request.value(forHTTPHeaderField: "Authorization") == "Basic bG9naW46cGFzc3dvcmQ=")
                if path?.hasSuffix("/Prices 100%.pdf") == true {
                    request.respond(status: 412)
                } else {
                    #expect(path?.hasSuffix("/" + finalName) == true)
                    request.respond(status: 201, headers: ["OC-FileID": "00000123instance"])
                }
            case "POST":
                #expect(path == Self.ocsSharePath)
                #expect(request.request.value(forHTTPHeaderField: "OCS-APIRequest") == "true")
                let body = Self.readBody(request.request)
                let parameters = URLComponents(string: "?" + body)?.queryItems ?? []
                #expect(parameters.contains(URLQueryItem(name: "path", value: "/" + finalName)))
                #expect(parameters.contains(URLQueryItem(name: "shareType", value: "3")))
                #expect(parameters.contains(URLQueryItem(name: "permissions", value: "1")))
                let marker = parameters.first { $0.name == "note" }?.value ?? ""
                #expect(UUID(uuidString: marker) != nil)
                #expect(parameters.first { $0.name == "password" }?.value?.isEmpty == false)
                Self.respondShare(request, fileID: 123, note: marker, password: "redacted")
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

    @Test(arguments: [true, false]) func rejectsUnverifiedUploadBeforeCreatingShare(hasUploadReceipt: Bool) async throws {
        let root = Self.davRootPath
        let fixture = try Fixture { request in
            let path = request.request.url?.path(percentEncoded: false)
            switch request.request.httpMethod {
            case "PROPFIND" where path == root.removingPercentEncoding:
                Self.respondListing(request, entries: [Self.directory(root)])
            case "PROPFIND":
                #expect(hasUploadReceipt)
                Self.respondListing(request, entries: [Self.fileEntry(root + "/file.txt", id: 456)])
            case "PUT":
                let headers = hasUploadReceipt ? ["OC-FileID": "00000123instance"] : [:]
                request.respond(status: 201, headers: headers)
            default:
                request.respond(status: 500)
                Issue.record("ShareExt must not create a link for an unverified file")
            }
        }
        defer { fixture.cleanUp() }
        let file = try fixture.file()
        let uploaded = try await fixture.transfer.upload(file: file, named: "file.txt", to: .root)
        let expected: ShareTransfer.TransferError = hasUploadReceipt ? .uploadedFileChanged : .linkUnavailable
        await #expect(throws: expected) {
            try await fixture.transfer.createLink(for: uploaded)
        }
    }

    @Test(arguments: [true, false]) func rejectsMismatchedShareAndDeletesOnlyOwnedDraft(isNewShare: Bool) async throws {
        let root = Self.davRootPath
        let (deletions, deleted) = AsyncStream<Void>.makeStream()
        let fixture = try Fixture { request in
            let path = request.request.url?.path(percentEncoded: false)
            switch request.request.httpMethod {
            case "PROPFIND" where path == root.removingPercentEncoding:
                Self.respondListing(request, entries: [Self.directory(root)])
            case "PROPFIND":
                Self.respondListing(request, entries: [Self.fileEntry(root + "/file.txt", id: 123)])
            case "PUT" where path?.hasSuffix("/file.txt") == true:
                request.respond(status: 201, headers: ["OC-FileID": "00000123instance"])
            case "POST":
                let body = Self.readBody(request.request)
                let parameters = URLComponents(string: "?" + body)?.queryItems ?? []
                let marker = parameters.first { $0.name == "note" }?.value ?? ""
                #expect(parameters.first { $0.name == "password" }?.value?.isEmpty == false)
                Self.respondShare(request, fileID: 456, note: isNewShare ? marker : "Existing link", password: "redacted")
            case "DELETE":
                #expect(path == Self.ocsSharePath + "/7")
                deleted.yield()
                request.respond(status: 200)
            default:
                request.respond(status: 500)
                Issue.record("ShareExt must not publish a link to a replacement file")
            }
        }
        defer { fixture.cleanUp() }
        let file = try fixture.file()
        let uploaded = try await fixture.transfer.upload(file: file, named: "file.txt", to: .root)
        let expected: ShareTransfer.TransferError = isNewShare ? .uploadedFileChanged : .invalidLink
        await #expect(throws: expected) {
            try await fixture.transfer.createLink(for: uploaded)
        }
        deleted.finish()
        var events = deletions.makeAsyncIterator()
        #expect((await events.next() != nil) == isNewShare)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func removesOwnedDraftWhenPublishingFails(cancelUpdate: Bool) async throws {
        let root = Self.davRootPath
        let (updates, updateStarted) = AsyncStream<Void>.makeStream()
        let (deletions, deleted) = AsyncStream<Void>.makeStream()
        let fixture = try Fixture { request in
            let path = request.request.url?.path(percentEncoded: false)
            switch request.request.httpMethod {
            case "PROPFIND" where path == root.removingPercentEncoding:
                Self.respondListing(request, entries: [Self.directory(root)])
            case "PROPFIND":
                Self.respondListing(request, entries: [Self.fileEntry(root + "/file.txt", id: 123)])
            case "PUT" where path?.hasSuffix("/file.txt") == true:
                request.respond(status: 201, headers: ["OC-FileID": "00000123instance"])
            case "POST":
                let body = Self.readBody(request.request)
                let parameters = URLComponents(string: "?" + body)?.queryItems ?? []
                let marker = parameters.first { $0.name == "note" }?.value ?? ""
                Self.respondShare(request, fileID: 123, note: marker, password: "redacted")
            case "PUT" where path == Self.ocsSharePath + "/7":
                if cancelUpdate {
                    updateStarted.yield()
                } else {
                    Self.respondShare(request, fileID: 123, note: "", password: "redacted")
                }
            case "DELETE":
                #expect(path == Self.ocsSharePath + "/7")
                deleted.yield()
                request.respond(status: 200)
            default:
                request.respond(status: 500)
                Issue.record("Unexpected share publication request")
            }
        }
        defer { fixture.cleanUp() }
        let file = try fixture.file()
        let uploaded = try await fixture.transfer.upload(file: file, named: "file.txt", to: .root)
        let publish = Task {
            defer { updateStarted.finish() }
            return try await fixture.transfer.createLink(for: uploaded)
        }
        defer { publish.cancel() }
        if cancelUpdate {
            var updateEvents = updates.makeAsyncIterator()
            guard await updateEvents.next() != nil else {
                _ = try await publish.value
                Issue.record("ShareExt did not attempt to publish the link")
                return
            }
            publish.cancel()
            await #expect(throws: CancellationError.self) { try await publish.value }
        } else {
            await #expect(throws: ShareTransfer.TransferError.invalidLink) { try await publish.value }
        }
        deleted.finish()
        var deleteEvents = deletions.makeAsyncIterator()
        #expect(await deleteEvents.next() != nil)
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

    enum MoveResponse {
        case receipt
        case noReceipt
        case pending
    }

    @Test(.enabled(if: chunkedStorageAvailable), arguments: [MoveResponse.receipt, .noReceipt, .pending])
    func largeAttachmentsAssembleWithOverwriteDisabled(moveResponse: MoveResponse) async throws {
        let hasMoveReceipt = moveResponse == .receipt
        let fileSize: UInt64 = 101 * 1024 * 1024
        let root = Self.davRootPath
        let chunkPrefix = "/cloud space/remote.php/dav/uploads/dav-user/"
        let fixture = try Fixture { request in
            let path = request.request.url?.path(percentEncoded: false) ?? ""
            switch request.request.httpMethod {
            case "PROPFIND" where request.request.url?.lastPathComponent == "movie (2).mov":
                Self.respondListing(request, entries: [Self.fileEntry(root + "/movie%20%282%29.mov", id: 123)])
            case "PROPFIND":
                #expect(request.request.value(forHTTPHeaderField: "Depth") == "1")
                Self.respondListing(request, entries: [Self.directory(root), Self.directory(root + "/movie.mov")])
            case "PUT" where path == Self.ocsSharePath + "/7":
                #expect(hasMoveReceipt)
                Self.respondPublicLinkUpdate(request, fileID: 123)
            case "MKCOL", "PUT":
                #expect(path.hasPrefix(chunkPrefix))
                #expect(request.request.value(forHTTPHeaderField: "OC-Total-Length") == String(fileSize))
                let destination = request.request.value(forHTTPHeaderField: "Destination").flatMap(URL.init(string:))
                #expect(destination?.lastPathComponent == "movie (2).mov")
                request.respond(status: 201)
            case "MOVE":
                #expect(path.hasPrefix(chunkPrefix))
                #expect(request.request.value(forHTTPHeaderField: "Overwrite") == "F")
                let destination = request.request.value(forHTTPHeaderField: "Destination").flatMap(URL.init(string:))
                #expect(destination?.lastPathComponent == "movie (2).mov")
                #expect(destination?.deletingLastPathComponent().pathComponents == URL(string: "https://example.invalid" + root)?.pathComponents)
                let headers = hasMoveReceipt ? ["OC-FileID": "00000123instance"] : [:]
                request.respond(status: moveResponse == .pending ? 202 : 201, headers: headers)
            case "POST":
                #expect(hasMoveReceipt)
                let body = Self.readBody(request.request)
                let parameters = URLComponents(string: "?" + body)?.queryItems ?? []
                let marker = parameters.first { $0.name == "note" }?.value ?? ""
                Self.respondShare(request, fileID: 123, note: marker, password: "redacted")
            default:
                request.respond(status: 500)
                Issue.record("Unexpected chunked upload request")
            }
        }
        defer { fixture.cleanUp() }
        let file = try fixture.file(size: fileSize)
        let uploaded = try await fixture.transfer.upload(file: file, named: "movie.mov", to: .root)
        #expect(uploaded.fileName == "movie (2).mov")
        if hasMoveReceipt {
            let link = try await fixture.transfer.createLink(for: uploaded)
            #expect(link.absoluteString == "https://share.example.invalid/s/token")
        } else {
            await #expect(throws: ShareTransfer.TransferError.linkUnavailable) {
                try await fixture.transfer.createLink(for: uploaded)
            }
        }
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

    private static func fileEntry(_ path: String, id: Int) -> String {
        """
        <d:response><d:href>\(path)</d:href><d:propstat>
            <d:prop><d:resourcetype/><oc:id>\(String(format: "%08d", id))instance</oc:id><oc:fileid>\(id)</oc:fileid></d:prop>
            <d:status>HTTP/1.1 200 OK</d:status>
        </d:propstat></d:response>
        """
    }

    private static func respondShare(_ request: ShareTransferHTTPStub, fileID: Int, note: String, password: String?) {
        let response: [String: Any] = ["ocs": [
            "meta": ["statuscode": 200],
            "data": [
                "id": "7",
                "file_source": fileID,
                "note": note,
                "password": password as Any? ?? NSNull(),
                "url": "https://share.example.invalid/s/token",
                "expiration": "2026-12-31 00:00:00",
            ],
        ]]
        request.respond(
            status: 200,
            headers: ["Content-Type": "application/json"],
            body: (try? JSONSerialization.data(withJSONObject: response)) ?? Data()
        )
    }

    private static func respondPublicLinkUpdate(_ request: ShareTransferHTTPStub, fileID: Int) {
        #expect(request.request.url?.path(percentEncoded: false) == Self.ocsSharePath + "/7")
        let parameters = request.request.url.flatMap {
            URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems
        }
        #expect(parameters == [URLQueryItem(name: "password", value: ""), URLQueryItem(name: "note", value: "")])
        Self.respondShare(request, fileID: fileID, note: "", password: nil)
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
            transfer = try ShareTransfer(
                credentials: credentials,
                kit: kit,
                transferID: id,
                uploadConfiguration: configuration
            )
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
