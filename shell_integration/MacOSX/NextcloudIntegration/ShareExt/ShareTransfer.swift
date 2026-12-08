// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import NextcloudKit

struct ShareCredentials: Codable, Sendable {
    let serverURL: String
    let username: String
    let userID: String
    let password: String
    let userAgent: String
    let canCreateLink: Bool
}

struct ShareRemoteFolder: Hashable, Sendable {
    static let root = Self(pathComponents: [])

    let pathComponents: [String]

    var name: String { pathComponents.last ?? String(localized: "Home") }
}

struct ShareUploadedFile: Sendable {
    let fileName: String
    fileprivate let pathComponents: [String]
    fileprivate let transferID: UUID
    fileprivate let ocId: String?
}

final class ShareTransfer: Sendable {
    private enum UploadResult {
        case created(ocId: String?)
        case collision
    }

    enum TransferError: LocalizedError, Equatable {
        case invalidAccount
        case invalidName
        case invalidAttachment
        case invalidFolderResponse
        case encryptedFolder
        case readOnlyFolder
        case namesInUse
        case linkUnavailable
        case uploadedFileChanged
        case invalidLink
        case linkCleanupFailed
        case server(String)

        var errorDescription: String? {
            switch self {
            case .invalidAccount: String(localized: "The Nextcloud account details are invalid.")
            case .invalidName: String(localized: "The file or folder name is invalid.")
            case .invalidAttachment: String(localized: "Only regular files can be uploaded.")
            case .invalidFolderResponse: String(localized: "The server did not return the requested folder.")
            case .encryptedFolder: String(localized: "End-to-end encrypted folders cannot receive files from the Share menu.")
            case .readOnlyFolder: String(localized: "You do not have permission to upload files to this folder.")
            case .namesInUse: String(localized: "No available name was found for this file.")
            case .linkUnavailable: String(localized: "A public link is unavailable for this upload.")
            case .uploadedFileChanged: String(localized: "Could not verify that the public link belongs to the uploaded file.")
            case .invalidLink: String(localized: "The server did not return a valid public link.")
            case .linkCleanupFailed: String(localized: "Could not remove the temporary link. Remove it from the file’s sharing settings.")
            case .server(let message): message
            }
        }
    }

    private static let maximumNameAttempts = 100
    private static let maximumChunkedNameAttempts = 3
    private static let chunkedUploadThreshold = 100 * 1024 * 1024
    private static let chunkSize = 10 * 1024 * 1024
    private static let cleanupTimeout: TimeInterval = 5
    private static let createFilePermission: Character = "C"

    private let kit: NextcloudKit
    private let account: String
    private let davRoot: URL
    private let chunkUploadsPath: String
    private let canCreateLink: Bool
    private let transferID: UUID

    init(credentials: ShareCredentials, kit: NextcloudKit = .shared, transferID: UUID = UUID()) throws {
        guard var server = URLComponents(string: credentials.serverURL),
              let scheme = server.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = server.host,
              !host.isEmpty,
              server.user == nil,
              server.password == nil,
              server.query == nil,
              server.fragment == nil,
              !credentials.username.isEmpty,
              !credentials.password.isEmpty,
              Self.isValidComponent(credentials.userID)
        else {
            throw TransferError.invalidAccount
        }

        while server.percentEncodedPath.hasSuffix("/") {
            server.percentEncodedPath.removeLast()
        }
        guard let serverURL = server.url,
              let serverString = serverURL.absoluteString.removingPercentEncoding
        else {
            throw TransferError.invalidAccount
        }

        self.kit = kit
        self.transferID = transferID
        account = transferID.uuidString
        canCreateLink = credentials.canCreateLink
        chunkUploadsPath = serverString + NKDav.basePath + "uploads/" + credentials.userID
        davRoot = serverURL
            .appending(component: "remote.php")
            .appending(component: "dav")
            .appending(component: "files")
            .appending(component: credentials.userID)

        // NextcloudKit encodes its string URL inputs before sending requests.
        kit.appendSession(
            account: account,
            urlBase: serverString,
            user: credentials.username,
            userId: credentials.userID,
            password: credentials.password,
            userAgent: credentials.userAgent,
            groupIdentifier: ""
        )
    }

