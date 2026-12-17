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

    private func hasLocalLockFile(_ file: SendableItemMetadata, in db: Database) throws -> Bool {
        guard let stored = try itemMetadata(ocId: file.ocId, in: db), !stored.deleted else { return false }
        guard stored.isLockFileOfLocalOrigin,
              stored.hasSameLocation(as: file),
              stored.path.utf8.elementsEqual(file.path.utf8)
        else { throw NKError.staleRemoteRead }
        return true
    }

    func prepareLockFile(_ file: SendableItemMetadata) throws {
        try write(durability: .full) { db in
            guard try !hasLocalLockFile(file, in: db) else { return }
            try insertItemMetadata(file, in: db)
        }
    }

    /// Publish the verified lock only while the application still has its local lock file.
    func applyLock(_ lock: NKLock, to verified: SendableItemMetadata, for lockFile: SendableItemMetadata, readStartedAt: Date) throws -> Bool {
        try write(durability: .full) { db in
            guard try hasLocalLockFile(lockFile, in: db),
                  let target = try uniqueLiveItem(at: verified, requestedServerUrl: lockFile.serverUrl, in: db),
                  target.account == verified.account,
                  !target.directory
            else { return false }

            let token = lock.ownerType == .user ? nil : lock.token
            let sameID = target.ocId.utf8.elementsEqual(verified.ocId.utf8)
            let hasNewerListing = target.syncTime > readStartedAt
            if hasNewerListing {
                // Only supply the missing token if a concurrent listing delivered this lock.
                let compatibleToken = target.lockToken == nil || target.lockToken == token
                guard sameID,
                      target.etag.utf8.elementsEqual(verified.etag.utf8),
                      target.lock,
                      target.lockOwner == lock.owner,
                      target.lockOwnerType == lock.ownerType.rawValue,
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
                document.lockOwner = lock.owner
                document.lockOwnerDisplayName = lock.ownerDisplayName
                document.lockOwnerEditor = lock.ownerEditor
                document.lockOwnerType = lock.ownerType.rawValue
                document.lockTime = lock.time
                document.lockTimeOut = lock.timeOut
                if let etag = lock.etag, !etag.isEmpty {
                    // LOCK changes the ETag without changing the file bytes.
                    document.fileProviderContentVersion = document.fileProviderContentVersion ?? document.etag
                    document.etag = etag
                }
            }
            document.lockToken = token
            document.syncTime = Date()
            try insertItemMetadata(document, in: db)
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
            target.lockOwner = nil
            target.lockOwnerDisplayName = nil
            target.lockOwnerEditor = nil
            target.lockOwnerType = nil
            target.lockTime = nil
            target.lockTimeOut = nil
            target.lockToken = nil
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
