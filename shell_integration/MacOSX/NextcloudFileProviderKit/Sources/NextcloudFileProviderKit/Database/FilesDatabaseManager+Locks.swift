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
    func prepareLockFile(_ file: SendableItemMetadata) throws -> NKLock? {
        try write(durability: .full) { db in
            guard let stored = try localLockFile(file, in: db) else {
                try insertItemMetadata(file, in: db)
                return nil
            }
            guard let type = stored.lockOwnerType else { return nil }
            guard let ownerType = NKLockType(rawValue: type), let owner = stored.lockOwner else {
                throw NKError.invalidResponseError
            }
            return NKLock(
                owner: owner,
                ownerEditor: stored.lockOwnerEditor ?? "",
                ownerType: ownerType,
                ownerDisplayName: stored.lockOwnerDisplayName ?? "",
                time: stored.lockTime,
                timeOut: stored.lockTimeOut,
                token: stored.lockToken,
                etag: stored.etag.isEmpty ? nil : stored.etag
            )
        }
    }

    func recordPendingLock(_ lock: NKLock, for file: SendableItemMetadata) throws {
        try write(durability: .full) { db in
            guard var marker = try localLockFile(file, in: db), marker.lockOwnerType == nil else {
                throw NKError.staleRemoteRead
            }
            Self.setLockFields(lock, on: &marker)
            marker.etag = lock.etag ?? ""
            try marker.upsertRow(db)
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

    /// Publish the verified lock and clear the pending response in one transaction.
    @discardableResult
    func applyLock(
        _ lock: NKLock,
        to verified: SendableItemMetadata,
        readStartedAt: Date = Date(),
        from lockFile: SendableItemMetadata? = nil
    ) throws -> Bool {
        try write(durability: .full) { db in
            guard var target = try uniqueLiveItem(at: verified, in: db),
                  target.account == verified.account,
                  !target.directory
            else { return false }

            let sameID = target.ocId.utf8.elementsEqual(verified.ocId.utf8)
            let token = lock.ownerType == .user ? nil : lock.token
            if target.syncTime > readStartedAt {
                // A concurrent listing may already have delivered this lock. Only supply the token.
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
            } else if sameID {
                target.lock = true
                Self.setLockFields(lock, on: &target)
                if let etag = lock.etag {
                    // LOCK changes the ETag without changing the file bytes.
                    target.fileProviderContentVersion = target.fileProviderContentVersion ?? target.etag
                    target.etag = etag
                }
                target.syncTime = Date()
                try target.upsertRow(db)
            } else {
                guard target.status == Status.normal.rawValue,
                      !hasActiveItemModification(ocId: target.ocId),
                      try itemMetadata(ocId: verified.ocId, in: db) == nil,
                      try !claimedConflictCopyOcIds(account: verified.account, in: db).contains(verified.ocId)
                else { return false }
                var replacement = verified
                replacement.keepDownloaded = target.keepDownloaded
                replacement.lockToken = token
                try insertItemMetadata(replacement, in: db)
            }

            if let lockFile {
                guard var marker = try localLockFile(lockFile, in: db),
                      marker.lockOwner == lock.owner,
                      marker.lockOwnerType == lock.ownerType.rawValue,
                      marker.etag == (lock.etag ?? ""),
                      marker.lockToken == token
                else { throw NKError.staleRemoteRead }
                Self.setLockFields(nil, on: &marker)
                marker.etag = ""
                try marker.upsertRow(db)
            }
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
