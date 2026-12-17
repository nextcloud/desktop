//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB
import NextcloudKit

///
/// Lock state for documents named by application lock files.
///
extension FilesDatabaseManager {
    /// The item stored at exactly this raw location, deleted or not. A live row wins over a deleted one.
    func itemMetadata(rawServerUrl: String, rawFileName: String) -> SendableItemMetadata? {
        read("Could not look up an item by its raw location.", [.url: rawServerUrl, .name: rawFileName]) { db in
            try rawLocationMatch(serverUrl: rawServerUrl, fileName: rawFileName, in: db)?.metadata
        } ?? nil
    }

    private func localLockFile(_ file: SendableItemMetadata, in db: Database) throws -> ItemMetadataRecord? {
        guard let stored = try itemMetadata(ocId: file.ocId, in: db), !stored.deleted else { return nil }
        guard stored.isLockFileOfLocalOrigin,
              stored.hasSameLocation(as: file),
              stored.path.utf8.elementsEqual(file.path.utf8)
        else { throw NKError.staleRemoteRead }
        return stored
    }

    /// A local lock file holds the LOCK response until the document ID has been verified.
    func prepareLockFile(_ file: SendableItemMetadata) throws -> SendableItemMetadata {
        try write(durability: .full) { db in
            if let stored = try localLockFile(file, in: db) { return stored.metadata }
            try insertItemMetadata(file, in: db)
            return file
        }
    }

    func recordPendingLock(_ lock: NKLock, for file: SendableItemMetadata) throws -> SendableItemMetadata {
        try write(durability: .full) { db in
            guard var marker = try localLockFile(file, in: db), marker.lockOwnerType == nil else {
                throw NKError.staleRemoteRead
            }
            Self.setLockFields(lock, on: &marker)
            marker.etag = lock.etag ?? ""
            try marker.upsertRow(db)
            return marker.metadata
        }
    }

    private static func setLockFields(_ lock: NKLock?, on item: inout ItemMetadataRecord) {
        item.lockOwner = lock?.owner
        item.lockOwnerDisplayName = lock?.ownerDisplayName
        item.lockOwnerEditor = lock?.ownerEditor
        item.lockOwnerType = lock?.ownerType.rawValue
        item.lockTime = lock?.time
        item.lockTimeOut = lock?.timeOut
        item.lockToken = lock?.ownerType == .user ? nil : lock?.token
    }

    /// Clear the pending response after publishing a verified lock, or when the server explicitly reports an unlocked document (nil).
    func applyLock(from pending: SendableItemMetadata, to verified: SendableItemMetadata?, readStartedAt: Date) throws -> Bool {
        try write(durability: .full) { db in
            guard var marker = try localLockFile(pending, in: db),
                  marker.lockOwnerType != nil,
                  marker.lockOwnerType == pending.lockOwnerType,
                  marker.lockOwner == pending.lockOwner,
                  marker.lockToken == pending.lockToken,
                  marker.etag == pending.etag
            else { throw NKError.staleRemoteRead }

            func clearPendingLock() throws {
                Self.setLockFields(nil, on: &marker)
                marker.etag = ""
                try marker.upsertRow(db)
            }

            guard let verified else {
                try clearPendingLock()
                return false
            }
            guard let target = try uniqueLiveItem(at: verified, requestedServerUrl: pending.serverUrl, in: db),
                  target.account == verified.account,
                  !target.directory
            else { return false }

            let sameID = target.ocId.utf8.elementsEqual(verified.ocId.utf8)
            let hasNewerListing = target.syncTime > readStartedAt
            if hasNewerListing {
                // Only supply the missing token if a concurrent listing delivered this lock.
                let compatibleToken = target.lockToken == nil || target.lockToken == pending.lockToken
                guard sameID,
                      target.etag.utf8.elementsEqual(verified.etag.utf8),
                      target.lock,
                      target.lockOwner == pending.lockOwner,
                      target.lockOwnerType == pending.lockOwnerType,
                      target.lockTime == verified.lockTime,
                      target.lockTimeOut == verified.lockTimeOut,
                      compatibleToken
                else { return false }
            } else if !sameID {
                guard target.status == Status.normal.rawValue,
                      !hasActiveItemModification(ocId: target.ocId),
                      try itemMetadata(ocId: verified.ocId, in: db) == nil,
                      try !claimedConflictCopyOcIds(account: verified.account, in: db).contains(verified.ocId)
                else { return false }
            }

            var document = sameID ? target.metadata : verified
            document.serverUrl = target.serverUrl
            document.keepDownloaded = target.keepDownloaded
            if sameID, !hasNewerListing {
                document.lock = true
                document.lockOwner = pending.lockOwner
                document.lockOwnerDisplayName = pending.lockOwnerDisplayName
                document.lockOwnerEditor = pending.lockOwnerEditor
                document.lockOwnerType = pending.lockOwnerType
                document.lockTime = pending.lockTime
                document.lockTimeOut = pending.lockTimeOut
                if !pending.etag.isEmpty {
                    // LOCK changes the ETag without changing the file bytes.
                    document.fileProviderContentVersion = document.fileProviderContentVersion ?? document.etag
                    document.etag = pending.etag
                }
            }
            document.lockToken = pending.lockToken
            document.syncTime = Date()
            try insertItemMetadata(document, in: db)

            try clearPendingLock()
            return true
        }
    }

    /// Remove every lock property from the item at the raw location.
    ///
    /// Returns `false` when no item is stored there. Throws when the write fails.
    ///
    @discardableResult
    func clearLock(rawServerUrl: String, rawFileName: String) throws -> Bool {
        try write(durability: .full) { db in
            guard var target = try rawLocationMatch(serverUrl: rawServerUrl, fileName: rawFileName, in: db) else {
                return false
            }

            target.lock = false
            Self.setLockFields(nil, on: &target)
            // The unlock reaches the system through the working-set derivation, which only reports state newer than what it handed over.
            target.syncTime = Date()

            try target.upsertRow(db)
            return true
        }
    }

    private func rawLocationMatch(serverUrl: String, fileName: String, in db: Database) throws -> ItemMetadataRecord? {
        try ItemMetadataRecord
            .filter(ItemMetadataRecord.Columns.serverUrl == serverUrl && ItemMetadataRecord.Columns.fileName == fileName)
            .order(ItemMetadataRecord.Columns.deleted, ItemMetadataRecord.Columns.ocId)
            .fetchRecord(db, logger: logger)
    }
}
