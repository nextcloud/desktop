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

    var isCancelledError: Bool {
        errorCode == NSURLErrorCancelled
    }

    var isChunkingCancellationError: Bool {
        // NextcloudKit uses -5 in the Cocoa domain for cancelled preparation and in the chunkedFile domain for empty chunks.
        errorCode == -5 && (error as NSError).domain == NSCocoaErrorDomain
    }

    var isCouldntConnectError: Bool {
        switch errorCode {
            case NSURLErrorTimedOut, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet:
                true
            case NSURLErrorUserCancelledAuthentication, NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted:
                true
            case -9999, 200, 500, 502, 503, 504:
                true
            default:
                false
        }
    }

    /// A refusal the server lifts on its own: a lock held by another request, or rate limiting.
    var isTransientRefusalError: Bool {
        isLockedError || errorCode == 429
    }

    /// The error for a request which failed with a refusal that ends by itself.
    ///
    /// It lies outside the file provider errors for which the system holds a creation, modification, deletion or download back until it is told otherwise, so the system retries each of these requests.
    var transientRefusalFileProviderError: Error {
        NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError, userInfo: [
            NSLocalizedDescriptionKey: "The server refused the request for now. It is retried later."
        ])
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

    var isInternalServerError: Bool {
        errorCode == 500
    }

    var isPreconditionFailedError: Bool {
        errorCode == 412
    }

    var isAmbiguousCreateResponse: Bool {
        switch errorCode {
            case NKError.errorChunkMoveFile.errorCode:
                // NextcloudKit could not read back the file after the MOVE succeeded.
                true
            case NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorCancelled, 408, 500, 502, 503, 504, 520, 524:
                true
            default:
                false
        }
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
        if isTransientRefusalError {
            return transientRefusalFileProviderError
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
        if isTransientRefusalError {
            return transientRefusalFileProviderError
        }
        return await fileProviderError?.handlingCollisionAgainstItemInRemotePath(
            problemRemotePath,
            dbManager: dbManager,
            remoteInterface: remoteInterface,
            log: log
        )
    }
}