    deinit {
        kit.nkCommonInstance.nksessions.remove(account: account)
    }

    func listFolders(in folder: ShareRemoteFolder = .root) async throws -> [ShareRemoteFolder] {
        let (url, _, entries) = try await readFolder(folder, depth: "1")
        let parentPath = url.path(percentEncoded: false) + "/"
        return entries.compactMap { entry in
            guard entry.directory,
                  !entry.e2eEncrypted,
                  entry.path.utf8.elementsEqual(parentPath.utf8),
                  Self.isValidComponent(entry.fileName)
            else {
                return nil
            }
            return ShareRemoteFolder(pathComponents: folder.pathComponents + [entry.fileName])
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func upload(
        file: URL,
        named fileName: String,
        to folder: ShareRemoteFolder,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> ShareUploadedFile {
        guard Self.isValidComponent(fileName) else {
            throw TransferError.invalidName
        }
        guard file.isFileURL,
              let metadata = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              metadata.isRegularFile == true,
              metadata.isSymbolicLink == false,
              let fileSize = metadata.fileSize
        else {
            throw TransferError.invalidAttachment
        }

        var usesChunks = fileSize > Self.chunkedUploadThreshold
        let depth = usesChunks ? "1" : "0"
        let (destination, directory, entries) = try await readFolder(folder, depth: depth)
        guard directory.permissions.contains(Self.createFilePermission) else {
            throw TransferError.readOnlyFolder
        }

        let destinationPath = destination.path(percentEncoded: false) + "/"
        let occupiedNames = Set(entries.filter { $0.path.utf8.elementsEqual(destinationPath.utf8) }.map(\.fileName))
        var remainingChunkedAttempts = Self.maximumChunkedNameAttempts
        for attempt in 1...Self.maximumNameAttempts {
            let candidate = Self.candidateName(for: fileName, attempt: attempt)
            var result: UploadResult?
            if usesChunks {
                guard !occupiedNames.contains(candidate) else { continue }
                guard remainingChunkedAttempts > 0 else { break }
                remainingChunkedAttempts -= 1
                do {
                    result = try await uploadInChunks(file, named: candidate, to: destination, progress: progress)
                } catch let error as NKError where error.kind == .localStorageFull {
                    usesChunks = false
                }
            }
            if !usesChunks {
                let url = destination.appending(component: candidate)
                result = try await uploadWithPUT(file, to: url, progress: progress)
            }
            guard case .created(let ocId)? = result else { continue }
            progress(1)
            return ShareUploadedFile(
                fileName: candidate,
                pathComponents: folder.pathComponents + [candidate],
                transferID: transferID,
                ocId: ocId
            )
        }

        throw TransferError.namesInUse
    }

    private func uploadWithPUT(
        _ file: URL,
        to destination: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> UploadResult {
        let result = try await request { cancellation in
            await kit.uploadAsync(
                serverUrlFileName: destination,
                fileNameLocalPath: file.path,
                account: account,
                options: NKRequestOptions(customHeader: ["If-None-Match": "*"]),
                taskHandler: cancellation.register,
                progressHandler: { progress($0.fractionCompleted) }
            )
        }
        if result.error == .success {
            return .created(ocId: result.response?.response?.value(forHTTPHeaderField: "OC-FileID"))
        }
        try Task.checkCancellation()
        if result.response?.response?.statusCode == 412 {
            return .collision
        }
        throw TransferError.server(result.error.errorDescription)
    }

    private func uploadInChunks(
        _ file: URL,
        named candidate: String,
        to destination: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> UploadResult {
        try Task.checkCancellation()
        let chunkID = UUID().uuidString
        let chunks = FileManager.default.temporaryDirectory.appending(component: chunkID, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: chunks, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: chunks) }

        do {
            let result = try await kit.uploadChunkAsync(
                directory: file.deletingLastPathComponent().path,
                fileChunksOutputDirectory: chunks.path,
                fileName: file.lastPathComponent,
                destinationFileName: candidate,
                date: nil,
                creationDate: nil,
                serverUrl: destination.absoluteString.removingPercentEncoding ?? destination.absoluteString,
                chunkFolder: chunkID,
                filesChunk: [],
                chunkSize: Self.chunkSize,
                account: account,
                overwrite: false,
                uploadProgressHandler: { _, _, fraction in progress(fraction) }
            )
            // shortcut: NextcloudKit only sets urlBase on PROPFIND readback. Use explicit provenance when the SDK exposes it.
            let ocId = result.file.flatMap { $0.urlBase.isEmpty ? $0.ocId : nil }
            return .created(ocId: ocId)
        } catch {
            let chunkFolder = chunkUploadsPath + "/" + chunkID
            await Task {
                _ = await kit.deleteFileOrFolderAsync(
                    serverUrlFileName: chunkFolder,
                    account: account,
                    options: NKRequestOptions(timeout: Self.cleanupTimeout)
                )
            }.value
            try Task.checkCancellation()
            guard let error = error as? NKError else { throw error }
            if error.errorCode == 412 {
                return .collision
            }
            if error.kind == .localStorageFull {
                throw error
            }
            throw TransferError.server(error.errorDescription)
        }
    }

    func createLink(for file: ShareUploadedFile) async throws -> URL {
        guard canCreateLink, file.transferID == transferID, let ocId = file.ocId, !ocId.isEmpty else {
            throw TransferError.linkUnavailable
        }

        let fileID = try await verifiedFileID(for: file, ocId: ocId)
        let marker = UUID().uuidString
        let password = UUID().uuidString + "Aa1!"
        let share: NKShare = try await request { cancellation in
            try await withCheckedThrowingContinuation { continuation in
                kit.createShare(
                    path: "/" + file.pathComponents.joined(separator: "/"),
                    shareType: NKShare.ShareType.publicLink.rawValue,
                    shareWith: nil,
                    note: marker,
                    password: password,
                    account: account,
                    taskHandler: cancellation.register
                ) { _, share, _, error in
                    guard error == .success else {
                        continuation.resume(throwing: TransferError.server(error.errorDescription))
                        return
                    }
                    guard let share else {
                        continuation.resume(throwing: TransferError.invalidLink)
                        return
                    }
                    continuation.resume(returning: share)
                }
            }
        }

        // A server may return an existing share instead of creating one.
        guard share.idShare > 0, share.note == marker else {
            throw TransferError.invalidLink
        }

        do {
            try Task.checkCancellation()
            guard share.fileSource == fileID else { throw TransferError.uploadedFileChanged }
            guard !share.password.isEmpty,
                  let url = URL(string: share.url),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "https" || scheme == "http",
                  url.host != nil else {
                throw TransferError.invalidLink
            }

            try await makeLinkPublic(shareID: share.idShare, fileID: fileID)
            try Task.checkCancellation()
            return url
        } catch {
            let cleanup = await Task {
                await kit.deleteShareAsync(
                    idShare: share.idShare,
                    account: account,
                    options: NKRequestOptions(timeout: Self.cleanupTimeout)
                )
            }.value
            if cleanup.error != .success {
                throw TransferError.linkCleanupFailed
            }
            throw error
        }
    }

    private func verifiedFileID(for file: ShareUploadedFile, ocId: String) async throws -> Int {
        let url = file.pathComponents.reduce(davRoot) { $0.appending(component: $1) }
        let result = try await request { cancellation in
            await kit.readFileOrFolderAsync(
                serverUrlFileName: url.absoluteString.removingPercentEncoding ?? url.absoluteString,
                depth: "0",
                account: account,
                options: NKRequestOptions(createProperties: [.resourcetype, .id, .fileid]),
                taskHandler: cancellation.register
            )
        }
        try Task.checkCancellation()
        guard result.error == .success,
              let files = result.files,
              files.count == 1,
              let item = files.first,
              !item.directory,
              item.ocId.utf8.elementsEqual(ocId.utf8),
              let fileID = Int(item.fileId),
              fileID > 0 else {
            throw TransferError.uploadedFileChanged
        }
        return fileID
    }

    private func makeLinkPublic(shareID: Int, fileID: Int) async throws {
        let result = try await request { cancellation in
            // Send only password and note so the server's default expiration and permissions survive.
            await kit.generalWithEndpointAsync(
                "ocs/v2.php/apps/files_sharing/api/v1/shares/\(shareID)?password=&note=",
                account: account,
                method: "PUT",
                taskHandler: cancellation.register
            )
        }
        try Task.checkCancellation()
        guard result.error == .success,
              let data = result.responseData?.data,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ocs = root["ocs"] as? [String: Any],
              let meta = ocs["meta"] as? [String: Any],
              meta["statuscode"] as? Int == 200,
              let share = ocs["data"] as? [String: Any],
              share["file_source"] as? Int == fileID,
              share["password"] is NSNull || share["password"] as? String == "",
              share["note"] as? String == "" else {
            throw TransferError.invalidLink
        }
    }

    private func readFolder(_ folder: ShareRemoteFolder, depth: String) async throws -> (URL, NKFile, [NKFile]) {
        guard folder.pathComponents.allSatisfy(Self.isValidComponent) else {
            throw TransferError.invalidName
        }
        let url = folder.pathComponents.reduce(davRoot) { $0.appending(component: $1) }
        let decodedURL = url.absoluteString.removingPercentEncoding ?? url.absoluteString
        let result = try await request { cancellation in
            await kit.readFileOrFolderAsync(
                serverUrlFileName: decodedURL,
                depth: depth,
                account: account,
                options: NKRequestOptions(createProperties: [.resourcetype, .permissions, .isencrypted]),
                taskHandler: cancellation.register
            )
        }
        try Task.checkCancellation()
        guard result.error == .success else {
            throw TransferError.server(result.error.errorDescription)
        }

        let expectedParent = url.deletingLastPathComponent().path(percentEncoded: false)
        guard let entries = result.files,
              let directory = entries.first(where: { entry in
                  entry.directory
                      && entry.path.utf8.elementsEqual(expectedParent.utf8)
                      && (entry.fileName.utf8.elementsEqual(url.lastPathComponent.utf8) || entry.serverUrl == decodedURL)
              })
        else {
            throw TransferError.invalidFolderResponse
        }
        guard !directory.e2eEncrypted else {
            throw TransferError.encryptedFolder
        }
        return (url, directory, entries)
    }

    private func request<T>(_ operation: (RequestCancellation) async throws -> T) async throws -> T {
        let cancellation = RequestCancellation()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            do {
                return try await operation(cancellation)
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private static func isValidComponent(_ component: String) -> Bool {
        !component.isEmpty
            && component != "."
            && component != ".."
            && !component.contains("/")
            && !component.contains("\\")
            && !component.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static func candidateName(for name: String, attempt: Int) -> String {
        guard attempt > 1 else { return name }
        let pathExtension = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        let numberedName = "\(base) (\(attempt))"
        return pathExtension.isEmpty ? numberedName : "\(numberedName).\(pathExtension)"
    }

    private final class RequestCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionTask?
        private var isCancelled = false

        func register(_ task: URLSessionTask) {
            let shouldCancel = lock.withLock {
                guard !isCancelled else { return true }
                self.task = task
                return false
            }
            if shouldCancel {
                task.cancel()
            }
        }

        func cancel() {
            let task = lock.withLock {
                isCancelled = true
                return self.task
            }
            task?.cancel()
        }
    }
}
