//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
import CryptoKit
import Foundation
import NextcloudCapabilitiesKit
import NextcloudKit

let defaultFileChunkSize = 104_857_600 // 100 MiB

/// Return an unquoted strong ETag for a write precondition, or `nil` if it cannot be used.
func etagForConditionalWrite(_ header: String?) -> String? {
    guard let header else { return nil }
    let headerScalars = header.unicodeScalars
    let value = headerScalars.first == "\"" && headerScalars.last == "\""
        ? String(headerScalars.dropFirst().dropLast())
        : header
    // SabreDAV can unescape a backslash before the closing quote and match a different ETag.
    guard !value.isEmpty,
          !value.utf8.starts(with: "W/".utf8),
          value.unicodeScalars.last != "\\",
          value.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.whitespacesAndNewlines)) == nil,
          !value.unicodeScalars.contains(where: { $0 == "\"" || $0 == "," })
    else { return nil }
    return value
}

/// Guard an edit with a usable DAV lock token or a strong ETag from the version it edited.
///
/// - Parameters:
///   - remotePath: Server path used to scope the DAV lock condition.
///   - lockToken: Stored DAV lock token, preferred when valid.
///   - baseVersion: File Provider content version of the edit's base.
///   - fallbackVersion: Stored version used when the base content version is empty.
/// - Returns: Conditional request options, or `nil` when neither condition is available.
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

/// The per-item prefix shared by every chunked-upload identifier for a given item, so stale chunk
/// bookkeeping from earlier versions of the same item can be swept without matching another item.
func chunkUploadIdentifierPrefix(forItemWithIdentifier itemIdentifier: String) -> String {
    let encodedIdentifier = Data(itemIdentifier.utf8)
        .map { String(format: "%02x", $0) }
        .joined()
    return encodedIdentifier + "_"
}

/// Derives the identifier for a chunked upload's server folder and local `RemoteFileChunk` records.
///
/// The item, size and modification date identify the version whose chunks can be resumed.
/// Creates and conflict copies also bind the identifier to the destination and content checksum.
/// The encoded item prefix lets cleanup find older uploads for the same item.
///
/// When no modification date is available the content can't be bound to an id, so a per-attempt unique
/// id is used: this forgoes resume for that upload but never risks a bad splice. In the File Provider
/// model a real content change always bumps `contentModificationDate` (that is how the change was
/// detected), so equal `(size, modificationDate)` reliably means identical content.
func chunkUploadIdentifier(
    forItemWithIdentifier itemIdentifier: String,
    fileSize: Int64,
    modificationDate: Date?,
    createDestination: String? = nil,
    createChecksum: String? = nil
) -> String {
    let prefix = chunkUploadIdentifierPrefix(forItemWithIdentifier: itemIdentifier)

    guard let modificationDate else {
        return prefix + UUID().uuidString
    }

    let mtimeSeconds = Int64(modificationDate.timeIntervalSince1970.rounded())
    let contentIdentifier = "\(prefix)\(fileSize)_\(mtimeSeconds)"
    guard let createDestination else { return contentIdentifier }

    var createIdentity = Data(createDestination.utf8)
    if let createChecksum {
        createIdentity.append(0)
        createIdentity.append(contentsOf: createChecksum.utf8)
    }
    let createHash = SHA256.hash(data: createIdentity)
        .map { String(format: "%02x", $0) }
        .joined()
    return "\(contentIdentifier)_\(createHash)"
}

typealias UploadResult = (
    ocId: String?,
    etag: String?,
    date: Date?,
    size: Int64?,
    failure: UploadFailure?,
    createAttempt: PendingCreateUploadRecord?
)

private enum CreateDestinationCheck {
    case available
    case replace(SendableItemMetadata)
    case finished(UploadResult)
}

