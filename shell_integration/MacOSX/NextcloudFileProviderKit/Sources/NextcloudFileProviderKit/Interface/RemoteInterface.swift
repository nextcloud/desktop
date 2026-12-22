//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
@preconcurrency import FileProvider
import Foundation
import NextcloudCapabilitiesKit
import NextcloudKit

///
/// Abstraction of the Nextcloud server APIs to call from the file provider extension.
///
/// Usually, the shared `NextcloudKit` instance is conforming to this and provided as an argument.
/// NextcloudKit is not mockable as of writing, hence this protocol was defined to enable testing.
///
public protocol RemoteInterface: Sendable {
    func setDelegate(_ delegate: NextcloudKitDelegate)

    func createFolder(
        remotePath: String,
        account: Account,
        options: NKRequestOptions,
        taskHandler: @Sendable @escaping (_ task: URLSessionTask) -> Void
    ) async -> (account: String, ocId: String?, date: NSDate?, error: NKError)

    func upload(
        remotePath: String,
        localPath: String,
        creationDate: Date?,
        modificationDate: Date?,
        account: Account,
        options: NKRequestOptions,
        requestHandler: @escaping (_ request: UploadRequest) -> Void,
        taskHandler: @Sendable @escaping (_ task: URLSessionTask) -> Void,
        progressHandler: @escaping (_ progress: Progress) -> Void
    ) async -> (
        account: String,
        ocId: String?,
        etag: String?,
        date: NSDate?,
        size: Int64,
        response: HTTPURLResponse?,
        remoteError: NKError
    )

    func chunkedUpload(
        localPath: String,
        remotePath: String,
        remoteChunkStoreFolderName: String,
        chunkSize: Int,
        remainingChunks: [RemoteFileChunk],
        creationDate: Date?,
        modificationDate: Date?,
        overwrite: Bool,
        destinationEtag: String?,
        account: Account,
        options: NKRequestOptions,
        currentNumChunksUpdateHandler: @escaping (_ num: Int) -> Void,
        chunkCounter: @escaping (_ counter: Int) -> Void,
        log: any FileProviderLogging,
        chunkUploadStartHandler: @escaping (_ filesChunk: [RemoteFileChunk]) -> Void,
        requestHandler: @escaping (_ request: UploadRequest) -> Void,
        taskHandler: @Sendable @escaping (_ task: URLSessionTask) -> Void,
        progressHandler: @escaping (Progress) -> Void,
        assemblyChecksum: @escaping () throws -> String?,
        chunkUploadCompleteHandler: @escaping (_ fileChunk: RemoteFileChunk) -> Void
    ) async -> (
        account: String,
        file: NKFile?,
        chunksDirectory: URL?,
        failure: UploadFailure?
    )

    func removeLocalChunks(remoteChunkStoreFolderName: String) throws

    func move(
        remotePathSource: String,
        remotePathDestination: String,
        overwrite: Bool,
        account: Account,
        options: NKRequestOptions,
        taskHandler: @Sendable @escaping (_ task: URLSessionTask) -> Void
    ) async -> (account: String, data: Data?, error: NKError)

    func downloadAsync(
        serverUrlFileName: Any,
        fileNameLocalPath: String,
        account: String,
        options: NKRequestOptions,
        requestHandler: @escaping (_ request: DownloadRequest) -> Void,
        taskHandler: @Sendable @escaping (_ task: URLSessionTask) -> Void,
        progressHandler: @escaping (_ progress: Progress) -> Void
    ) async -> (
        account: String,
        response: AFDownloadResponse<URL?>?,
        nkError: NKError
    )

    func enumerate(
        remotePath: String,
        depth: EnumerateDepth,
        showHiddenFiles: Bool,
        includeHiddenFiles: [String],
        requestBody: Data?,
        account: Account,
        options: NKRequestOptions,
        taskHandler: @Sendable @escaping (_ task: URLSessionTask) -> Void
    ) async -> (account: String, files: [NKFile], data: AFDataResponse<Data>?, error: NKError)

    func getFileFromFileIdAsync(
        fileId: String?,
        link: String?,
        account: String,
        options: NKRequestOptions,
        taskHandler: @Sendable @escaping (_ task: URLSessionTask) -> Void
    ) async -> (
        account: String,
        file: NKFile?,
        responseData: AFDataResponse<Data>?,
        error: NKError
    )

    func delete(
        remotePath: String,
        account: Account,
        options: NKRequestOptions,
        taskHandler: @Sendable @escaping (_ task: URLSessionTask) -> Void
    ) async -> (account: String, response: HTTPURLResponse?, error: NKError)

    func lockUnlockFile(serverUrlFileName: String, type: NKLockType?, shouldLock: Bool, account: Account, options: NKRequestOptions, taskHandler: @Sendable @escaping (_ task: URLSessionTask) -> Void) async throws -> NKLock?

    func listingTrashAsync(
        filename: String?,
        showHiddenFiles: Bool,
        account: String,
        options: NKRequestOptions,
        taskHandler: @Sendable @escaping (_ task: URLSessionTask) -> Void
    ) async -> (
        account: String,
        items: [NKTrash]?,
        responseData: AFDataResponse<Data>?,
        error: NKError
    )

