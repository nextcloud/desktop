// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
import os

extension FilesDatabaseManager {
    private static let itemModifications = OSAllocatedUnfairLock(initialState: [String: Set<String>]())

    func beginItemModification(ocId: String) -> Bool {
        // Check both kinds of transfer ownership while holding the download lock.
        Self.downloadOperations.withLock { downloads in
            guard downloads[storeIdentity]?[ocId] == nil else { return false }
            return Self.itemModifications.withLock { modifications in
                modifications[storeIdentity, default: []].insert(ocId).inserted
            }
        }
    }

    func endItemModification(ocId: String) {
        Self.itemModifications.withLock { modifications in
            modifications[storeIdentity]?.remove(ocId)
            if modifications[storeIdentity]?.isEmpty == true {
                modifications.removeValue(forKey: storeIdentity)
            }
        }
    }

    func hasActiveItemModification(ocId: String) -> Bool {
        Self.itemModifications.withLock { $0[storeIdentity]?.contains(ocId) == true }
    }

    private func canDownloadDeletedPackageMember(_ item: ItemMetadataRecord) -> Bool {
        item.status == Status.normal.rawValue || item.status == Status.downloadError.rawValue
    }

    private func downloadMetadataIsCurrent(_ item: ItemMetadataRecord, for started: ActiveDownload) -> Bool {
        if let abandoned = started.abandonedUpload {
            return item.metadata == abandoned
                && item.remotePath().utf8.elementsEqual(started.remotePath.utf8)
                && item.etag.utf8.elementsEqual(started.etag.utf8)
                && !hasActiveItemModification(ocId: item.ocId)
        }
        return !item.retainsLocalUpload
    }

    /// Use listed server metadata for live children without undoing local deletions.
    func directoryDownloadMetadatas(_ metadatas: [SendableItemMetadata]) throws -> [SendableItemMetadata] {
        try writer.read { db in
            try metadatas.compactMap { metadata in
                guard let existing = try itemMetadata(ocId: metadata.ocId, in: db) else {
                    throw NSFileProviderError(.cannotSynchronize)
                }
                return existing.deleted ? nil : metadata
            }
        }
    }

    /// Insert missing package members and check that deleted members can be downloaded.
    func ensurePackageDownloadMembersExist(_ metadatas: [SendableItemMetadata], for operation: DownloadOperation) throws {
        guard !metadatas.isEmpty else { return }
        try Self.downloadOperations.withLock { operations in
            guard let activeDownloads = operations[storeIdentity],
                  let started = activeDownloads[operation.ocId],
                  started.operation.identifier == operation.identifier
            else {
                throw NSFileProviderError(.cannotSynchronize)
            }
            try write(durability: .full) { db in
                try operation.cancellation.checkCancellation()
                // A rename can land after the listing commits. Retry before inserting members at the old path.
                guard let directory = try directoryMetadata(ocId: operation.ocId, in: db),
                      directory.deleted == started.wasDeleted,
                      directory.hasSameRemotePath(as: started.remotePath)
                else {
                    throw NSFileProviderError(.cannotSynchronize)
                }
                for metadata in metadatas {
                    guard let existing = try itemMetadata(ocId: metadata.ocId, in: db) else {
                        try insertItemMetadata(metadata, in: db)
                        continue
                    }
                    if existing.deleted,
                       activeDownloads[metadata.ocId] != nil || !canDownloadDeletedPackageMember(existing)
                    {
                        throw NSFileProviderError(.cannotSynchronize)
                    }
                }
            }
        }
    }

