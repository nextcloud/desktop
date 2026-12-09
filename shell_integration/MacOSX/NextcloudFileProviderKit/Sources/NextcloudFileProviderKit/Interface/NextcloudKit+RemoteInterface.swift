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
        options: NKRequestOptions = .init(),
        taskHandler: @escaping (URLSessionTask) -> Void = { _ in }
    ) async -> AuthenticationAttemptResultState {
        let (_, files, response, error) = await readFileOrFolderAsync(
            serverUrlFileName: account.davFilesUrl + "/",
            depth: EnumerateDepth.target.rawValue,
            account: sessionKey,
            options: options,
            taskHandler: taskHandler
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
