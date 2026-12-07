//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
import Foundation
import NextcloudCapabilitiesKit
@testable import NextcloudFileProviderKit
import NextcloudKit

public struct TestableRemoteInterface: RemoteInterface, @unchecked Sendable {
    public typealias FetchCapabilitiesHandler = @Sendable (Account, NKRequestOptions, @Sendable @escaping (URLSessionTask) -> Void) async -> FetchResult

    public let fetchCapabilitiesHandler: FetchCapabilitiesHandler?

    public init(fetchCapabilitiesHandler: FetchCapabilitiesHandler?) {
        self.fetchCapabilitiesHandler = fetchCapabilitiesHandler
    }

    public func setDelegate(_: any NextcloudKitDelegate) {}

    public func createFolder(
        remotePath _: String,
        account _: Account,
        options _: NKRequestOptions,
        taskHandler _: @escaping (URLSessionTask) -> Void
    ) async -> (account: String, ocId: String?, date: NSDate?, error: NKError) {
        ("", nil, nil, .invalidResponseError)
    }

    public func upload(
        remotePath _: String,
        localPath _: String,
        creationDate _: Date?,
        modificationDate _: Date?,
        account _: Account,
        options _: NKRequestOptions,
        requestHandler _: @escaping (UploadRequest) -> Void,
        taskHandler _: @Sendable @escaping (URLSessionTask) -> Void,
        progressHandler _: @escaping (Progress) -> Void
    ) async -> (
        account: String,
        ocId: String?,
        etag: String?,
        date: NSDate?,
        size: Int64,
        response: HTTPURLResponse?,
        remoteError: NKError
    ) {
        ("", nil, nil, nil, 0, nil, .invalidResponseError)
    }

    public func chunkedUpload(
        localPath _: String,
        remotePath _: String,
        remoteChunkStoreFolderName _: String,
        chunkSize _: Int,
        remainingChunks _: [RemoteFileChunk],
        creationDate _: Date?,
        modificationDate _: Date?,
        overwrite _: Bool,
        destinationEtag _: String?,
        account _: Account,
        options _: NKRequestOptions,
        currentNumChunksUpdateHandler _: @escaping (Int) -> Void,
        chunkCounter _: @escaping (Int) -> Void,
        log _: any FileProviderLogging,
        chunkUploadStartHandler _: @escaping ([RemoteFileChunk]) -> Void,
        requestHandler _: @escaping (UploadRequest) -> Void,
        taskHandler _: @Sendable @escaping (URLSessionTask) -> Void,
        progressHandler _: @escaping (Progress) -> Void,
        assemblyChecksum _: @escaping () throws -> String?,
        chunkUploadCompleteHandler _: @escaping (RemoteFileChunk) -> Void
    ) async -> (
        account: String,
        file: NKFile?,
        chunksDirectory: URL?,
        failure: UploadFailure?
    ) {
        ("", nil, nil, .other(.invalidResponseError))
    }

    public func stageChunkedUpload(
        localPath _: String,
        remotePath _: String,
        remoteChunkStoreFolderName _: String,
        chunkSize _: Int,
        remainingChunks _: [RemoteFileChunk],
        account _: Account,
        options _: NKRequestOptions,
        log _: any FileProviderLogging,
        chunkUploadStartHandler _: @escaping ([RemoteFileChunk]) -> Void,
        taskHandler _: @Sendable @escaping (URLSessionTask) -> Void,
        progressHandler _: @escaping (Progress) -> Void,
        chunkUploadCompleteHandler _: @escaping (RemoteFileChunk) -> Void
    ) async -> (chunksDirectory: URL?, error: NKError) {
        (nil, .invalidResponseError)
    }