    /// Register the current fetch and supersede an older download of the same item.
    ///
    /// A guarded fetch uses the confirmed server version and preserves the local upload state.
    ///
    /// - Parameters:
    ///   - operation: The download and cancellation state to register for its item.
    ///   - listedMetadata: The parent listing's metadata to check against the current record. Pass `nil` for a direct fetch.
    ///   - allowsDeletedPackageMember: Whether a listed, soft-deleted package member can be staged for folder completion.
    /// - Returns: The metadata to use for the fetch, or `nil` if the fetch cannot start.
    func beginDownload(
        _ operation: DownloadOperation,
        listedMetadata: SendableItemMetadata? = nil,
        allowsDeletedPackageMember: Bool = false
    ) -> SendableItemMetadata? {
        let ocId = operation.ocId
        let (metadata, supersededOperation): (SendableItemMetadata?, DownloadOperation?) = Self.downloadOperations.withLock { operations in
            guard !hasActiveItemModification(ocId: ocId) else { return (nil, nil) }
            let metadata = write("Could not start download in database.", [.item: ocId]) { db -> SendableItemMetadata? in
                guard var item = try itemMetadata(ocId: ocId, in: db) else { return nil }
                if item.deleted {
                    guard allowsDeletedPackageMember,
                          listedMetadata != nil,
                          operations[storeIdentity]?[ocId] == nil,
                          canDownloadDeletedPackageMember(item)
                    else { return nil }
                }
                if item.status == Status.uploadAwaitingReconciliation.rawValue || item.isPendingConflictCopy {
                    return nil
                }
                if item.retainsLocalUpload {
                    // A guarded fetch can materialize server bytes while preserving the local upload state.
                    guard !item.downloaded || !item.hasPendingUpload,
                          etagForConditionalWrite(item.etag) != nil
                    else {
                        return nil
                    }
                    if let listedMetadata {
                        guard item.remotePath().utf8.elementsEqual(listedMetadata.remotePath().utf8),
                              item.etag.utf8.elementsEqual(listedMetadata.etag.utf8)
                        else { return nil }
                    }
                    return item.metadata
                }
                if let listedMetadata {
                    // A sibling's transfer may have given another listing time to update this row.
                    guard item.serverUrl.precomposedStringWithCanonicalMapping == listedMetadata.serverUrl.precomposedStringWithCanonicalMapping else {
                        return nil
                    }
                    // A depth-1 read refreshes normal rows and skips rows with unfinished transfers.
                    if item.status == Status.normal.rawValue,
                       item.etag != listedMetadata.etag || !item.hasSameLocation(as: listedMetadata)
                    {
                        return nil
                    }
                }
                // A deleted package member is staged in memory until the whole folder succeeds.
                if !item.deleted {
                    item.status = Status.downloading.rawValue
                    item.downloaded = false
                    item.sessionError = ""
                    try item.upsertRow(db)
                }
                return item.metadata
            } ?? nil
            guard let metadata else { return (nil, nil) }
            let supersededOperation = operations[storeIdentity]?[ocId]?.operation
            operations[storeIdentity, default: [:]][ocId] = (
                operation,
                metadata.etag,
                metadata.remotePath(),
                metadata.deleted,
                metadata.retainsLocalUpload ? metadata : nil
            )
            return (metadata, supersededOperation)
        }
        // Cancellation resumes the old fetch, which may need the ownership lock for cleanup.
        if let supersededOperation, supersededOperation.identifier != operation.identifier {
            supersededOperation.supersede()
        }
        return metadata
    }

    /// Check a staged download without publishing or releasing its ownership.
    ///
    /// - Parameter operation: The staged fetch that must still own the item.
    /// - Throws: `.cannotSynchronize` if ownership or the required metadata changed,
    ///   or a database read error.
    func validateDownload(_ operation: DownloadOperation) throws {
        try Self.downloadOperations.withLock { operations in
            guard let started = operations[storeIdentity]?[operation.ocId],
                  started.operation.identifier == operation.identifier
            else {
                throw NSFileProviderError(.cannotSynchronize)
            }
            try writer.read { db in
                guard let item = try itemMetadata(ocId: operation.ocId, in: db),
                      item.deleted == started.wasDeleted,
                      downloadMetadataIsCurrent(item, for: started)
                else {
                    throw NSFileProviderError(.cannotSynchronize)
                }
            }
        }
    }

