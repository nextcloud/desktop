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

    /// Associate a verified lock with its server ID without overwriting a conflicting local change.
    @discardableResult
    func applyLock(_ lock: NKLock, to verified: SendableItemMetadata, readStartedAt: Date = Date()) throws -> Bool {
        try write(durability: .full) { db in
            guard var target = try uniqueLiveItem(at: verified, in: db),
                  target.account == verified.account,
                  !target.directory
            else { return false }

            let token = lock.ownerType == .user ? nil : lock.token
            let sameID = target.ocId.utf8.elementsEqual(verified.ocId.utf8)
            if target.syncTime > readStartedAt {
                // A listing can publish this lock before verification finishes. Only fill in the missing token.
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

                try target.updateChanges(db) {
                    $0.lockToken = token
                    $0.syncTime = Date()
                }
                return true
            }

            if !sameID {
                // A lock lookup cannot move an existing item or displace an unfinished transfer.
                guard target.status == Status.normal.rawValue,
                      !hasActiveItemModification(ocId: target.ocId),
                      try itemMetadata(ocId: verified.ocId, in: db) == nil,
                      try !claimedConflictCopyOcIds(account: verified.account, in: db).contains(verified.ocId)
                else { return false }

                var replacement = verified
                replacement.keepDownloaded = target.keepDownloaded
                replacement.lockToken = token
                try insertItemMetadata(replacement, in: db)
                return true
            }

            target.lock = true
            target.lockOwner = lock.owner
            target.lockOwnerDisplayName = lock.ownerDisplayName
            target.lockOwnerEditor = lock.ownerEditor
            target.lockOwnerType = lock.ownerType.rawValue
            target.lockTime = lock.time
            target.lockTimeOut = lock.timeOut

            if let etag = lock.etag {
                // LOCK changes server metadata, not file bytes. Keep the content version File Provider already knows while adopting the lock response's etag.
                if target.fileProviderContentVersion == nil {
                    target.fileProviderContentVersion = target.etag
                }

                target.etag = etag
            }

            target.lockToken = token
            // Ensure token-dependent capabilities are published even if the etag is unchanged.
            target.syncTime = Date()

            try target.upsertRow(db)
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
