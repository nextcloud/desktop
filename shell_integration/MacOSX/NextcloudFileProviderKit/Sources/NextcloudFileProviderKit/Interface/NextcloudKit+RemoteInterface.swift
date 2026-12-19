//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
@preconcurrency import FileProvider
import Foundation
import NextcloudCapabilitiesKit
import NextcloudKit

func chunkedUploadRemotePathComponents(from remotePath: String) -> (serverUrl: String, destinationFileName: String)? {
    guard let separatorIndex = remotePath.lastIndex(of: "/") else {
        return nil
    }

    let destinationFileNameIndex = remotePath.index(after: separatorIndex)
    guard destinationFileNameIndex < remotePath.endIndex else {
        return nil
    }

    return (
        serverUrl: String(remotePath[..<separatorIndex]),
        destinationFileName: String(remotePath[destinationFileNameIndex...])
    )
}

extension NextcloudKit: RemoteInterface {
    public func setDelegate(_ delegate: any NextcloudKitDelegate) {
        setup(delegate: delegate)
    }

    public func createFolder(
        remotePath: String,
        account: Account,
        options: NKRequestOptions = .init(),
        taskHandler: @escaping (URLSessionTask) -> Void = { _ in }
    ) async -> (account: String, ocId: String?, date: NSDate?, error: NKError) {
        await withCheckedContinuation { continuation in
            createFolder(
                serverUrlFileName: remotePath,
                account: account.ncKitAccount,
                options: options,
                taskHandler: taskHandler
            ) { account, ocId, date, _, error in
                continuation.resume(returning: (account, ocId, date as NSDate?, error))
            }
        }
    }

    public func upload(
        remotePath: String,
        localPath: String,
        creationDate: Date? = nil,
        modificationDate: Date? = nil,
        account: Account,
        options: NKRequestOptions = .init(),
        requestHandler: @escaping (UploadRequest) -> Void = { _ in },
        taskHandler: @escaping (URLSessionTask) -> Void = { _ in },
        progressHandler: @escaping (Progress) -> Void = { _ in }
    ) async -> (
        account: String,
        ocId: String?,
        etag: String?,
        date: NSDate?,
        size: Int64,
        response: HTTPURLResponse?,
        remoteError: NKError
    ) {
        await withCheckedContinuation { continuation in
            upload(
                serverUrlFileName: remotePath,
                fileNameLocalPath: localPath,
                dateCreationFile: creationDate,
                dateModificationFile: modificationDate,
                account: account.ncKitAccount,
                options: options,
                requestHandler: requestHandler,
                taskHandler: taskHandler,
                progressHandler: progressHandler
            ) { account, response, nkError in
                let allHeaderFields = response?.response?.allHeaderFields
                let ocId = self.nkCommonInstance.findHeader("oc-fileid", allHeaderFields: allHeaderFields)
                let ocETag = self.nkCommonInstance.findHeader("oc-etag", allHeaderFields: allHeaderFields)
                let httpETag = self.nkCommonInstance.findHeader("etag", allHeaderFields: allHeaderFields)
                // The next edit can use this tag in If-Match, which requires a strong ETag.
                let etag = [ocETag, httpETag].compactMap { header -> String? in
                    guard let header,
                          !header.hasPrefix("W/"),
                          let normalized = self.nkCommonInstance.normalizedETag(header),
                          !normalized.isEmpty
                    else { return nil }
                    return normalized
                }.first
                let date = self.nkCommonInstance.findHeader("date", allHeaderFields: allHeaderFields)?.parsedDate(using: "EEE, dd MMM y HH:mm:ss zzz")

                // The size the server stored equals the bytes we sent, i.e. the local file's size.
                // Do NOT read it from the response's `Content-Length`: a successful Nextcloud/SabreDAV
                // PUT is `201 Created` with an empty body (`Content-Length: 0`), so that header is the
                // response body length, never the stored-file size. This mirrors the chunked path,
                // which likewise reports the local total on success.
                var size: Int64 = 0

                if nkError == .success {
                    size = (try? FileManager.default.attributesOfItem(atPath: localPath)[.size] as? Int64) ?? 0
                }

                continuation.resume(returning: (
                    account,
                    ocId,
                    etag,
                    date as NSDate?,
                    size,
                    response?.response,
                    nkError
                ))
            }
        }
    }