/// Upload a file directly or in chunks. For a chunked upload, the destination write is the final assembly request.
///
/// - Parameters:
///   - localFilePath: Path to the local bytes.
///   - remotePath: Destination path on the server.
///   - sourceMetadata: Existing item's metadata, used for path matching and conflict-copy chunk naming when available.
///   - remoteInterface: Transport used for the upload and its server lookups.
///   - account: Account that owns the destination.
///   - chunkSize: Size above which to upload in chunks, also used as the chunk size. Defaults to the server setting or the client default.
///   - itemIdentifier: Identifier used for upload tracking and chunk cleanup.
///   - dbManager: Metadata database that records create attempts and chunks.
///   - progress: Progress whose cancellation stops the operation.
///   - creationDate: Creation date to send, if available.
///   - modificationDate: Modification date to send and use in chunk naming, if available.
///   - options: Request options, including any DAV lock or create-only condition.
///   - creatingNewFile: Whether to use create-attempt tracking to recover an interrupted create.
///   - destinationEtag: Strong destination ETag required by a conditional edit, if supplied.
///   - editChecksum: Whole-file checksum for the edit's direct PUT or final assembly MOVE.
///   - log: File Provider log for the transfer.
///   - requestHandler: Callback when the transport exposes an upload request.
///   - taskHandler: Callback for network tasks exposed by the transport.
///   - progressHandler: Callback for transfer progress.
///   - destinationWriteStartHandler: Called before the PUT or assembly MOVE. Throw from this callback to prevent the write.
///   - chunkUploadCompleteHandler: Callback after a chunk is uploaded.
/// - Returns: Available upload metadata, any failure, and the persisted create attempt when applicable.
func upload(
    fileLocatedAt localFilePath: String,
    toRemotePath remotePath: String,
    sourceMetadata: SendableItemMetadata? = nil,
    usingRemoteInterface remoteInterface: RemoteInterface,
    withAccount account: Account,
    inChunksSized chunkSize: Int? = nil,
    forItemWithIdentifier itemIdentifier: String,
    dbManager: FilesDatabaseManager,
    progress: Progress = Progress(),
    creationDate: Date? = nil,
    modificationDate: Date? = nil,
    options: NKRequestOptions = .init(queue: .global(qos: .utility)),
    creatingNewFile: Bool = false,
    destinationEtag: String? = nil,
    editChecksum: String? = nil,
    log: any FileProviderLogging,
    requestHandler: @Sendable @escaping (UploadRequest) -> Void = { _ in },
    taskHandler: @Sendable @escaping (URLSessionTask) -> Void = { _ in },
    progressHandler: @Sendable @escaping (Progress) -> Void = { _ in },
    destinationWriteStartHandler: @Sendable @escaping () throws -> Void = {},
    chunkUploadCompleteHandler: @Sendable @escaping (_ fileChunk: RemoteFileChunk) -> Void = { _ in }
) async -> UploadResult {
    await NetworkOperationCancellation(log: log).run(progress: progress) { cancellation in
        await performUpload(
            fileLocatedAt: localFilePath,
            toRemotePath: remotePath,
            sourceMetadata: sourceMetadata,
            usingRemoteInterface: remoteInterface,
            withAccount: account,
            inChunksSized: chunkSize,
            forItemWithIdentifier: itemIdentifier,
            dbManager: dbManager,
            cancellation: cancellation,
            creationDate: creationDate,
            modificationDate: modificationDate,
            options: options,
            creatingNewFile: creatingNewFile,
            destinationEtag: destinationEtag,
            editChecksum: editChecksum,
            log: log,
            requestHandler: { request in
                cancellation.register(request: request)
                requestHandler(request)
            },
            taskHandler: { task in
                cancellation.register(task: task)
                taskHandler(task)
            },
            progressHandler: progressHandler,
            destinationWriteStartHandler: destinationWriteStartHandler,
            chunkUploadCompleteHandler: chunkUploadCompleteHandler
        )
    }
}

