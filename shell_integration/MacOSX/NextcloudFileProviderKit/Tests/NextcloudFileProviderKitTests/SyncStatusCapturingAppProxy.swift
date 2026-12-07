//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import NextcloudFileProviderXPC

///
/// Captures the synchronization status and failed items the extension reports, so that what it tells the app can be asserted without a real XPC connection.
///
/// Shared between the suites which care about synchronization status reporting, both those asserting what is reported and those asserting that nothing is.
///
final class SyncStatusCapturingAppProxy: NSObject, AppProtocol {
    struct ItemFailure: Equatable {
        let itemIdentifier: String
        let relativePath: String
        let fileName: String
        let reason: String
    }

    ///
    /// Every status reported so far, in the order it was reported.
    ///
    var reportedSyncStatuses: [String] = []

    ///
    /// Every failed item reported so far, in the order it was reported.
    ///
    var reportedFailures: [ItemFailure] = []

    ///
    /// The identifiers of every item reported as no longer failing, in the order they were reported.
    ///
    var resolvedItemIdentifiers: [String] = []

    ///
    /// Every report so far in the order it was made, as `status:`, `failed:` or `resolved:` followed by the status or item identifier.
    ///
    var events: [String] = []

    func reportSyncStatus(_ status: String, forDomainIdentifier _: String) {
        reportedSyncStatuses.append(status)
        events.append("status:\(status)")
    }

    func reportItemSyncFailed(_ itemIdentifier: String, relativePath: String, fileName: String, reason: String, forDomainIdentifier _: String) {
        reportedFailures.append(ItemFailure(itemIdentifier: itemIdentifier, relativePath: relativePath, fileName: fileName, reason: reason))
        events.append("failed:\(itemIdentifier)")
    }

    func reportItemSyncFailureResolved(_ itemIdentifier: String, forDomainIdentifier _: String) {
        resolvedItemIdentifiers.append(itemIdentifier)
        events.append("resolved:\(itemIdentifier)")
    }

    // The following are unused by the tests using this proxy but required for protocol conformance.
    func presentFileActions(_: String, path _: String, remoteItemPath _: String, withDomainIdentifier _: String) {}
    func presentUnifiedSharing(forItem _: String, localPath _: String, remoteItemPath _: String, forDomainIdentifier _: String) {}
    func openItemInBrowser(_: String, remoteItemPath _: String, forDomainIdentifier _: String) {}
    func copyInternalLink(forItem _: String, remoteItemPath _: String, forDomainIdentifier _: String) {}
    func reportItemExcluded(fromSync _: String, fileName _: String, reason _: String, forDomainIdentifier _: String) {}
    func reportInsufficientQuota(
        forItem _: String,
        fileName _: String,
        fileBytes _: NSNumber?,
        availableBytes _: NSNumber?,
        forDomainIdentifier _: String
    ) {}
    func reportInsufficientQuotaSummary(forDomainIdentifier _: String) {}
}