    public func chunkedUpload(
        localPath: String,
        remotePath: String,
        remoteChunkStoreFolderName: String = UUID().uuidString,
        chunkSize: Int,
        remainingChunks: [RemoteFileChunk],
        creationDate: Date? = nil,
        modificationDate: Date? = nil,
        overwrite: Bool = true,
        destinationEtag: String? = nil,
        account: Account,
        options: NKRequestOptions = .init(),
        currentNumChunksUpdateHandler _: @escaping (_ num: Int) -> Void = { _ in },
        chunkCounter _: @escaping (_ counter: Int) -> Void = { _ in },
        log: any FileProviderLogging,
        chunkUploadStartHandler: @escaping (_ filesChunk: [RemoteFileChunk]) -> Void = { _ in },
        requestHandler _: @escaping (_ request: UploadRequest) -> Void = { _ in },
        taskHandler: @escaping (_ task: URLSessionTask) -> Void = { _ in },
        progressHandler: @escaping (Progress) -> Void = { _ in },
        assemblyChecksum: @escaping () throws -> String? = { nil },
        chunkUploadCompleteHandler: @escaping (_ fileChunk: RemoteFileChunk) -> Void = { _ in }
    ) async -> (
        account: String,
        file: NKFile?,
        chunksDirectory: URL?,
        failure: UploadFailure?
    ) {
        let logger = FileProviderLogger(category: "NextcloudKit+RemoteInterface", log: log)

        guard let remotePathComponents = chunkedUploadRemotePathComponents(from: remotePath) else {
            return ("", nil, nil, .other(.urlError))
        }
        let uploadOptions: NKRequestOptions
        let assemblyEtag: String?
        if let destinationEtag {
            let invalidEtagCharacters = CharacterSet(charactersIn: "\"]").union(.controlCharacters).union(.whitespacesAndNewlines)
            guard !destinationEtag.isEmpty,
                  destinationEtag.unicodeScalars.allSatisfy(\.isASCII),
                  destinationEtag.rangeOfCharacter(from: invalidEtagCharacters) == nil,
                  let destination = remotePath.urlEncoded,
                  let session = nkCommonInstance.nksessions.session(forAccount: account.ncKitAccount)
            else {
                return ("", nil, nil, .other(.urlError))
            }

            // NextcloudKit builds the MOVE destination by stripping the configured DAV root from the parent URL.
            let davHome = NKDav.homeURLStringNoSlash(urlBase: session.urlBase, userId: session.userId)
            let parentPath = remotePathComponents.serverUrl.utf8
            guard parentPath.elementsEqual(davHome.utf8) || parentPath.starts(with: (davHome + "/").utf8) else {
                return ("", nil, nil, .other(.urlError))
            }

            var headers = options.customHeader ?? [:]
            let matchHeaders = ["if-match", "if-none-match"]
            guard !headers.keys.contains(where: { matchHeaders.contains($0.lowercased()) }) else {
                return ("", nil, nil, .other(.urlError))
            }
            if let lockHeader = headers.keys.first(where: { $0.caseInsensitiveCompare("If") == .orderedSame }),
               let lockCondition = headers.removeValue(forKey: lockHeader)
            {
                // The SDK accepts a single ETag or an existing DAV If header.
                let taggedPrefix = "<\(destination)> ("
                let match = "[\"\(destinationEtag)\"]"
                let expectedPrefixes = [taggedPrefix, "<\(remotePath)> ("]
                guard let prefix = expectedPrefixes.first(where: lockCondition.hasPrefix),
                      lockCondition.hasSuffix(")")
                else {
                    return ("", nil, nil, .other(.urlError))
                }
                let lock = lockCondition.dropFirst(prefix.count).dropLast()
                headers["If"] = "\(taggedPrefix)\(lock) \(match))"
                uploadOptions = options.withUploadHeaders(headers)
                assemblyEtag = nil
            } else {
                uploadOptions = options
                assemblyEtag = destinationEtag
            }
        } else {
            uploadOptions = options
            assemblyEtag = nil
        }
        let localUrl = URL(fileURLWithPath: localPath)

        let fm = FileManager.default
        let chunksOutputDirectoryUrl =
            fm.temporaryDirectory.appendingPathComponent(remoteChunkStoreFolderName)
        do {
            try fm.createDirectory(at: chunksOutputDirectoryUrl, withIntermediateDirectories: true)
        } catch {
            logger.error(
                """
                Could not create temporary directory for chunked files: \(error)
                """
            )
            return ("", nil, nil, .other(.urlError))
        }

        var directory = localUrl.deletingLastPathComponent().path
        if directory.last == "/" {
            directory.removeLast()
        }
        let fileChunksOutputDirectory = chunksOutputDirectoryUrl.path
        let fileName = localUrl.lastPathComponent
        let destinationFileName = remotePathComponents.destinationFileName
        let serverUrl = remotePathComponents.serverUrl
        let fileChunks = remainingChunks.toNcKitChunks()

        logger.info(
            """
            Beginning chunked upload of: \(localPath)
                directory: \(directory)
                fileChunksOutputDirectory: \(fileChunksOutputDirectory)
                fileName: \(fileName)
                destinationFileName: \(destinationFileName)
                date: \(modificationDate?.debugDescription ?? "")
                creationDate: \(creationDate?.debugDescription ?? "")
                serverUrl: \(serverUrl)
                chunkFolder: \(remoteChunkStoreFolderName)
                filesChunk: \(fileChunks)
                chunkSize: \(chunkSize)
            """
        )

        // A chunk PUT can return 412 before the destination is checked by the final MOVE.
        var assembling = false
        do {
            let (account, file) = try await uploadChunkAsync(
                directory: directory,
                fileChunksOutputDirectory: fileChunksOutputDirectory,
                fileName: fileName,
                destinationFileName: destinationFileName,
                date: modificationDate,
                creationDate: creationDate,
                serverUrl: serverUrl,
                chunkFolder: remoteChunkStoreFolderName,
                filesChunk: fileChunks,
                chunkSize: chunkSize,
                assemblyChecksum: assemblyChecksum,
                account: account.ncKitAccount,
                options: uploadOptions,
                ifMatch: assemblyEtag,
                overwrite: overwrite,
                uploadStart: { processedChunks in
                    let chunks = RemoteFileChunk.fromNcKitChunks(processedChunks, remoteChunkStoreFolderName: remoteChunkStoreFolderName)
                    chunkUploadStartHandler(chunks)
                },
                uploadTaskHandler: taskHandler,
                uploadProgressHandler: { totalBytesExpected, totalBytes, _ in
                    let currentProgress = Progress(totalUnitCount: totalBytesExpected)
                    currentProgress.completedUnitCount = totalBytes
                    progressHandler(currentProgress)
                },
                uploaded: { uploadedChunk in
                    let chunk = RemoteFileChunk(ncKitChunk: uploadedChunk, remoteChunkStoreFolderName: remoteChunkStoreFolderName)
                    chunkUploadCompleteHandler(chunk)
                },
                assembling: { assembling = true }
            )

            return (account, file, chunksOutputDirectoryUrl, nil)
        } catch is CancellationError {
            return (account.ncKitAccount, nil, chunksOutputDirectoryUrl, .other(NKError(error: URLError(.cancelled))))
        } catch let error as NKError {
            if error == .errorChunkCreateFolder,
               let condition = uploadOptions.customHeader?["If"],
               !Task.isCancelled
            {
                // The SDK can mask a destination precondition failure during staging.
                let probe = await readFileOrFolderAsync(
                    serverUrlFileName: remotePath,
                    depth: "0",
                    account: account.ncKitAccount,
                    options: options.withUploadHeaders(["If": condition]),
                    taskHandler: taskHandler
                )
                if probe.error.isPreconditionFailedError || probe.error.isLockedError || probe.error.isNotFoundError || probe.error.isCancelledError {
                    return (account.ncKitAccount, nil, chunksOutputDirectoryUrl, .other(probe.error))
                }
            }
            let failure: UploadFailure = (!overwrite || destinationEtag != nil) && assembling && error.isPreconditionFailedError
                ? .destinationCollision(error)
                : .other(error)
            return (account.ncKitAccount, nil, chunksOutputDirectoryUrl, failure)
        } catch {
            return (account.ncKitAccount, nil, chunksOutputDirectoryUrl, .other(.urlError))
        }
    }

