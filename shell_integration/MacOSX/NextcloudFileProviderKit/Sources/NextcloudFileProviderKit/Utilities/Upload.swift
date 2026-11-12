//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
import CryptoKit
import Foundation
import NextcloudCapabilitiesKit
import NextcloudKit

let defaultFileChunkSize = 104_857_600 // 100 MiB

func etagForConditionalWrite(_ header: String?) -> String? {
    guard let header else { return nil }
    let value = header.hasPrefix("\"") && header.hasSuffix("\"") ? String(header.dropFirst().dropLast()) : header
    guard !value.isEmpty,
          !value.hasPrefix("W/"),
          value.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.whitespacesAndNewlines)) == nil,
          !value.contains(where: { ["\"", "\\", "]", ","].contains($0) })
    else { return nil }
    return value
}

func contentUploadOptions(
    to remotePath: String,
    lockToken: String?,
    baseVersion: Data,
    fallbackVersion: String
) -> NKRequestOptions? {
    let headers: [String: String]
    if let token = lockToken,
       !token.isEmpty,
       !token.contains(where: { "<>()".contains($0) }),
       token.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.whitespacesAndNewlines)) == nil,
       let destination = remotePath.urlEncoded
    {
        // Acquiring a lock can change the ETag of the version being edited.
        let lockToken = token.hasPrefix("opaquelocktoken:") ? token : "opaquelocktoken:\(token)"
        headers = ["If": "<\(destination)> (<\(lockToken)>)"]
    } else {
        let version = baseVersion.isEmpty ? fallbackVersion : String(data: baseVersion, encoding: .utf8)
        guard let etag = etagForConditionalWrite(version) else { return nil }
        headers = ["If-Match": "\"\(etag)\""]
    }
    return NKRequestOptions(customHeader: headers, queue: .global(qos: .utility))
}

extension NKRequestOptions {
    func forChunkedUpload(to destination: String) -> (options: NKRequestOptions, overwrite: Bool)? {
        var headers = customHeader ?? [:]
        let overwrite = headers["If-None-Match"] != "*"
        if !overwrite {
            headers["If-None-Match"] = nil
        }
        if let match = headers.removeValue(forKey: "If-Match") {
            // SabreDAV drops tagged conditions whose ETag contains the closing delimiter.
            guard !match.unicodeScalars.contains("]"),
                  let etag = etagForConditionalWrite(match),
                  let path = destination.urlEncoded
            else { return nil }
            // An untagged If-Match would apply to the chunk or the assembly MOVE's source.
            let condition = "[\"\(etag)\"]"
            if let lockCondition = headers["If"] {
                guard lockCondition.hasSuffix(")") else { return nil }
                headers["If"] = lockCondition.dropLast() + " \(condition))"
            } else {
                headers["If"] = "<\(path)> (\(condition))"
            }
        }
        return (withUploadHeaders(headers), overwrite)
    }

    func withUploadHeaders(_ headers: [String: String]) -> NKRequestOptions {
        NKRequestOptions(
            endpoint: endpoint,
            version: version,
            customHeader: headers,
            customUserAgent: customUserAgent,
            contentType: contentType,
            e2eToken: e2eToken,
            timeout: timeout,
            taskDescription: taskDescription,
            createProperties: createProperties,
            removeProperties: removeProperties,
            checkInterceptor: checkInterceptor,
            paginate: paginate,
            paginateToken: paginateToken,
            paginateOffset: paginateOffset,
            paginateCount: paginateCount,
            queue: queue
        )
    }
}

/// The per-item prefix shared by every chunked-upload identifier for a given item, so stale chunk
/// bookkeeping from earlier versions of the same item can be swept without matching another item.
func chunkUploadIdentifierPrefix(forItemWithIdentifier itemIdentifier: String) -> String {
    let encodedIdentifier = Data(itemIdentifier.utf8)
        .map { String(format: "%02x", $0) }
        .joined()
    return encodedIdentifier + "_"
}

