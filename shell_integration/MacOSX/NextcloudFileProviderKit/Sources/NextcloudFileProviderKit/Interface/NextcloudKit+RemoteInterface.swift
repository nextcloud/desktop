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

///
/// The body of a WebDAV `SEARCH` request for the files and folders of `userId` whose name contains `term`.
///
/// The server compares names ignoring case. The request selects the properties a `PROPFIND` reads, so each match converts to the same metadata as a listed item.
///
func fileNameSearchRequestBody(term: String, limit: Int, userId: String, options: NKRequestOptions) -> String {
    let properties = NKProperties.properties(createProperties: options.createProperties, removeProperties: options.removeProperties)
    let scope = ("/files/" + userId).urlEncoded ?? ""

    return """
    <?xml version="1.0" encoding="UTF-8"?>
    <d:searchrequest xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:nc="http://nextcloud.org/ns">
        <d:basicsearch>
            <d:select>
                <d:prop>\(properties)</d:prop>
            </d:select>
            <d:from>
                <d:scope>
                    <d:href>\(scope.xmlEscaped)</d:href>
                    <d:depth>infinity</d:depth>
                </d:scope>
            </d:from>
            <d:where>
                <d:like>
                    <d:prop><d:displayname/></d:prop>
                    <d:literal>%\(term.xmlEscaped)%</d:literal>
                </d:like>
            </d:where>
            <d:orderby>
                <d:order>
                    <d:prop><d:getlastmodified/></d:prop>
                    <d:descending/>
                </d:order>
            </d:orderby>
            <d:limit>
                <d:nresults>\(limit)</d:nresults>
            </d:limit>
        </d:basicsearch>
    </d:searchrequest>
    """
}

private extension String {
    var xmlEscaped: String {
        replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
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
                let etag = self.nkCommonInstance.normalizedETag(self.nkCommonInstance.findHeader("oc-etag", allHeaderFields: allHeaderFields))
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
        account: Account,
        options: NKRequestOptions = .init(),
        currentNumChunksUpdateHandler _: @escaping (_ num: Int) -> Void = { _ in },
        chunkCounter _: @escaping (_ counter: Int) -> Void = { _ in },
        log: any FileProviderLogging,
        chunkUploadStartHandler: @escaping (_ filesChunk: [RemoteFileChunk]) -> Void = { _ in },
        requestHandler _: @escaping (_ request: UploadRequest) -> Void = { _ in },
        taskHandler: @escaping (_ task: URLSessionTask) -> Void = { _ in },
        progressHandler: @escaping (Progress) -> Void = { _ in },
        chunkUploadCompleteHandler: @escaping (_ fileChunk: RemoteFileChunk) -> Void = { _ in }
    ) async -> (account: String, file: NKFile?, chunksDirectory: URL?, nkError: NKError) {
        let logger = FileProviderLogger(category: "NextcloudKit+RemoteInterface", log: log)

        guard let remotePathComponents = chunkedUploadRemotePathComponents(from: remotePath) else {
            return ("", nil, nil, .urlError)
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
            return ("", nil, nil, .urlError)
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
                account: account.ncKitAccount,
                options: options,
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
                }
            )

            return (account, file, chunksOutputDirectoryUrl, .success)
        } catch is CancellationError {
            return (account.ncKitAccount, nil, chunksOutputDirectoryUrl, NKError(error: URLError(.cancelled)))
        } catch let nkError as NKError {
            return (account.ncKitAccount, nil, chunksOutputDirectoryUrl, nkError)
        } catch {
            return (account.ncKitAccount, nil, chunksOutputDirectoryUrl, NKError.urlError)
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

    public func searchFiles(
        nameContaining term: String,
        limit: Int,
        account: Account,
        options: NKRequestOptions = .init(),
        taskHandler: @escaping (URLSessionTask) -> Void = { _ in }
    ) async -> (account: String, files: [NKFile], error: NKError) {
        let (_, files, _, error) = await searchBodyRequestAsync(
            serverUrl: account.serverUrl,
            requestBody: fileNameSearchRequestBody(term: term, limit: limit, userId: account.id, options: options),
            showHiddenFiles: false,
            account: account.ncKitAccount,
            options: options,
            taskHandler: taskHandler
        )

        return (account.ncKitAccount, files ?? [], error)
    }

    public func delete(
        remotePath: String,
        account: Account,
        options _: NKRequestOptions = .init(),
        taskHandler _: @escaping (URLSessionTask) -> Void = { _ in }
    ) async -> (account: String, response: HTTPURLResponse?, error: NKError) {
        await withCheckedContinuation { continuation in
            deleteFileOrFolder(
                serverUrlFileName: remotePath, account: account.ncKitAccount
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
        // Test by trying to fetch user profile
        let (_, _, _, error) =
            await enumerate(remotePath: account.davFilesUrl + "/", depth: .target, account: account)

        if error != .success {
            nkLog(error: "Error in auth check: \(error.errorDescription)")
        }

        if error == .success {
            return .success
        } else if error.isCouldntConnectError {
            return .connectionError
        } else {
            return .authenticationError
        }
    }
}