    public func assembleChunkedUpload(
        remoteChunkStoreFolderName _: String,
        remotePath _: String,
        size _: Int64,
        creationDate _: Date?,
        modificationDate _: Date?,
        account _: Account,
        options _: NKRequestOptions,
        taskHandler _: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (ocId: String?, etag: String?, error: NKError) {
        (nil, nil, .invalidResponseError)
    }

    public func removeLocalChunks(remoteChunkStoreFolderName _: String) throws {}

    public func move(
        remotePathSource _: String,
        remotePathDestination _: String,
        overwrite _: Bool,
        account _: Account,
        options _: NKRequestOptions,
        taskHandler _: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, data: Data?, error: NKError) {
        ("", nil, .invalidResponseError)
    }

    public func downloadAsync(
        serverUrlFileName _: Any,
        fileNameLocalPath _: String,
        account _: String,
        options _: NKRequestOptions,
        requestHandler _: @escaping (_ request: DownloadRequest) -> Void,
        taskHandler _: @Sendable @escaping (_ task: URLSessionTask) -> Void,
        progressHandler _: @escaping (_ progress: Progress) -> Void
    ) async -> (
        account: String,
        response: AFDownloadResponse<URL?>?,
        nkError: NKError
    ) {
        ("", nil, .invalidResponseError)
    }

    public func enumerate(
        remotePath _: String,
        depth _: EnumerateDepth,
        showHiddenFiles _: Bool,
        includeHiddenFiles _: [String],
        requestBody _: Data?,
        account _: Account,
        options _: NKRequestOptions,
        taskHandler _: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, files: [NKFile], data: AFDataResponse<Data>?, error: NKError) {
        ("", [], nil, .invalidResponseError)
    }

    public func delete(
        remotePath _: String,
        account _: Account,
        options _: NKRequestOptions,
        taskHandler _: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, response: HTTPURLResponse?, error: NKError) {
        ("", nil, .invalidResponseError)
    }

    public func lockUnlockFile(serverUrlFileName _: String, type _: NKLockType?, shouldLock _: Bool, account _: Account, options _: NKRequestOptions, taskHandler _: @Sendable @escaping (URLSessionTask) -> Void) async throws -> NKLock? {
        throw NKError.invalidResponseError
    }

    public func listingTrashAsync(
        filename _: String?,
        showHiddenFiles _: Bool,
        account _: String,
        options _: NKRequestOptions,
        taskHandler _: @Sendable @escaping (_ task: URLSessionTask) -> Void
    ) async -> (
        account: String,
        items: [NKTrash]?,
        responseData: AFDataResponse<Data>?,
        error: NKError
    ) {
        ("", [], nil, .invalidResponseError)
    }

    public func restoreFromTrash(
        filename _: String,
        account _: Account,
        options _: NKRequestOptions,
        taskHandler _: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, data: Data?, error: NKError) {
        ("", nil, .invalidResponseError)
    }

    public func downloadThumbnail(
        url _: URL,
        account _: Account,
        options _: NKRequestOptions,
        taskHandler _: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, data: Data?, error: NKError) {
        ("", nil, .invalidResponseError)
    }

    public func getUserProfileAsync(
        account _: String,
        options _: NKRequestOptions,
        taskHandler _: @Sendable @escaping (_ task: URLSessionTask) -> Void
    ) async -> (
        account: String,
        userProfile: NKUserProfile?,
        responseData: AFDataResponse<Data>?,
        error: NKError
    ) {
        ("", nil, nil, .invalidResponseError)
    }

    public func tryAuthenticationAttempt(
        account _: Account, options _: NKRequestOptions, taskHandler _: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> AuthenticationAttemptResultState {
        .connectionError
    }

    public typealias FetchResult = (account: String, capabilities: Capabilities?, data: Data?, error: NKError)

    public func fetchCapabilities(
        account: Account,
        options: NKRequestOptions = .init(),
        taskHandler: @Sendable @escaping (_ task: URLSessionTask) -> Void = { _ in }
    ) async -> FetchResult {
        guard let handler = fetchCapabilitiesHandler else {
            return (account.ncKitAccount, nil, nil, .invalidResponseError)
        }
        return await handler(account, options, taskHandler)
    }
}