/// Derives a stable, *content-scoped* identifier for a chunked upload's server folder and its local
/// `RemoteFileChunk` bookkeeping.
///
/// The identity is `(item, size, modificationDate)`: the same content re-uploads under the same id,
/// so an interrupted transfer resumes and reuses the chunks already stored on the server. Any content
/// change yields a different id, so chunks from a previous version are never spliced into a different
/// one (see F3). The value is prefixed with an unambiguous encoding of the item id so stale sets
/// can be swept by prefix without collisions between identifiers such as `a` and `a_b`, or `a/b`
/// and `ab`.
///
/// When no modification date is available the content can't be bound to an id, so a per-attempt unique
/// id is used: this forgoes resume for that upload but never risks a bad splice. In the File Provider
/// model a real content change always bumps `contentModificationDate` (that is how the change was
/// detected), so equal `(size, modificationDate)` reliably means identical content.
func chunkUploadIdentifier(
    forItemWithIdentifier itemIdentifier: String, fileSize: Int64, modificationDate: Date?
) -> String {
    let prefix = chunkUploadIdentifierPrefix(forItemWithIdentifier: itemIdentifier)

    guard let modificationDate else {
        return prefix + UUID().uuidString
    }

    let mtimeSeconds = Int64(modificationDate.timeIntervalSince1970.rounded())
    return "\(prefix)\(fileSize)_\(mtimeSeconds)"
}

func upload(
    fileLocatedAt localFilePath: String,
    toRemotePath remotePath: String,
    usingRemoteInterface remoteInterface: RemoteInterface,
    withAccount account: Account,
    inChunksSized chunkSize: Int? = nil,
    forItemWithIdentifier itemIdentifier: String,
    dbManager: FilesDatabaseManager,
    progress: Progress = Progress(),
    creationDate: Date? = nil,
    modificationDate: Date? = nil,
    options: NKRequestOptions = .init(queue: .global(qos: .utility)),
    log: any FileProviderLogging,
    requestHandler: @Sendable @escaping (UploadRequest) -> Void = { _ in },
    taskHandler: @Sendable @escaping (URLSessionTask) -> Void = { _ in },
    progressHandler: @Sendable @escaping (Progress) -> Void = { _ in },
    chunkUploadCompleteHandler: @Sendable @escaping (_ fileChunk: RemoteFileChunk) -> Void = { _ in }
) async -> (
    ocId: String?,
    etag: String?,
    date: Date?,
    size: Int64?,
    remoteError: NKError
) {
    await NetworkOperationCancellation(log: log).run(progress: progress) { cancellation in
        let operation = SyncOperations.Operation.current
        operation?.setUploadCancellation { cancellation.cancel(forAccountChange: true) }
        defer { operation?.setUploadCancellation(nil) }

        var result = await performUpload(
            fileLocatedAt: localFilePath,
            toRemotePath: remotePath,
            usingRemoteInterface: remoteInterface,
            withAccount: account,
            inChunksSized: chunkSize,
            forItemWithIdentifier: itemIdentifier,
            dbManager: dbManager,
            cancellation: cancellation,
            creationDate: creationDate,
            modificationDate: modificationDate,
            options: options,
            log: log,
            requestHandler: { request in
                cancellation.register(request: request, canPause: { dbManager.syncOperations.isAcceptingWork })
                requestHandler(request)
            },
            taskHandler: { task in
                cancellation.register(task: task)
                taskHandler(task)
            },
            progressHandler: progressHandler,
            chunkUploadCompleteHandler: chunkUploadCompleteHandler
        )
        if cancellation.wasCancelledForAccountChange, result.remoteError.isCancelledError {
            result.remoteError = NKError(error: URLError(.timedOut))
        }
        // A completed guarded edit needs a version the next write can use.
        if options.customHeader?["If-Match"] != nil || options.customHeader?["If"] != nil {
            result.etag = etagForConditionalWrite(result.etag)
        }
        return result
    }
}

