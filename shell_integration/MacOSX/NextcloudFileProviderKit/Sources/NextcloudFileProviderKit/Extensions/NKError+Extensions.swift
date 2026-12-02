//  SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

extension NKError {
    static var noChangesErrorCode: Int {
        -200
    }

    /// The metadata database could not be read, so the operation must not proceed on a guess. Unlisted below, so it maps to `cannotSynchronize`.
    static let metadataDatabaseUnreadable = NKError(errorCode: -2000, errorDescription: "The metadata database could not be read.")

    /// A read of a parked folder's holding path, which exists only in the database, and unlisted below, so it maps to `cannotSynchronize`.
    static let parkedFolderPath = NKError(errorCode: -2001, errorDescription: "The path belongs to a parked folder.")

    /// Local persistence failed. Maps to `cannotSynchronize`, not a server or quota error.
    static let metadataDatabaseWriteFailed = NKError(errorCode: NSFileProviderError.cannotSynchronize.rawValue, errorDescription: "The metadata database could not be updated.")

    /// A newer local write made the remote snapshot unsafe to apply. Maps to `cannotSynchronize` so the caller can retry.
    static let staleRemoteRead = NKError(errorCode: NSFileProviderError.cannotSynchronize.rawValue, errorDescription: "The item changed while its remote metadata was being read.")

    static let davAccountChanged = NKError(
        errorCode: NSFileProviderError.cannotSynchronize.rawValue,
        errorDescription: "The database no longer belongs to the WebDAV account used for this request."
    )

    var isCancelledError: Bool {
        errorCode == NSURLErrorCancelled
    }

    var isChunkingCancellationError: Bool {
        // NextcloudKit uses -5 in the Cocoa domain for cancelled preparation and in the chunkedFile domain for empty chunks.
        errorCode == -5 && (error as NSError).domain == NSCocoaErrorDomain
    }

    var isCouldntConnectError: Bool {
        errorCode == -9999 || errorCode == -1001 || errorCode == -1004 || errorCode == -1005
            || errorCode == -1009 || errorCode == -1012 || errorCode == -1200 || errorCode == -1202
            || errorCode == 500 || errorCode == 503 || errorCode == 200
    }

    var isUnauthenticatedError: Bool {
        errorCode == -1013
    }

    var isGoingOverQuotaError: Bool {
        errorCode == 507
    }

    var isNotFoundError: Bool {
        errorCode == 404
    }

    var isPreconditionFailedError: Bool {
        errorCode == 412
    }

    var isLockedError: Bool {
        errorCode == 423
    }

    var isNoChangesError: Bool {
        errorCode == NKError.noChangesErrorCode
    }

    var isUnauthorizedError: Bool {
        errorCode == 401
    }

    var matchesCollisionError: Bool {
        errorCode == 405
    }

    ///
    /// Derive an `NSFileProviderError` based on ``errorCode``.
    ///
    var fileProviderError: NSFileProviderError? {
        if self == .success {
            nil
        } else if isNotFoundError {
            NSFileProviderError(.noSuchItem)
        } else if isCouldntConnectError {
            NSFileProviderError(.serverUnreachable)
        } else if isUnauthenticatedError || isUnauthorizedError {
            NSFileProviderError(.notAuthenticated)
        } else if isGoingOverQuotaError {
            NSFileProviderError(.insufficientQuota)
        } else if matchesCollisionError {
            NSFileProviderError(.filenameCollision)
        } else {
            NSFileProviderError(.cannotSynchronize)
        }
    }

    func fileProviderError(
        handlingNoSuchItemErrorUsingItemIdentifier identifier: NSFileProviderItemIdentifier
    ) -> Error? {
        if isCancelledError {
            return CocoaError(.userCancelled)
        }
        guard fileProviderError?.code == .noSuchItem else {
            return fileProviderError as Error?
        }
        return NSError.fileProviderErrorForNonExistentItem(withIdentifier: identifier)
    }

    func fileProviderError(
        handlingCollisionAgainstItemInRemotePath problemRemotePath: String,
        dbManager: FilesDatabaseManager,
        remoteInterface: RemoteInterface,
        log: any FileProviderLogging
    ) async -> Error? {
        if isCancelledError {
            return CocoaError(.userCancelled)
        }
        guard fileProviderError?.code == .filenameCollision else {
            return fileProviderError as Error?
        }
        guard let collidingItemMetadata = dbManager.itemMetadata(locatedAtRemoteUrl: problemRemotePath),
              let collidingItem = try? await [collidingItemMetadata].toFileProviderItems(
                  account: dbManager.account,
                  remoteInterface: remoteInterface,
                  dbManager: dbManager,
                  log: log
              ).first
        else {
            return NSFileProviderError(.filenameCollision)
        }
        return NSError.fileProviderErrorForCollision(with: collidingItem)
    }
}