    /// Publish download metadata for a directory and its children in one transaction.
    ///
    /// Recheck ownership and metadata for every member before committing. A guarded fetch leaves
    /// the upload record intact and waits for File Provider to confirm materialization.
    ///
    /// - Parameters:
    ///   - operation: The fetch that owns the directory and supplies the cancellation state.
    ///   - children: The staged descendant fetches included in the same completion.
    ///   - metadatas: Metadata for the downloaded version of each item, keyed by file ID.
    /// - Returns: The completed directory metadata.
    /// - Throws: A File Provider error if an item changed or disappeared, a cancellation error, or a database error.
    @discardableResult
    func finishDirectoryDownload(
        _ operation: DownloadOperation,
        children: [DownloadOperation],
        metadatas: [String: SendableItemMetadata]
    ) throws -> SendableItemMetadata {
        try Self.downloadOperations.withLock { operations in
            let downloads = [operation] + children
            guard let activeDownloads = operations[storeIdentity],
                  downloads.allSatisfy({ activeDownloads[$0.ocId]?.operation.identifier == $0.identifier })
            else {
                throw NSFileProviderError(.cannotSynchronize)
            }
            let completed: SendableItemMetadata
            do {
                completed = try write(durability: .full) { db in
                    // Cancellation can arrive while this transaction waits for the writer.
                    try operation.cancellation.checkCancellation()
                    let items = try downloads.map { download in
                        guard let started = activeDownloads[download.ocId],
                              let item = try itemMetadata(ocId: download.ocId, in: db),
                              item.deleted == started.wasDeleted
                        else {
                            if download.identifier == operation.identifier {
                                throw NSError.fileProviderErrorForNonExistentItem(withIdentifier: NSFileProviderItemIdentifier(operation.ocId))
                            }
                            throw NSFileProviderError(.cannotSynchronize)
                        }
                        guard let listed = metadatas[download.ocId],
                              listed.account == item.account,
                              downloadMetadataIsCurrent(item, for: started),
                              !started.wasDeleted || canDownloadDeletedPackageMember(item)
                        else {
                            throw NSFileProviderError(.cannotSynchronize)
                        }
                        if started.abandonedUpload != nil {
                            // File Provider must confirm materialization before this row can block another fetch.
                            return item.metadata
                        }
                        // A retry can start with a stale row. Use the listing when that row's
                        // version and location have stayed the same during the transfer.
                        let unchangedSinceStart = item.etag == started.etag && item.hasSameRemotePath(as: started.remotePath)
                        let matchesListing = item.etag == listed.etag && item.hasSameLocation(as: listed)
                        guard unchangedSinceStart || matchesListing else {
                            throw NSFileProviderError(.cannotSynchronize)
                        }

                        var metadata = item.metadata
                        if metadata.etag != listed.etag {
                            metadata.fileProviderContentVersion = nil
                        }
                        // A locally detected file type applies to the version present when the transfer began.
                        if !metadata.directory, started.etag != listed.etag {
                            metadata.contentType = listed.contentType
                        }
                        metadata.etag = listed.etag
                        metadata.size = listed.size
                        metadata.date = listed.date
                        metadata.creationDate = listed.creationDate
                        metadata.checksums = listed.checksums
                        metadata.fileName = listed.fileName
                        metadata.fileNameView = listed.fileNameView
                        metadata.name = listed.name
                        metadata.serverUrl = listed.serverUrl
                        metadata.path = listed.path
                        metadata.status = Status.normal.rawValue
                        metadata.deleted = false
                        metadata.downloaded = true
                        metadata.uploaded = true
                        metadata.sessionError = ""
                        return metadata
                    }
                    for metadata in items {
                        // Enumeration can leave an in-flight row at an address now occupied by another item.
                        let addressAvailable = try ItemMetadataRecord
                            .filter(ItemMetadataRecord.hasLocation(serverUrl: metadata.serverUrl, fileName: metadata.fileName))
                            .filter(ItemMetadataRecord.Columns.account == metadata.account && ItemMetadataRecord.Columns.ocId != metadata.ocId)
                            .filter(ItemMetadataRecord.Columns.deleted == false && ItemMetadataRecord.Columns.isLockFileOfLocalOrigin == false)
                            .isEmpty(db)
                        guard addressAvailable else {
                            throw NSFileProviderError(.cannotSynchronize)
                        }
                        if activeDownloads[metadata.ocId]?.abandonedUpload == nil {
                            // Rebuild the row so its indexed location keys follow the listed path.
                            try ItemMetadataRecord(metadata).upsertRow(db)
                        }
                    }
                    try operation.cancellation.checkCancellation()
                    // Register before commit so reconciliation protects these rows until File Provider confirms them.
                    for download in downloads {
                        pendingMaterializations.recordDownloaded(NSFileProviderItemIdentifier(download.ocId))
                    }
                    return items[0]
                }
            } catch {
                logger.error("Could not finish directory download in database.", [.item: operation.ocId, .error: error])
                throw error
            }
            for download in downloads {
                operations[storeIdentity]?.removeValue(forKey: download.ocId)
            }
            if operations[storeIdentity]?.isEmpty == true {
                operations.removeValue(forKey: storeIdentity)
            }
            return completed
        }
    }