/// - Parameters:
///   - destinationEtag: The destination version required for an edit's PUT or final chunk assembly.
///   - editChecksum: The checksum of the complete edit, never of an individual chunk.
///   - destinationWriteStartHandler: A check that can stop the destination write by throwing before it is sent.
private func performUpload(
    fileLocatedAt localFilePath: String,
    toRemotePath remotePath: String,
    sourceMetadata: SendableItemMetadata?,
    usingRemoteInterface remoteInterface: RemoteInterface,
    withAccount account: Account,
    inChunksSized chunkSize: Int?,
    forItemWithIdentifier itemIdentifier: String,
    dbManager: FilesDatabaseManager,
    cancellation: NetworkOperationCancellation,
    creationDate: Date?,
    modificationDate: Date?,
    options: NKRequestOptions,
    creatingNewFile: Bool,
    destinationEtag: String?,
    editChecksum: String?,
    log: any FileProviderLogging,
    requestHandler: @Sendable @escaping (UploadRequest) -> Void,
    taskHandler: @Sendable @escaping (URLSessionTask) -> Void,
    progressHandler: @Sendable @escaping (Progress) -> Void,
    destinationWriteStartHandler: @Sendable @escaping () throws -> Void,
    chunkUploadCompleteHandler: @Sendable @escaping (RemoteFileChunk) -> Void
) async -> UploadResult {
    let uploadLogger = FileProviderLogger(category: "upload", log: log)

    guard !cancellation.isCancelled, !Task.isCancelled else {
        return (nil, nil, nil, nil, .other(NKError(error: URLError(.cancelled))), nil)
    }

    let fileSize =
        (try? FileManager.default.attributesOfItem(atPath: localFilePath)[.size] as? Int64) ?? 0

    let createChecksum: String?
    do {
        createChecksum = creatingNewFile ? try CreateUploadChecksum.header(forFileAt: localFilePath, cancellation: cancellation) : nil
    } catch where cancellation.isCancelled || Task.isCancelled {
        return (nil, nil, nil, nil, .other(.cancelled), nil)
    } catch {
        return (nil, nil, nil, nil, .other(NKError(error: error)), nil)
    }

    let pendingAttempt = creatingNewFile ? dbManager.pendingCreateUpload(itemIdentifier: itemIdentifier) : nil
    let destinationPath = creatingNewFile ? account.filesRootRelativePath(for: remotePath, sourceMetadata: sourceMetadata) : nil
    let priorAttempt: PendingCreateUploadRecord? = if let pending = pendingAttempt,
                                                      let pendingPath = account.filesRootRelativePath(for: pending.remotePath, sourceMetadata: sourceMetadata),
                                                      let destinationPath,
                                                      pendingPath.utf8.elementsEqual(destinationPath.utf8)
    {
        pending
    } else {
        nil
    }

    func reconcileCreate(
        at destination: (metadata: SendableItemMetadata, responseBody: Data?),
        priorAttempt: PendingCreateUploadRecord
    ) -> CreateDestinationCheck? {
        let (metadata, responseBody) = destination
        guard !metadata.directory,
              priorAttempt.baseOcId == nil || priorAttempt.baseOcId == metadata.ocId,
              !metadata.etag.isEmpty
        else {
            return nil
        }
        if priorAttempt.baseOcId != nil, priorAttempt.baseEtag == metadata.etag {
            return .replace(metadata)
        }

        guard let listed = CreateUploadChecksum.listed(metadata: metadata, responseBody: responseBody) else {
            return .finished((nil, nil, nil, nil, .recoveryUnconfirmed(.invalidResponseError), priorAttempt))
        }

        let contentsUnchanged = priorAttempt.checksum == createChecksum
        if listed.checksums.isEmpty {
            // Like classic sync, compare size and mtime when the server omits a checksum.
            guard contentsUnchanged,
                  listed.size == fileSize,
                  let modificationDate,
                  modificationDate.timeIntervalSince1970 > 0,
                  listed.modificationDate?.timeIntervalSince1970 == modificationDate.timeIntervalSince1970.rounded(.towardZero)
            else {
                return nil
            }
        } else if !listed.checksums.contains(priorAttempt.checksum.lowercased()) {
            return nil
        }

        if !contentsUnchanged {
            return .replace(metadata)
        }
        guard metadata.size == fileSize else { return nil }
        uploadLogger.info("Recovered a file create from the destination metadata.", [.item: metadata.ocId, .url: remotePath])
        return .finished((metadata.ocId, metadata.etag, metadata.date, metadata.size, nil, priorAttempt))
    }

    func checkDestination(
        afterCollision collisionError: NKError? = nil,
        replacement: SendableItemMetadata? = nil
    ) async -> CreateDestinationCheck {
        let lookup = await remoteInterface.uploadDestination(
            at: remotePath,
            account: account,
            sourceMetadata: sourceMetadata,
            taskHandler: taskHandler
        )
        guard !cancellation.isCancelled, !Task.isCancelled else {
            return .finished((nil, nil, nil, nil, .other(.cancelled), nil))
        }
        if case let .failure(lookupError) = lookup, let priorAttempt {
            return .finished((nil, nil, nil, nil, .recoveryUnconfirmed(lookupError), priorAttempt))
        }
        let destination = try? lookup.get()
        if let replacement, let collisionError {
            let metadata = destination?.metadata
            let versionUnchanged = metadata?.ocId == replacement.ocId && metadata?.etag == replacement.etag
            if metadata == nil || versionUnchanged {
                return .finished((nil, nil, nil, nil, .recoveryUnconfirmed(collisionError), priorAttempt))
            }
        }
        if let destination,
           let priorAttempt,
           replacement == nil,
           let reconciliation = reconcileCreate(at: destination, priorAttempt: priorAttempt)
        {
            if case .replace = reconciliation, let collisionError {
                return .finished((nil, nil, nil, nil, .recoveryUnconfirmed(collisionError), priorAttempt))
            }
            return reconciliation
        }
        guard destination != nil || collisionError != nil else { return .available }
        let error = collisionError ?? NKError(statusCode: 412, fallbackDescription: "Precondition Failed")
        return .finished((nil, nil, nil, nil, .destinationCollision(error, metadata: destination?.metadata), nil))
    }

    // The prior upload may already occupy the destination and consume the remaining quota.
    let replacement: SendableItemMetadata?
    if priorAttempt != nil {
        switch await checkDestination() {
            case .available: replacement = nil
            case let .replace(metadata): replacement = metadata
            case let .finished(result): return result
        }
    } else {
        replacement = nil
    }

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
                return (nil, nil, nil, nil, .other(NKError(error: URLError(.cancelled))), nil)
            }

            let requiredBytes = max(0, fileSize - max(0, replacement?.size ?? 0))
            if propfindError == .success, let availableBytes = files.first?.quotaAvailableBytes, availableBytes >= 0, requiredBytes > availableBytes {
                uploadLogger.info("Refusing upload: file size \(fileSize) bytes exceeds available server quota of \(availableBytes) bytes.", [.url: remotePath])

                let error = NKError(statusCode: 507, fallbackDescription: "Insufficient quota on the server.")
                return (nil, nil, nil, nil, .other(error), nil)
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
        return (nil, nil, nil, nil, .other(NKError(error: URLError(.cancelled))), nil)
    }

    func recordCreateAttempt() throws -> PendingCreateUploadRecord? {
        guard let createChecksum else { return nil }
        guard !cancellation.isCancelled, !Task.isCancelled else { throw CancellationError() }
        let attempt = PendingCreateUploadRecord(
            account: account.ncKitAccount,
            itemIdentifier: itemIdentifier,
            remotePath: remotePath,
            checksum: createChecksum,
            baseOcId: replacement?.ocId,
            baseEtag: replacement?.etag
        )
        guard dbManager.recordPendingCreateUpload(attempt, replacing: pendingAttempt) else {
            throw NKError.metadataDatabaseWriteFailed
        }
        return attempt
    }

    func restorePriorAttempt(replacing attempt: PendingCreateUploadRecord) {
        if let priorAttempt {
            _ = dbManager.recordPendingCreateUpload(priorAttempt, replacing: attempt)
        } else {
            dbManager.discardPendingCreateUpload(attempt)
        }
    }

    var createAttempt: PendingCreateUploadRecord?
    guard fileSize > chunkSize else {
        let uploadOptions: NKRequestOptions
        if creatingNewFile {
            var headers = options.customHeader ?? [:]
            if let replacement {
                headers["If-Match"] = "\"\(replacement.etag)\""
            } else {
                headers["If-None-Match"] = "*"
            }
            do {
                createAttempt = try recordCreateAttempt()
            } catch let error as NKError {
                return (nil, nil, nil, nil, .other(error), nil)
            } catch {
                return (nil, nil, nil, nil, .other(.cancelled), nil)
            }
            if let createAttempt {
                headers["OC-Checksum"] = createAttempt.checksum
            }
            uploadOptions = NKRequestOptions(customHeader: headers, queue: options.queue)
        } else if destinationEtag != nil || editChecksum != nil {
            var headers = options.customHeader ?? [:]
            if let destinationEtag {
                headers["If-Match"] = "\"\(destinationEtag)\""
            }
            if let editChecksum {
                headers["OC-Checksum"] = editChecksum
            }
            uploadOptions = options.withUploadHeaders(headers)
        } else {
            uploadOptions = options
        }
        guard !cancellation.isCancelled, !Task.isCancelled else {
            if let createAttempt {
                restorePriorAttempt(replacing: createAttempt)
            }
            return (nil, nil, nil, nil, .other(.cancelled), nil)
        }
        do {
            try destinationWriteStartHandler()
        } catch {
            if let createAttempt {
                restorePriorAttempt(replacing: createAttempt)
            }
            let failure = (error as? NKError) ?? NKError(error: error)
            return (nil, nil, nil, nil, .other(failure), nil)
        }
        let (_, ocId, etag, date, size, _, remoteError) = await remoteInterface.upload(
            remotePath: remotePath,
            localPath: localFilePath,
            creationDate: creationDate,
            modificationDate: modificationDate,
            account: account,
            options: uploadOptions,
            requestHandler: requestHandler,
            taskHandler: taskHandler,
            progressHandler: progressHandler
        )

        if let createAttempt, remoteError != .success, !remoteError.isAmbiguousCreateResponse {
            restorePriorAttempt(replacing: createAttempt)
        }
        if creatingNewFile,
           remoteError.isPreconditionFailedError || (replacement != nil && remoteError.isNotFoundError),
           case let .finished(result) = await checkDestination(afterCollision: remoteError, replacement: replacement)
        {
            return result
        }
        if remoteError == .success, replacement != nil, etag?.isEmpty != false {
            return (nil, nil, nil, nil, .recoveryUnconfirmed(.invalidResponseError), createAttempt)
        }
        let failure: UploadFailure? = remoteError == .success ? nil : .other(remoteError)
        return (ocId ?? replacement?.ocId, etag, date as? Date, size, failure, createAttempt)
    }

    guard !cancellation.isCancelled, !Task.isCancelled else {
        return (nil, nil, nil, nil, .other(.cancelled), nil)
    }
    let requiresEmptyDestination = !creatingNewFile && options.customHeader?["If-None-Match"] == "*"
    let bindsChunkContent = !creatingNewFile && (requiresEmptyDestination || sourceMetadata?.isPendingConflictCopy == true)
    let chunkChecksum: String?
    do {
        chunkChecksum = bindsChunkContent
            ? try CreateUploadChecksum.header(forFileAt: localFilePath, cancellation: cancellation)
            : createChecksum
    } catch where cancellation.isCancelled || Task.isCancelled {
        return (nil, nil, nil, nil, .other(.cancelled), nil)
    } catch {
        return (nil, nil, nil, nil, .other(NKError(error: error)), nil)
    }
    let chunkUploadId = chunkUploadIdentifier(
        forItemWithIdentifier: itemIdentifier,
        fileSize: fileSize,
        modificationDate: modificationDate,
        createDestination: creatingNewFile || bindsChunkContent ? remotePath : nil,
        createChecksum: chunkChecksum
    )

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

    // Discard local chunks for older contents or create destinations. The lookup by the current
    // identifier below keeps stale rows out of this upload even if their cleanup fails.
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
        return (nil, nil, nil, nil, .other(.metadataDatabaseUnreadable), nil)
    }

    if creatingNewFile,
       priorAttempt == nil,
       remainingChunks.isEmpty,
       case let .finished(result) = await checkDestination()
    {
        return result
    }

    let chunkDestination = if replacement != nil, let destinationPath {
        account.davFilesUrl + "/" + destinationPath
    } else {
        remotePath
    }
    let chunkOptions: NKRequestOptions
    if requiresEmptyDestination {
        // Use the assembly MOVE's Overwrite condition, so the chunk requests do not inherit If-None-Match.
        var headers = options.customHeader ?? [:]
        headers.removeValue(forKey: "If-None-Match")
        chunkOptions = options.withUploadHeaders(headers)
    } else {
        chunkOptions = options
    }
    let (_, file, chunksDirectory, failure) = await remoteInterface.chunkedUpload(
        localPath: localFilePath,
        remotePath: chunkDestination,
        remoteChunkStoreFolderName: chunkUploadId,
        chunkSize: chunkSize,
        remainingChunks: remainingChunks,
        creationDate: creationDate,
        modificationDate: modificationDate,
        overwrite: !requiresEmptyDestination && (!creatingNewFile || replacement != nil),
        destinationEtag: creatingNewFile ? replacement?.etag : destinationEtag,
        account: account,
        options: chunkOptions,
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
        assemblyChecksum: {
            try cancellation.checkCancellation()
            try Task.checkCancellation()
            createAttempt = try recordCreateAttempt()
            try destinationWriteStartHandler()
            return createAttempt?.checksum ?? editChecksum
        },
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
    let chunkUploadCompleted = failure == nil && file != nil
    let hasRemainingChunks = dbManager.hasRemoteFileChunks(uploadId: chunkUploadId)
    shouldRemoveLocalChunkUpload = chunkUploadCompleted || !hasRemainingChunks

    if let error = failure?.underlyingError,
       error.isCancelledError || error.isChunkingCancellationError,
       cancellation.isCancelled || Task.isCancelled
    {
        return (nil, nil, nil, nil, .other(.cancelled), nil)
    }

    if chunkUploadCompleted {
        if replacement != nil, file?.etag.isEmpty != false {
            return (nil, nil, nil, nil, .recoveryUnconfirmed(.invalidResponseError), createAttempt)
        }
        uploadLogger.info("File successfully uploaded in chunks.", [.url: remotePath])
    } else if let createAttempt, let failure, !failure.underlyingError.isAmbiguousCreateResponse {
        restorePriorAttempt(replacing: createAttempt)
    }

    let collisionError: NKError? = switch failure {
        case let .destinationCollision(error, _): error
        case let .other(error) where replacement != nil && (error.isPreconditionFailedError || error.isNotFoundError): error
        default: nil
    }
    if let collisionError,
       case let .finished(result) = await checkDestination(afterCollision: collisionError, replacement: replacement)
    {
        return result
    }
    return (file?.ocId, file?.etag, file?.date, file?.size, failure, createAttempt)
}