private func performUpload(
    fileLocatedAt localFilePath: String,
    toRemotePath remotePath: String,
    usingRemoteInterface remoteInterface: RemoteInterface,
    withAccount account: Account,
    inChunksSized chunkSize: Int?,
    forItemWithIdentifier itemIdentifier: String,
    dbManager: FilesDatabaseManager,
    cancellation: NetworkOperationCancellation,
    creationDate: Date?,
    modificationDate: Date?,
    options: NKRequestOptions,
    log: any FileProviderLogging,
    requestHandler: @Sendable @escaping (UploadRequest) -> Void,
    taskHandler: @Sendable @escaping (URLSessionTask) -> Void,
    progressHandler: @Sendable @escaping (Progress) -> Void,
    chunkUploadCompleteHandler: @Sendable @escaping (RemoteFileChunk) -> Void
) async -> (ocId: String?, etag: String?, date: Date?, size: Int64?, remoteError: NKError) {
    let uploadLogger = FileProviderLogger(category: "upload", log: log)

    guard !cancellation.isCancelled, !Task.isCancelled else {
        return (nil, nil, nil, nil, NKError(error: URLError(.cancelled)))
    }

    let fileSize =
        (try? FileManager.default.attributesOfItem(atPath: localFilePath)[.size] as? Int64) ?? 0

    // Pre-flight quota check: a depth-0 PROPFIND on the destination's parent picks up
    // the user-level quota plus any tighter per-folder quota (group folders, external
    // shares). Failing fast here keeps multi-GB chunked uploads from running for minutes
    // before being rejected by a final 507. See nextcloud/desktop#9598.

    if let lastSlash = remotePath.lastIndex(of: "/") {
        let parentRemotePath = String(remotePath[..<lastSlash])

        if !parentRemotePath.isEmpty {
            let writeConditions = ["If-Match", "If-None-Match", "If"]
            let headers = (options.customHeader ?? [:]).filter { !writeConditions.contains($0.key) }
            let (_, files, _, propfindError) = await remoteInterface.enumerate(
                remotePath: parentRemotePath,
                depth: .target,
                showHiddenFiles: true,
                includeHiddenFiles: [],
                requestBody: nil,
                account: account,
                options: options.withUploadHeaders(headers),
                taskHandler: taskHandler
            )

            guard !cancellation.isCancelled, !Task.isCancelled else {
                return (nil, nil, nil, nil, NKError(error: URLError(.cancelled)))
            }

            if propfindError == .success, let availableBytes = files.first?.quotaAvailableBytes, availableBytes >= 0, fileSize > availableBytes {
                uploadLogger.info("Refusing upload: file size \(fileSize) bytes exceeds available server quota of \(availableBytes) bytes.", [.url: remotePath])

                return (nil, nil, nil, nil, NKError(statusCode: 507, fallbackDescription: "Insufficient quota on the server."))
            } else if propfindError != .success {
                uploadLogger.info("Could not check available quota. Proceeding with upload anyway.", [.error: propfindError, .url: parentRemotePath])
            }
        }
    }

    let chunkSize = await {
        if let chunkSize {
            uploadLogger.info("Using provided chunkSize: \(chunkSize)")
            return chunkSize
        }

        let (_, capabilities, _, error) = await remoteInterface.currentCapabilities(account: account)

        guard error == .success,
              let capabilities,
              let serverChunkSize = capabilities.files?.chunkedUpload?.maxChunkSize,
              serverChunkSize > 0
        else {
            uploadLogger.info(
                """
                Received nil capabilities data.
                    Received error: \(error.errorDescription)
                    Capabilities nil: \(capabilities == nil ? "YES" : "NO")
                    (if capabilities are not nil the server may just not provide chunk size data).
                    Using default file chunk size: \(defaultFileChunkSize)
                """
            )
            return defaultFileChunkSize
        }
        uploadLogger.info(
            """
            Received file chunk size from server: \(serverChunkSize)
            """
        )
        return Int(serverChunkSize)
    }()

    guard !cancellation.isCancelled, !Task.isCancelled else {
        return (nil, nil, nil, nil, NKError(error: URLError(.cancelled)))
    }

    guard fileSize > chunkSize else {
        guard SyncOperations.beginServerWrite() else {
            return (nil, nil, nil, nil, NKError(error: URLError(.cancelled)))
        }
        let (_, ocId, etag, date, size, _, remoteError) = await remoteInterface.upload(
            remotePath: remotePath,
            localPath: localFilePath,
            creationDate: creationDate,
            modificationDate: modificationDate,
            account: account,
            options: options,
            requestHandler: requestHandler,
            taskHandler: taskHandler,
            progressHandler: progressHandler
        )

        return (ocId, etag, date as? Date, size, remoteError)
    }

    let contentUploadId = chunkUploadIdentifier(
        forItemWithIdentifier: itemIdentifier,
        fileSize: fileSize,
        modificationDate: modificationDate
    )
    let chunkUploadId: String
    if options.customHeader?["If-None-Match"] == "*" {
        // Chunk sessions remember the destination supplied at creation.
        let destinationHash = SHA256.hash(data: Data(remotePath.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        chunkUploadId = contentUploadId + "_create_" + destinationHash
    } else {
        chunkUploadId = contentUploadId
    }

    uploadLogger.info(
        """
        Performing chunked upload to \(remotePath)
            localFilePath: \(localFilePath)
            remoteChunkStoreFolderName: \(chunkUploadId)
            chunkSize: \(chunkSize)
        """
    )

    var completedChunksDirectory: URL?
    var shouldRemoveLocalChunkUpload = false
    defer {
        if shouldRemoveLocalChunkUpload {
            removeLocalChunkUpload(
                uploadIdentifier: chunkUploadId,
                chunksDirectory: completedChunksDirectory,
                usingRemoteInterface: remoteInterface,
                dbManager: dbManager,
                logger: uploadLogger
            )
        }
    }

    guard SyncOperations.beginServerWrite() else {
        return (nil, nil, nil, nil, NKError(error: URLError(.cancelled)))
    }

    // A prior interrupted upload of different content has a different identifier. Remove its local
    // chunks and bookkeeping, while preserving the current identifier for a genuine resume. If local
    // removal fails, its rows remain so a later attempt can retry the cleanup; the exact-identifier
    // query below prevents those stale rows from being used for this upload.
    discardChunkUploads(
        forItemIdentifiers: [itemIdentifier],
        excluding: chunkUploadId,
        usingRemoteInterface: remoteInterface,
        dbManager: dbManager,
        logger: uploadLogger
    )

    setChunkUploadIdentifier(
        uploadIdentifier: chunkUploadId,
        itemIdentifier: itemIdentifier,
        dbManager: dbManager,
        logger: uploadLogger
    )

    // An empty list would start the upload from scratch and overwrite the recorded chunks; the identifier stays bound, so the next attempt resumes.
    guard let remainingChunks = dbManager.remoteFileChunks(uploadId: chunkUploadId) else {
        uploadLogger.error("Could not read the recorded chunks of the upload. The upload is retried later.", [.name: chunkUploadId])
        return (nil, nil, nil, nil, .metadataDatabaseUnreadable)
    }

    let (_, file, chunksDirectory, nkError) = await remoteInterface.chunkedUpload(
        localPath: localFilePath,
        remotePath: remotePath,
        remoteChunkStoreFolderName: chunkUploadId,
        chunkSize: chunkSize,
        remainingChunks: remainingChunks,
        creationDate: creationDate,
        modificationDate: modificationDate,
        account: account,
        options: options,
        currentNumChunksUpdateHandler: { _ in },
        chunkCounter: { currentChunk in
            uploadLogger.info(
                """
                \(localFilePath) current chunk: \(currentChunk)
                """
            )
        },
        log: log,
        chunkUploadStartHandler: { chunks in
            uploadLogger.info("\(localFilePath) chunked upload starting...")

            // Do not add chunks to database if we have done this already
            guard remainingChunks.isEmpty else { return }

            if !dbManager.addRemoteFileChunks(chunks) {
                uploadLogger.error("Could not write chunks to db, won't be able to resume upload if transfer stops.")
            }
        },
        requestHandler: requestHandler,
        taskHandler: taskHandler,
        progressHandler: progressHandler,
        chunkUploadCompleteHandler: { chunk in
            uploadLogger.info(
                "\(localFilePath) chunk \(chunk.fileName) done"
            )
            if !dbManager.removeRemoteFileChunk(uploadId: chunkUploadId, fileName: chunk.fileName) {
                uploadLogger.error("Could not delete chunks in db, won't resume upload correctly if transfer stops.")
            }

            chunkUploadCompleteHandler(chunk)
        }
    )

    completedChunksDirectory = chunksDirectory
    let chunkUploadCompleted = nkError == .success && file != nil
    let hasRemainingChunks = dbManager.hasRemoteFileChunks(uploadId: chunkUploadId)
    shouldRemoveLocalChunkUpload = chunkUploadCompleted || !hasRemainingChunks

    if nkError.isCancelledError || nkError.isChunkingCancellationError,
       cancellation.isCancelled || Task.isCancelled
    {
        return (nil, nil, nil, nil, .cancelled)
    }

    if nkError == .success, file != nil {
        uploadLogger.info("File successfully uploaded in chunks.", [.url: remotePath])
    }

    return (file?.ocId, file?.etag, file?.date, file?.size, nkError)
}