    /// Publish or clean up an item download while the operation still owns the item.
    ///
    /// Successful completion checks the path and version against the start of the fetch. For a
    /// guarded fetch, record the pending materialization and preserve the upload record.
    ///
    /// - Parameters:
    ///   - operation: The fetch being completed or cleaned up.
    ///   - status: The download status to save for an ordinary fetch.
    ///   - downloaded: Whether to publish the downloaded content. Pass `false` for cleanup.
    ///   - error: The error text to store for an ordinary fetch. `nil` clears it.
    ///   - contentType: A file type detected during the fetch, applied on success when present.
    /// - Returns: Current metadata for the item.
    /// - Throws: A File Provider error for stale ownership, version, or location, or a cancellation or database error.
    @discardableResult
    func finishDownload(
        _ operation: DownloadOperation,
        status: Status,
        downloaded: Bool,
        error: String? = nil,
        contentType: String? = nil
    ) throws -> SendableItemMetadata {
        let ocId = operation.ocId
        let statusValue = status.rawValue
        return try Self.downloadOperations.withLock { operations in
            guard let started = operations[storeIdentity]?[ocId],
                  started.operation.identifier == operation.identifier
            else {
                throw NSFileProviderError(.cannotSynchronize)
            }
            // Keep ownership if publishing the download fails so the caller can clean up.
            var releaseOwnership = !downloaded
            defer {
                if releaseOwnership {
                    operations[storeIdentity]?.removeValue(forKey: ocId)
                    if operations[storeIdentity]?.isEmpty == true {
                        operations.removeValue(forKey: storeIdentity)
                    }
                }
            }
            do {
                let metadata = try write(durability: .full) { db in
                    // Cleanup must be able to write even after the fetch is cancelled.
                    if downloaded {
                        try operation.cancellation.checkCancellation()
                    }
                    guard var item = try itemMetadata(ocId: ocId, in: db),
                          item.deleted == started.wasDeleted
                    else {
                        throw NSError.fileProviderErrorForNonExistentItem(withIdentifier: NSFileProviderItemIdentifier(ocId))
                    }
                    if started.wasDeleted {
                        // Only folder completion can publish a deleted package member.
                        guard !downloaded else { throw NSFileProviderError(.cannotSynchronize) }
                        return item.metadata
                    }
                    guard downloadMetadataIsCurrent(item, for: started) else {
                        throw NSFileProviderError(.cannotSynchronize)
                    }
                    // A listing can report a newer version while we download, leaving the bytes stale.
                    // A move can leave the fetch with the old parent identifier even if the ETag matches.
                    if downloaded,
                       item.etag != started.etag || !item.hasSameRemotePath(as: started.remotePath)
                    {
                        throw NSFileProviderError(.cannotSynchronize)
                    }
                    if started.abandonedUpload != nil {
                        if downloaded {
                            // A restart before the system receives the contents must leave the fetch retryable.
                            try operation.cancellation.checkCancellation()
                            pendingMaterializations.recordDownloaded(NSFileProviderItemIdentifier(ocId))
                        }
                        return item.metadata
                    }
                    item.status = statusValue
                    item.downloaded = downloaded
                    item.sessionError = error ?? ""
                    if downloaded {
                        item.uploaded = true
                        if let contentType {
                            item.contentType = contentType
                        }
                    }
                    try item.upsertRow(db)
                    if downloaded {
                        try operation.cancellation.checkCancellation()
                        pendingMaterializations.recordDownloaded(NSFileProviderItemIdentifier(ocId))
                    }
                    return item.metadata
                }
                releaseOwnership = true
                return metadata
            } catch {
                logger.error("Could not finish download in database.", [.item: ocId, .error: error])
                throw error
            }
        }
    }
}