    ///
    /// The custom headers for the requests of a chunked upload to `remotePath`, the `If-Match` precondition among `options`, and whether the assembly may replace an existing file.
    ///
    /// Every request of a chunked upload carries the custom headers, and an `If-Match` on the assembly MOVE is checked against the chunk folder.
    /// A tagged `If` header names the destination instead, so each request checks the etag of the file being replaced.
    ///
    private func chunkedUploadHeaders(for remotePath: String, options: NKRequestOptions) -> (headers: [String: String], ifMatch: String?, overwrite: Bool) {
        var headers = options.customHeader ?? [:]
        let ifMatch = headers.removeValue(forKey: "If-Match")
        let overwrite = headers.removeValue(forKey: "If-None-Match") != "*"

        if let ifMatch, headers["If"] == nil {
            let taggedUrl = remotePath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.union(CharacterSet(charactersIn: ":"))) ?? remotePath
            headers["If"] = "<\(taggedUrl)> ([\(ifMatch)])"
        }

        return (headers, ifMatch, overwrite)
    }

    /// The server folder of a chunked upload.
    private func chunkFolderUrl(_ remoteChunkStoreFolderName: String, account: Account) -> String {
        account.serverUrl + Self.webDavUploadsUrlSuffix + account.id + "/" + remoteChunkStoreFolderName
    }

    public func stageChunkedUpload(
        localPath: String,
        remotePath: String,
        remoteChunkStoreFolderName: String,
        chunkSize: Int,
        remainingChunks: [RemoteFileChunk],
        account: Account,
        options: NKRequestOptions,
        log: any FileProviderLogging,
        chunkUploadStartHandler: @escaping ([RemoteFileChunk]) -> Void,
        taskHandler: @escaping (URLSessionTask) -> Void,
        progressHandler: @escaping (Progress) -> Void,
        chunkUploadCompleteHandler: @escaping (RemoteFileChunk) -> Void
    ) async -> (chunksDirectory: URL?, error: NKError) {
        let logger = FileProviderLogger(category: "NextcloudKit+RemoteInterface", log: log)
        let localUrl = URL(fileURLWithPath: localPath)
        let chunksDirectoryUrl = FileManager.default.temporaryDirectory.appendingPathComponent(remoteChunkStoreFolderName)

        do {
            try FileManager.default.createDirectory(at: chunksDirectoryUrl, withIntermediateDirectories: true)
        } catch {
            logger.error("Could not create the local folder for the chunks of a staged upload.", [.error: error])
            return (nil, .urlError)
        }

        // NextcloudKit's chunked upload always assembles, so the requests up to the assembly are made here.
        // They name no destination: the server would then require its folder to exist already, and with chunking v2 write into an existing destination before the assembly.
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: localPath)[.size] as? Int64) ?? 0
        let chunkOptions = options.withUploadHeaders(chunkedUploadHeaders(for: remotePath, options: options).headers)
        let folderUrl = chunkFolderUrl(remoteChunkStoreFolderName, account: account)

        // An existing folder holds the chunks of an interrupted attempt.
        var (_, _, _, folderError) = await createFolder(remotePath: folderUrl, account: account, options: chunkOptions, taskHandler: taskHandler)

        guard folderError == .success || folderError.matchesCollisionError else {
            return (chunksDirectoryUrl, folderError)
        }

        var remainingChunks = remainingChunks

        if folderError == .success {
            // A new folder holds none of the chunks recorded as sent, as after the server removed an old one, so all are sent.
            remainingChunks = []
        } else if remainingChunks.isEmpty, fileSize > 0 {
            // An attempt whose assembly was refused leaves all its chunks behind, and nothing is recorded locally then. The size of `.file` is the sum of the chunks, which the assembly checks as well.
            // `NKFile` reads no size in the upload area, so the response is read as it is.
            let (_, _, response, readError) = await enumerate(remotePath: folderUrl + "/.file", depth: .target, account: account, options: chunkOptions, taskHandler: taskHandler)

            if readError.isPreconditionFailedError {
                return (chunksDirectoryUrl, readError)
            }

            if readError == .success, let body = response?.data, String(decoding: body, as: UTF8.self).contains("<d:getcontentlength>\(fileSize)</d:getcontentlength>") {
                logger.info("Reusing the complete chunks of an earlier attempt.", [.name: remoteChunkStoreFolderName])
                return (chunksDirectoryUrl, .success)
            }

            // Chunks which do not add up to the file, such as those of another chunk size, would spoil the assembly, so the folder starts over.
            let (_, _, deleteError) = await delete(remotePath: folderUrl, account: account, options: chunkOptions, taskHandler: taskHandler)

            guard deleteError == .success || deleteError.isNotFoundError else {
                return (chunksDirectoryUrl, deleteError)
            }

            (_, _, _, folderError) = await createFolder(remotePath: folderUrl, account: account, options: chunkOptions, taskHandler: taskHandler)

            guard folderError == .success else {
                return (chunksDirectoryUrl, folderError)
            }
        }

        let chunks: [(fileName: String, size: Int64)]

        do {
            chunks = try await nkCommonInstance.chunkedFile(
                inputDirectory: localUrl.deletingLastPathComponent().path,
                outputDirectory: chunksDirectoryUrl.path,
                fileName: localUrl.lastPathComponent,
                chunkSize: chunkSize,
                filesChunk: remainingChunks.toNcKitChunks()
            )
        } catch let error as NKError {
            return (chunksDirectoryUrl, error)
        } catch {
            return (chunksDirectoryUrl, NKError(error: error))
        }

        chunkUploadStartHandler(RemoteFileChunk.fromNcKitChunks(chunks, remoteChunkStoreFolderName: remoteChunkStoreFolderName))

        // The sizes of the chunks add up, so the last one tells how much remained.
        var uploadedBytes = fileSize - (chunks.last?.size ?? 0)

        for chunk in chunks {
            guard !Task.isCancelled else {
                return (chunksDirectoryUrl, NKError(error: URLError(.cancelled)))
            }

            let chunkPath = chunksDirectoryUrl.appendingPathComponent(chunk.fileName).path
            let completedBytes = uploadedBytes
            let result = await uploadAsync(
                serverUrlFileName: folderUrl + "/" + chunk.fileName,
                fileNameLocalPath: chunkPath,
                account: account.ncKitAccount,
                options: chunkOptions,
                taskHandler: taskHandler,
                progressHandler: { chunkProgress in
                    let total = Progress(totalUnitCount: fileSize)
                    total.completedUnitCount = completedBytes + chunkProgress.completedUnitCount
                    progressHandler(total)
                }
            )

            guard result.error == .success else {
                return (chunksDirectoryUrl, result.error)
            }

            uploadedBytes += (try? FileManager.default.attributesOfItem(atPath: chunkPath)[.size] as? Int64) ?? 0
            chunkUploadCompleteHandler(RemoteFileChunk(ncKitChunk: chunk, remoteChunkStoreFolderName: remoteChunkStoreFolderName))
        }

        return (chunksDirectoryUrl, .success)
    }

    public func assembleChunkedUpload(
        remoteChunkStoreFolderName: String,
        remotePath: String,
        size: Int64,
        creationDate: Date?,
        modificationDate: Date?,
        account: Account,
        options: NKRequestOptions,
        taskHandler: @escaping (URLSessionTask) -> Void
    ) async -> (ocId: String?, etag: String?, error: NKError) {
        var (headers, _, overwrite) = chunkedUploadHeaders(for: remotePath, options: options)
        headers["OC-Total-Length"] = String(size)

        if let creationDate, creationDate.timeIntervalSince1970 > 0 {
            headers["X-OC-CTime"] = "\(creationDate.timeIntervalSince1970)"
        }

        if let modificationDate, modificationDate.timeIntervalSince1970 > 0 {
            headers["X-OC-MTime"] = "\(modificationDate.timeIntervalSince1970)"
        }

        // The server joins the chunks within the request, so it may take longer than others, as NextcloudKit allows for.
        let timeout = min(max(Double(size) / Self.bytesPerGigabyte * Self.assemblySecondsPerGigabyte, Self.minimumAssemblySeconds), Self.maximumAssemblySeconds)

        let (_, response, error) = await moveFileOrFolderAsync(
            serverUrlFileNameSource: chunkFolderUrl(remoteChunkStoreFolderName, account: account) + "/.file",
            serverUrlFileNameDestination: remotePath,
            overwrite: overwrite,
            account: account.ncKitAccount,
            options: options.withUploadHeaders(headers, timeout: timeout),
            taskHandler: taskHandler
        )

        let allHeaderFields = response?.response?.allHeaderFields
        let ocId = nkCommonInstance.findHeader("oc-fileid", allHeaderFields: allHeaderFields)
        let etag = nkCommonInstance.normalizedETag(nkCommonInstance.findHeader("oc-etag", allHeaderFields: allHeaderFields))
        return (ocId, etag, error)
    }

    private static let webDavUploadsUrlSuffix = "/remote.php/dav/uploads/"
    private static let bytesPerGigabyte = 1e9
    private static let assemblySecondsPerGigabyte: TimeInterval = 180
    private static let minimumAssemblySeconds: TimeInterval = 60
    private static let maximumAssemblySeconds: TimeInterval = 1800

    public func removeLocalChunks(remoteChunkStoreFolderName: String) throws {
        let chunksDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(remoteChunkStoreFolderName, isDirectory: true)

        do {
            try FileManager.default.removeItem(at: chunksDirectory)
        } catch CocoaError.fileNoSuchFile {
            // Nothing remains to clean up.
        }
    }

    public func move(
        remotePathSource: String,
        remotePathDestination: String,
        overwrite: Bool,
        account: Account,
        options: NKRequestOptions,
        taskHandler: @escaping (URLSessionTask) -> Void
    ) async -> (account: String, data: Data?, error: NKError) {
        await withCheckedContinuation { continuation in
            moveFileOrFolder(
                serverUrlFileNameSource: remotePathSource,
                serverUrlFileNameDestination: remotePathDestination,
                overwrite: overwrite,
                account: account.ncKitAccount,
                options: options,
                taskHandler: taskHandler
            ) { account, data, error in
                continuation.resume(returning: (account, data?.data, error))
            }
        }
    }

    public func enumerate(
        remotePath: String,
        depth: EnumerateDepth,
        showHiddenFiles: Bool = false,
        includeHiddenFiles: [String] = [],
        requestBody: Data? = nil,
        account: Account,
        options: NKRequestOptions = .init(),
        taskHandler: @escaping (URLSessionTask) -> Void = { _ in }
    ) async -> (
        account: String, files: [NKFile], data: AFDataResponse<Data>?, error: NKError
    ) {
        await withCheckedContinuation { continuation in
            readFileOrFolder(
                serverUrlFileName: remotePath,
                depth: depth.rawValue,
                showHiddenFiles: showHiddenFiles,
                includeHiddenFiles: includeHiddenFiles,
                requestBody: requestBody,
                account: account.ncKitAccount,
                options: options,
                taskHandler: taskHandler
            ) { account, files, data, error in
                continuation.resume(returning: (account, files ?? [], data, error))
            }
        }
    }

    /// - Parameters:
    ///   - options: Request options, including any precondition for deleting the server item.
    ///   - taskHandler: Receives the delete request's URL session task so the caller can cancel it.
    public func delete(
        remotePath: String,
        account: Account,
        options: NKRequestOptions = .init(),
        taskHandler: @escaping (URLSessionTask) -> Void = { _ in }
    ) async -> (account: String, response: HTTPURLResponse?, error: NKError) {
        await withCheckedContinuation { continuation in
            deleteFileOrFolder(
                serverUrlFileName: remotePath,
                account: account.ncKitAccount,
                options: options,
                taskHandler: taskHandler
            ) { account, response, error in
                continuation.resume(returning: (account, response?.response, error))
            }
        }
    }

    public func lockUnlockFile(serverUrlFileName: String, type: NKLockType?, shouldLock: Bool, account: Account, options: NKRequestOptions, taskHandler: @escaping (URLSessionTask) -> Void) async throws -> NKLock? {
        try await lockUnlockFile(serverUrlFileName: serverUrlFileName, type: type, shouldLock: shouldLock, account: account.ncKitAccount, options: options, taskHandler: taskHandler)
    }

    public func restoreFromTrash(
        filename: String,
        account: Account,
        options: NKRequestOptions,
        taskHandler: @escaping (_ task: URLSessionTask) -> Void
    ) async -> (account: String, data: Data?, error: NKError) {
        let trashFileUrl = account.trashUrl + "/" + filename
        let recoverFileUrl = account.trashRestoreUrl + "/" + filename

        return await move(
            remotePathSource: trashFileUrl,
            remotePathDestination: recoverFileUrl,
            overwrite: true,
            account: account,
            options: options,
            taskHandler: taskHandler
        )
    }

    public func downloadThumbnail(
        url: URL,
        account: Account,
        options: NKRequestOptions,
        taskHandler: @escaping (URLSessionTask) -> Void
    ) async -> (account: String, data: Data?, error: NKError) {
        await withCheckedContinuation { continuation in
            downloadPreview(
                url: url, account: account.ncKitAccount, options: options, taskHandler: taskHandler
            ) { account, data, error in
                continuation.resume(returning: (account, data?.data, error))
            }
        }
    }

    public func fetchCapabilities(
        account: Account,
        options: NKRequestOptions = .init(),
        taskHandler: @escaping (_ task: URLSessionTask) -> Void = { _ in }
    ) async -> (account: String, capabilities: Capabilities?, data: Data?, error: NKError) {
        await withCheckedContinuation { continuation in
            getCapabilities(account: account.ncKitAccount, options: options, taskHandler: taskHandler) { account, _, responseData, error in
                let capabilities = responseData?.data.flatMap { Capabilities(data: $0) }
                continuation.resume(returning: (account, capabilities, responseData?.data, error))
            }
        }
    }

    public func tryAuthenticationAttempt(
        account: Account,
        options _: NKRequestOptions = .init(),
        taskHandler _: @escaping (_ task: URLSessionTask) -> Void = { _ in }
    ) async -> AuthenticationAttemptResultState {
        await tryAuthenticationAttempt(account: account, sessionKey: account.ncKitAccount)
    }

    func tryAuthenticationAttempt(
        account: Account,
        sessionKey: String,
        options: NKRequestOptions = .init()
    ) async -> AuthenticationAttemptResultState {
        let (_, files, response, error) = await readFileOrFolderAsync(
            serverUrlFileName: account.davFilesUrl + "/",
            depth: EnumerateDepth.target.rawValue,
            account: sessionKey,
            options: options
        )

        guard error == .success else {
            nkLog(error: "Error in auth check: \(error.errorDescription)")
            return error.isCouldntConnectError ? .connectionError : .authenticationError
        }

        let multiStatusCode = 207
        guard response?.response?.statusCode == multiStatusCode,
              files?.count == 1,
              let root = files?.first,
              root.directory
        else {
            return .authenticationError
        }

        // NextcloudKit puts the full URL in serverUrl when it recognizes the files root.
        let rootURL = if root.fileName == nkCommonInstance.rootFileName, root.serverUrl.hasSuffix(root.path + account.id) {
            root.serverUrl
        } else {
            root.serverUrl + "/" + root.fileName
        }
        let expectedRoots = account.davResponseForms(of: account.davFilesUrl)
        return expectedRoots.contains { $0.utf8.elementsEqual(rootURL.utf8) } ? .success : .authenticationError
    }
}
