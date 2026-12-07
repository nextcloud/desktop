//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit
import UniformTypeIdentifiers

public extension Item {
    private static func hasAliasSignature(at url: URL) -> Bool {
        guard let fileHandle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fileHandle.close() }

        // Apple bookmark and alias files start with this signature.
        let signature = Data("book".utf8)
        return (try? fileHandle.read(upToCount: signature.count)) == signature
    }

    /// Download a file. When a version is supplied, verify its file ID and ETag before sending a conditional GET.
    ///
    /// - Parameters:
    ///   - remotePath: Server path of the file.
    ///   - localPath: Temporary destination for the downloaded contents.
    ///   - itemIdentifier: Expected File Provider item identifier, also used to register tasks.
    ///   - domain: Domain used to register tasks, if available.
    ///   - progress: Progress whose cancellation stops the transfer.
    ///   - matchingETag: Strong ETag required for a guarded download, or `nil` for a regular download.
    ///   - cancellation: Cancellation scope that owns the network requests.
    /// - Returns: The transfer result, or a stale-read error if the source check or a download response cannot establish the expected version.
    private func downloadFileContents(
        remotePath: String,
        localPath: String,
        itemIdentifier: NSFileProviderItemIdentifier,
        domain: NSFileProviderDomain?,
        progress: Progress,
        matchingETag: String? = nil,
        cancellation: NetworkOperationCancellation
    ) async -> NKError {
        guard !progress.isCancelled, !Task.isCancelled else {
            return NKError(errorCode: NSURLErrorCancelled, errorDescription: CocoaError(.userCancelled).localizedDescription)
        }
        let registerTask: @Sendable (URLSessionTask) -> Void = { task in
            if let domain {
                NSFileProviderManager(for: domain)?.register(task, forItemWithIdentifier: itemIdentifier, completionHandler: { _ in })
            }
        }
        if let matchingETag {
            let source = await readSourceFile(
                at: remotePath,
                cancellation: cancellation,
                taskHandler: registerTask
            )
            if cancellation.isCancelled {
                return .cancelled
            }
            guard source.error == .success,
                  let file = source.file,
                  file.ocId == itemIdentifier.rawValue,
                  !file.directory,
                  let sourceETag = etagForConditionalWrite(file.etag),
                  sourceETag.utf8.elementsEqual(matchingETag.utf8)
            else { return .staleRemoteRead }
        }
        let ifMatch = matchingETag.map { "\"\($0)\"" }
        let (_, response, error) = await remoteInterface.downloadAsync(
            serverUrlFileName: remotePath,
            fileNameLocalPath: localPath,
            account: account.ncKitAccount,
            options: .init(customHeader: ifMatch.map { ["If-Match": $0, "Cache-Control": "no-cache"] }),
            requestHandler: { cancellation.register(request: $0) },
            taskHandler: { task in
                cancellation.register(task: task)
                registerTask(task)
            },
            progressHandler: { _ in }
        )
        guard !progress.isCancelled, !Task.isCancelled else {
            return NKError(errorCode: NSURLErrorCancelled, errorDescription: CocoaError(.userCancelled).localizedDescription)
        }
        if ifMatch != nil, error.isNotFoundError {
            return .staleRemoteRead
        }
        if error == .success, let ifMatch {
            let completeDownloadStatus = 200
            guard let httpResponse = response?.response,
                  httpResponse.statusCode == completeDownloadStatus,
                  httpResponse.value(forHTTPHeaderField: "Content-Range") == nil
            else { return .staleRemoteRead }
            if let receivedETag = httpResponse.value(forHTTPHeaderField: "ETag"),
               !receivedETag.utf8.elementsEqual(ifMatch.utf8)
            {
                return .staleRemoteRead
            }
        }
        return error
    }

    /// Stage a directory and its descendants for a single download completion. A package can include listed children whose local metadata is still marked deleted.
    ///
    /// - Parameters:
    ///   - itemIdentifier: Identifier of the directory requested by File Provider.
    ///   - directoryLocalPath: Temporary directory into which to write the contents.
    ///   - rootMetadata: Directory metadata read when the download began.
    ///   - requestedFolderIsPackage: Whether the requested directory is a package, based on the metadata read at the start.
    ///   - domain: Domain used to register tasks, if available.
    ///   - progress: Progress for the transfer and its cancellation.
    ///   - operation: Download operation that owns the directory and the shared cancellation scope.
    ///   - childOperations: Receives download operations for the caller to complete or clean up.
    ///   - downloadedMetadatas: Receives the metadata used to publish completed downloads, keyed by item identifier.
    /// - Returns: Server identifiers of downloaded files.
    /// - Throws: An error if a listing or transfer fails, a staged item becomes stale, the transfer is canceled, or a local directory cannot be created.
    private func fetchDirectoryContents(
        itemIdentifier: NSFileProviderItemIdentifier,
        directoryLocalPath: String,
        rootMetadata: SendableItemMetadata,
        requestedFolderIsPackage: Bool,
        domain: NSFileProviderDomain?,
        progress: Progress,
        operation: DownloadOperation,
        childOperations: inout [DownloadOperation],
        downloadedMetadatas: inout [String: SendableItemMetadata]
    ) async throws -> [String] {
        func checkFetchCancellation() throws {
            if progress.isCancelled || Task.isCancelled {
                throw operation.error(for: CocoaError(.userCancelled))
            }
        }

        func fetchError(_ error: NKError, readingRoot: Bool = false) -> Error {
            if error == .staleRemoteRead {
                return CocoaError(.fileReadUnknown)
            }
            // A missing descendant does not mean the folder requested by File Provider is gone.
            if error.isNotFoundError, !readingRoot {
                return NSFileProviderError(.cannotSynchronize)
            }
            return error.fileProviderError(handlingNoSuchItemErrorUsingItemIdentifier: itemIdentifier)
                ?? NSFileProviderError(.cannotSynchronize)
        }

        progress.totalUnitCount = 1 // Add 1 for final procedures

        let directoryRemotePath = rootMetadata.remotePath()
        var remoteDirectories = [(metadata: rootMetadata, operation: operation, packageContents: requestedFolderIsPackage)]
        var downloadedFileOcIds: [String] = []
        while !remoteDirectories.isEmpty {
            let directory = remoteDirectories.removeFirst()
            let remoteDirectoryPath = directory.metadata.remotePath()
            func readDirectory() async throws -> RemoteReadResult {
                try checkFetchCancellation()
                try dbManager.validateDownload(directory.operation)
                let result = await Enumerator.readServerUrl(
                    remoteDirectoryPath,
                    account: account,
                    sourceMetadata: directory.metadata,
                    remoteInterface: remoteInterface,
                    dbManager: dbManager,
                    domain: domain,
                    enumeratedItemIdentifier: itemIdentifier,
                    expectedDirectoryOcId: directory.operation.ocId,
                    fetchingDirectoryContents: true,
                    taskHandler: { operation.cancellation.register(task: $0) },
                    log: logger.log
                )
                try checkFetchCancellation()
                return result
            }
            var readResult = try await readDirectory()
            if readResult.error == .staleRemoteRead {
                readResult = try await readDirectory()
                // The first listing identified this directory before reconciliation rejected its snapshot.
                if readResult.error?.isNotFoundError == true {
                    throw CocoaError(.fileReadUnknown)
                }
            }

            if let readError = readResult.error, readError != .success {
                logger.error("Could not enumerate directory contents.", [.name: metadata.fileName, .url: remoteDirectoryPath, .error: readError])

                throw fetchError(readError, readingRoot: directory.operation.identifier == operation.identifier)
            }

            guard var metadatas = readResult.metadatas, !metadatas.isEmpty else {
                logger.error("Could not fetch directory contents.", [.name: metadata.fileName, .url: remoteDirectoryPath])
                throw NSFileProviderError(.cannotSynchronize)
            }

            try dbManager.validateDownload(directory.operation)
            let directoryMetadata = metadatas.removeFirst()
            downloadedMetadatas[directoryMetadata.ocId] = directoryMetadata
            if directory.packageContents {
                try dbManager.ensurePackageDownloadMembersExist(metadatas, for: directory.operation)
            } else {
                metadatas = try dbManager.directoryDownloadMetadatas(metadatas)
            }
            progress.totalUnitCount += Int64(metadatas.count)

            for metadata in metadatas {
                try checkFetchCancellation()
                let remotePath = metadata.remotePath()
                let relativePath =
                    remotePath.replacingOccurrences(of: directoryRemotePath, with: "")
                let childLocalPath = directoryLocalPath + relativePath
                let childOperation = operation.childOperation(for: metadata.ocId)

                guard let stagedMetadata = dbManager.beginDownload(
                    childOperation,
                    listedMetadata: metadata,
                    allowsDeletedPackageMember: directory.packageContents
                ) else {
                    throw NSFileProviderError(.cannotSynchronize)
                }
                childOperations.append(childOperation)
                downloadedMetadatas[metadata.ocId] = metadata
                if metadata.directory {
                    // Ordinary subfolders inside a package still contain package members.
                    let childPackageContents = directory.packageContents || Self.isBundleOrPackage(
                        contentType: Self.contentType(for: metadata),
                        filename: Self.filename(for: metadata)
                    )
                    remoteDirectories.append((
                        metadata: metadata,
                        operation: childOperation,
                        packageContents: childPackageContents
                    ))
                    try FileManager.default.createDirectory(
                        at: URL(fileURLWithPath: childLocalPath),
                        withIntermediateDirectories: true,
                        attributes: nil
                    )
                } else {
                    let identifier = NSFileProviderItemIdentifier(metadata.ocId)

                    let error = await downloadFileContents(
                        remotePath: remotePath,
                        localPath: childLocalPath,
                        itemIdentifier: identifier,
                        domain: domain,
                        progress: progress,
                        matchingETag: stagedMetadata.retainsLocalUpload ? etagForConditionalWrite(stagedMetadata.etag) : nil,
                        cancellation: operation.cancellation
                    )

                    guard error == .success else {
                        logger.error("Could not acquire contents of item.", [.name: metadata.fileName, .url: remotePath, .error: error])
                        let cancelled = error.errorCode == NSURLErrorCancelled
                        _ = try? dbManager.finishDownload(
                            childOperation,
                            status: cancelled ? .normal : .downloadError,
                            downloaded: false,
                            error: cancelled ? nil : error.errorDescription
                        )
                        throw operation.error(for: fetchError(error))
                    }
                    try dbManager.validateDownload(childOperation)
                    // The server can list an alias as a generic file, so recheck known aliases when their ETag changes.
                    if stagedMetadata.etag != metadata.etag,
                       stagedMetadata.contentType == UTType.aliasFile.identifier,
                       Self.hasAliasSignature(at: URL(fileURLWithPath: childLocalPath))
                    {
                        downloadedMetadatas[metadata.ocId]?.contentType = UTType.aliasFile.identifier
                    }
                    downloadedFileOcIds.append(metadata.ocId)
                }

                progress.completedUnitCount += 1
            }
        }

        return downloadedFileOcIds
    }

    /// Fetch contents for File Provider. A guarded fetch may return the server version while preserving a pending upload in the metadata database.
    ///
    /// - Parameters:
    ///   - domain: Domain used to register tasks and refresh download actions, if available.
    ///   - progress: Progress for the fetch and its cancellation.
    ///   - dbManager: Metadata database that owns download state.
    /// - Returns: A contents URL and the current item on success, or the error that prevented the fetch.
    func fetchContents(
        domain: NSFileProviderDomain? = nil,
        progress: Progress = .init(),
        dbManager: FilesDatabaseManager
    ) async -> (URL?, Item?, Error?) {
        await NetworkOperationCancellation(log: logger.log).run(progress: progress) { @Sendable cancellation in
            await self.performFetchContents(domain: domain, progress: progress, dbManager: dbManager, cancellation: cancellation)
        }
    }

    internal func performFetchContents(
        domain: NSFileProviderDomain?,
        progress: Progress,
        dbManager: FilesDatabaseManager,
        cancellation: NetworkOperationCancellation
    ) async -> (URL?, Item?, Error?) {
        guard !progress.isCancelled, !Task.isCancelled else {
            return (nil, nil, CocoaError(.userCancelled))
        }
        let ocId = itemIdentifier.rawValue
        guard metadata.classFile != "lock", !isLockFileName(filename) else {
            logger.info("System requested fetch of lock file, will just provide local contents URL if possible.", [.name: filename])

            if let domain, let localUrl = await localUrlForContents(domain: domain) {
                return (localUrl, self, nil)
            } else {
                logger.error("Could not get local content URL for lock file.")
                return (nil, self, NSFileProviderError(.excludedFromSync))
            }
        }

        // Give each fetch its own destination so cleanup cannot remove another fetch's contents.
        let localPath = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let operation = DownloadOperation(ocId: ocId, cancellation: cancellation, log: logger.log)
        guard var updatedMetadata = dbManager.beginDownload(operation) else {
            logger.error("Could not acquire updated metadata, unable to update item status to downloading.", [.item: itemIdentifier])

            if let current = dbManager.itemMetadata(ocId: ocId), !current.deleted {
                return (nil, nil, NSFileProviderError(.cannotSynchronize))
            }
            return (
                nil,
                nil,
                NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier)
            )
        }

        let serverUrlFileName = updatedMetadata.remotePath()
        let currentContentType = Self.contentType(for: updatedMetadata)
        let isDirectory = currentContentType.conforms(to: .directory)
        logger.debug("Fetching item.", [.name: updatedMetadata.fileName, .url: serverUrlFileName])

        var childOperations: [DownloadOperation] = []
        var downloadedMetadatas: [String: SendableItemMetadata] = [:]
        var downloadedFileOcIds: [String] = []
        var contentsReturned = false
        var fetchErrorDescription: String?
        var fetchWasCancelled = false
        defer {
            if !contentsReturned {
                for childOperation in childOperations {
                    _ = try? dbManager.finishDownload(childOperation, status: .normal, downloaded: false)
                }
                let cancelled = fetchWasCancelled || cancellation.isCancelled || Task.isCancelled
                _ = try? dbManager.finishDownload(
                    operation,
                    status: cancelled ? .normal : .downloadError,
                    downloaded: false,
                    error: cancelled ? nil : fetchErrorDescription
                )
                do {
                    try FileManager.default.removeItem(at: localPath)
                } catch CocoaError.fileNoSuchFile {
                    // Failure may precede creation of the temporary contents.
                } catch {
                    logger.error("Could not remove unreturned download contents.", [.item: ocId, .url: localPath, .error: error])
                }
            }
        }

        if isDirectory {
            logger.debug("is a directory, creating directory locally and fetching its contents.", [.item: ocId, .name: updatedMetadata.fileName])

            do {
                try FileManager.default.createDirectory(
                    at: localPath,
                    withIntermediateDirectories: true,
                    attributes: nil
                )
            } catch {
                logger.error("Could not create directory for item.", [.name: updatedMetadata.fileName, .error: error, .url: localPath])

                fetchErrorDescription = error.localizedDescription
                return (nil, nil, operation.error(for: error))
            }

            do {
                let requestedFolderIsPackage = Self.isBundleOrPackage(
                    contentType: currentContentType,
                    filename: Self.filename(for: updatedMetadata)
                )
                downloadedFileOcIds = try await fetchDirectoryContents(
                    itemIdentifier: itemIdentifier,
                    directoryLocalPath: localPath.path,
                    rootMetadata: updatedMetadata,
                    requestedFolderIsPackage: requestedFolderIsPackage,
                    domain: domain,
                    progress: progress,
                    operation: operation,
                    childOperations: &childOperations,
                    downloadedMetadatas: &downloadedMetadatas
                )
            } catch {
                logger.error("Could not fetch directory contents.", [.item: ocId, .error: error])

                fetchWasCancelled = error is CancellationError || (error as? CocoaError)?.code == .userCancelled
                fetchErrorDescription = error.localizedDescription
                return (nil, nil, operation.error(for: error))
            }

        } else {
            let matchingETag = updatedMetadata.retainsLocalUpload ? etagForConditionalWrite(updatedMetadata.etag) : nil
            let error = await downloadFileContents(
                remotePath: serverUrlFileName,
                localPath: localPath.path,
                itemIdentifier: itemIdentifier,
                domain: domain,
                progress: progress,
                matchingETag: matchingETag,
                cancellation: cancellation
            )

            if error != .success {
                logger.error("Could not acquire contents of item.", [.item: ocId, .name: updatedMetadata.fileName, .error: error])

                fetchWasCancelled = error.errorCode == NSURLErrorCancelled
                fetchErrorDescription = error.errorDescription
                return (nil, nil, operation.error(for: error.fileProviderError(
                    handlingNoSuchItemErrorUsingItemIdentifier: itemIdentifier
                ) ?? NSFileProviderError(.cannotSynchronize)))
            }
        }

        guard !progress.isCancelled, !Task.isCancelled else {
            return (nil, nil, operation.error(for: CocoaError(.userCancelled)))
        }
        logger.debug("Acquired contents of item.", [.item: ocId, .name: updatedMetadata.fileName])

        var detectedContentType: String?
        if !isDirectory,
           updatedMetadata.contentType != UTType.aliasFile.identifier,
           Self.hasAliasSignature(at: localPath)
        {
            logger.debug("Detected macOS alias file by magic number.", [.name: updatedMetadata.fileName])
            updatedMetadata.contentType = UTType.aliasFile.identifier
            detectedContentType = UTType.aliasFile.identifier
        }

        let parentItemIdentifier = await dbManager.parentItemIdentifierWithRemoteFallback(
            fromMetadata: updatedMetadata,
            remoteInterface: remoteInterface,
            account: account,
            taskHandler: { cancellation.register(task: $0) },
            isCancelled: { cancellation.isCancelled }
        )
        guard !progress.isCancelled, !Task.isCancelled else {
            return (nil, nil, operation.error(for: CocoaError(.userCancelled)))
        }
        guard let parentItemIdentifier else {
            logger.error("Could not find parent item id for file.", [.name: metadata.fileName])

            let error = NSFileProviderError(.cannotSynchronize)
            fetchErrorDescription = error.localizedDescription
            return (nil, nil, operation.error(for: error))
        }

        let displayFileActions = await Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: updatedMetadata.contentType)
        guard !progress.isCancelled, !Task.isCancelled else {
            return (nil, nil, operation.error(for: CocoaError(.userCancelled)))
        }

        let remoteSupportsTrash = await remoteInterface.supportsTrash(account: account)
        guard !progress.isCancelled, !Task.isCancelled else {
            return (nil, nil, operation.error(for: CocoaError(.userCancelled)))
        }
        do {
            if isDirectory {
                updatedMetadata = try dbManager.finishDirectoryDownload(operation, children: childOperations, metadatas: downloadedMetadatas)
                progress.completedUnitCount += 1
            } else {
                updatedMetadata = try dbManager.finishDownload(
                    operation,
                    status: .normal,
                    downloaded: true,
                    contentType: detectedContentType
                )
            }
        } catch {
            fetchErrorDescription = error.localizedDescription
            // File Provider accepts only Cocoa and File Provider errors.
            // Report a metadata write failure as a retryable synchronization error.
            let errorDomain = (error as NSError).domain
            let completionError: Error = if errorDomain == NSCocoaErrorDomain || errorDomain == NSFileProviderErrorDomain {
                error
            } else {
                NSFileProviderError(.cannotSynchronize)
            }
            return (nil, nil, operation.error(for: completionError))
        }

        // Refresh ancestor actions after the successful download state has been saved (#10085).
        if let domain, let manager = NSFileProviderManager(for: domain) {
            let fileOcIds = isDirectory ? Set(downloadedFileOcIds) : [ocId]
            if !fileOcIds.isEmpty {
                refreshRemoveDownloadVisibility(
                    forAncestorsOfFileOcIds: fileOcIds,
                    domain: domain.identifier,
                    manager: manager,
                    dbManager: dbManager,
                    logger: logger
                )
            }
        }
        let fpItem = Item(
            metadata: updatedMetadata,
            parentItemIdentifier: parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: remoteSupportsTrash,
            log: logger.log
        )

        // The caller owns the contents once we return them, even if cancellation arrives now.
        contentsReturned = true
        return (localPath, fpItem, nil)
    }

    internal func performFetchThumbnail(
        size: CGSize,
        domain: NSFileProviderDomain?,
        progress: Progress,
        cancellation: NetworkOperationCancellation
    ) async -> (Data?, Error?) {
        guard !progress.isCancelled, !Task.isCancelled else {
            return (nil, CocoaError(.userCancelled))
        }
        guard let thumbnailUrl = metadata.thumbnailUrl(size: size) else {
            logger.debug("Unknown thumbnail URL.", [.item: itemIdentifier, .name: filename])
            return (nil, NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier))
        }

        logger.debug("Fetching thumbnail.", [.name: filename, .url: thumbnailUrl])

        let (_, data, error) = await remoteInterface.downloadThumbnail(
            url: thumbnailUrl, account: account, options: .init(), taskHandler: { task in
                cancellation.register(task: task)
                if let domain {
                    NSFileProviderManager(for: domain)?.register(
                        task,
                        forItemWithIdentifier: self.itemIdentifier,
                        completionHandler: { _ in }
                    )
                }
            }
        )

        guard !progress.isCancelled, !Task.isCancelled else {
            return (nil, CocoaError(.userCancelled))
        }
        if error != .success {
            logger.error("Could not acquire thumbnail.", [.item: itemIdentifier, .name: filename, .url: thumbnailUrl, .error: error])
        }

        return (data, error.fileProviderError(
            handlingNoSuchItemErrorUsingItemIdentifier: itemIdentifier
        ))
    }
}
