//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import Foundation
import NextcloudFileProviderXPC

///
/// Tells the main app which items failed to synchronize and why, so its activity view can list them.
///
enum ItemFailureReporter {
    ///
    /// What the activity view shows for a failed item.
    ///
    struct Failure: Equatable {
        /// The item's path relative to the domain root, starting with `/`.
        let relativePath: String
        let fileName: String
        let reason: String
    }

    ///
    /// The localized explanation for `error`.
    ///
    static func reason(for error: Error) -> String {
        let error = error as NSError

        if error.domain == NSCocoaErrorDomain, error.code == CocoaError.fileWriteOutOfSpace.rawValue {
            return NSLocalizedString(
                "ItemFailure.LocalDiskFull",
                bundle: .module,
                value: "There is not enough free disk space on this Mac.",
                comment: "Activity-view explanation when an upload failed because the local disk is full."
            )
        }

        guard error.domain == NSFileProviderErrorDomain else {
            return genericReason
        }

        switch error.code {
            // macOS does not retry the item by itself, so it stays listed until "Retry all uploads" or "Sync now" succeeds.
            case NSFileProviderError.Code.insufficientQuota.rawValue:
                return NSLocalizedString(
                    "ItemFailure.InsufficientQuota",
                    bundle: .module,
                    value: "There is not enough free space on the server.",
                    comment: "Activity-view explanation when an upload failed because the account's storage quota on the server is exhausted."
                )
            case NSFileProviderError.Code.serverUnreachable.rawValue:
                return NSLocalizedString(
                    "ItemFailure.ServerUnreachable",
                    bundle: .module,
                    value: "The server could not be reached or did not respond in time.",
                    comment: "Activity-view explanation when synchronizing an item failed because the server was unreachable or timed out."
                )
            case NSFileProviderError.Code.notAuthenticated.rawValue:
                return NSLocalizedString(
                    "ItemFailure.NotAuthenticated",
                    bundle: .module,
                    value: "The server did not accept the account's credentials.",
                    comment: "Activity-view explanation when synchronizing an item failed because the server rejected the login."
                )
            case NSFileProviderError.Code.filenameCollision.rawValue:
                return NSLocalizedString(
                    "ItemFailure.FilenameCollision",
                    bundle: .module,
                    value: "An item with the same name already exists on the server.",
                    comment: "Activity-view explanation when an item could not be uploaded because of a name conflict on the server."
                )
            default:
                return genericReason
        }
    }

    private static var genericReason: String {
        NSLocalizedString(
            "ItemFailure.Generic",
            bundle: .module,
            value: "The item could not be synchronized.",
            comment: "Activity-view explanation when synchronizing an item failed for a reason without a more specific message."
        )
    }

    ///
    /// Sends `failure` to the app. A missing proxy drops the report.
    ///
    static func report(_ failure: Failure, of itemIdentifier: NSFileProviderItemIdentifier, domainIdentifier: NSFileProviderDomainIdentifier, appProxy: (any AppProtocol)?) {
        appProxy?.reportItemSyncFailed(
            itemIdentifier.rawValue,
            relativePath: failure.relativePath,
            fileName: failure.fileName,
            reason: failure.reason,
            forDomainIdentifier: domainIdentifier.rawValue
        )
    }

    ///
    /// Tells the app that the item no longer fails, so it removes the entry ``report(_:of:domainIdentifier:appProxy:)`` added.
    ///
    static func reportResolved(of itemIdentifier: NSFileProviderItemIdentifier, domainIdentifier: NSFileProviderDomainIdentifier, appProxy: (any AppProtocol)?) {
        appProxy?.reportItemSyncFailureResolved(itemIdentifier.rawValue, forDomainIdentifier: domainIdentifier.rawValue)
    }
}