    func restoreFromTrash(
        filename: String,
        account: Account,
        options: NKRequestOptions,
        taskHandler: @Sendable @escaping (_ task: URLSessionTask) -> Void
    ) async -> (account: String, data: Data?, error: NKError)

    func downloadThumbnail(
        url: URL,
        account: Account,
        options: NKRequestOptions,
        taskHandler: @Sendable @escaping (_ task: URLSessionTask) -> Void
    ) async -> (account: String, data: Data?, error: NKError)

    func fetchCapabilities(
        account: Account,
        options: NKRequestOptions,
        taskHandler: @Sendable @escaping (_ task: URLSessionTask) -> Void
    ) async -> (account: String, capabilities: Capabilities?, data: Data?, error: NKError)

    func getUserProfileAsync(
        account: String,
        options: NKRequestOptions,
        taskHandler: @Sendable @escaping (_ task: URLSessionTask) -> Void
    ) async -> (
        account: String,
        userProfile: NKUserProfile?,
        responseData: AFDataResponse<Data>?,
        error: NKError
    )

    func tryAuthenticationAttempt(
        account: Account,
        options: NKRequestOptions,
        taskHandler: @Sendable @escaping (_ task: URLSessionTask) -> Void
    ) async -> AuthenticationAttemptResultState
}

extension RemoteInterface {
    /// Read the destination without recording it in the metadata database.
    func uploadDestination(
        at remotePath: String,
        account: Account,
        sourceMetadata: SendableItemMetadata? = nil,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> Result<(metadata: SendableItemMetadata, responseBody: Data?)?, NKError> {
        guard !remotePath.contains(FilesDatabaseManager.holdingNameSeparator),
              let relativePath = account.filesRootRelativePath(for: remotePath, sourceMetadata: sourceMetadata)
        else {
            return .failure(.urlError)
        }

        let (_, files, response, error) = await enumerate(
            remotePath: remotePath,
            depth: .target,
            showHiddenFiles: true,
            includeHiddenFiles: [],
            requestBody: nil,
            account: account,
            options: .init(),
            taskHandler: taskHandler
        )
        guard error == .success else {
            return error.isNotFoundError ? .success(nil) : .failure(error)
        }
        guard let metadata = files.first?.toItemMetadata(),
              !metadata.ocId.isEmpty,
              metadata.account == account.ncKitAccount,
              let responsePath = account.filesRootRelativePath(for: metadata.remotePath(), sourceMetadata: metadata),
              responsePath.utf8.elementsEqual(relativePath.utf8)
        else {
            return .failure(.invalidResponseError)
        }
        return .success((metadata, response?.data))
    }

    /// A complete read guarded by the listed ETag can verify an upload even if DAV omits its checksum.
    func uploadedDigest(
        at remotePath: String,
        matching etag: String,
        size: Int64,
        account: Account,
        cancellation: NetworkOperationCancellation,
        logger: FileProviderLogger,
        taskHandler: @escaping @Sendable (URLSessionTask) -> Void
    ) async -> Data? {
        let temporaryFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporaryFile) }
        let ifMatch = "\"\(etag)\""
        let (_, response, downloadError) = await downloadAsync(
            serverUrlFileName: remotePath,
            fileNameLocalPath: temporaryFile.path,
            account: account.ncKitAccount,
            options: .init(customHeader: ["If-Match": ifMatch, "Cache-Control": "no-cache"]),
            requestHandler: { cancellation.register(request: $0) },
            taskHandler: { task in
                cancellation.register(task: task)
                taskHandler(task)
            },
            progressHandler: { _ in }
        )
        // Compression can change the ETag header, so a complete 200 answer to If-Match alone confirms the version.
        let completeDownloadStatus = 200
        guard !cancellation.isCancelled,
              downloadError == .success,
              let httpResponse = response?.response,
              httpResponse.statusCode == completeDownloadStatus,
              httpResponse.value(forHTTPHeaderField: "Content-Range") == nil
        else { return nil }

        do {
            let contents = try CreateUploadChecksum.digest(forFileAt: temporaryFile) {
                try cancellation.checkCancellation()
                try Task.checkCancellation()
            }
            return contents.size == size ? contents.digest : nil
        } catch {
            logger.error("Could not compare uploaded contents.", [.error: error, .url: remotePath])
            return nil
        }
    }
}

public extension RemoteInterface {
    /// Callers share one capabilities request per account.
    /// Cancelling a caller stops its wait. The request continues only while other callers still need it.
    func currentCapabilities(
        account: Account
    ) async -> (account: String, capabilities: Capabilities?, data: Data?, error: NKError) {
        await RetrievedCapabilitiesActor.shared.currentCapabilities(forAccount: account.ncKitAccount) { sharedTaskHandler in
            // Keep file-specific preconditions such as If-Match from affecting other callers.
            await fetchCapabilities(account: account, options: .init(), taskHandler: sharedTaskHandler)
        }
    }

    func supportsTrash(account: Account) async -> Bool {
        var remoteSupportsTrash = false

        let (_, capabilities, _, _) = await currentCapabilities(account: account)

        if let filesCapabilities = capabilities?.files {
            remoteSupportsTrash = filesCapabilities.undelete
        }

        return remoteSupportsTrash
    }
}
