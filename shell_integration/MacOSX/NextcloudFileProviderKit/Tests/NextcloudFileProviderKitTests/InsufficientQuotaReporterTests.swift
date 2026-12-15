//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
import XCTest

/// Captures `AppProtocol` calls in-memory so the reporter can be exercised without a real XPC
/// connection. Mirrors the helper used by `BundleExclusionReporterTests`.
private final class CapturingAppProxy: NSObject, AppProtocol {
    var capturedSummaryDomains: [String] = []

    func presentFileActions(
        _: String, path _: String, remoteItemPath _: String, withDomainIdentifier _: String
    ) {}

    func presentUnifiedSharing(
        forItem _: String,
        localPath _: String,
        remoteItemPath _: String,
        forDomainIdentifier _: String
    ) {}

    func openItemInBrowser(_: String, remoteItemPath _: String, forDomainIdentifier _: String) {}

    func copyInternalLink(forItem _: String, remoteItemPath _: String, forDomainIdentifier _: String) {}

    func reportSyncStatus(_: String, forDomainIdentifier _: String) {}

    func reportItemExcluded(
        fromSync _: String,
        fileName _: String,
        reason _: String,
        forDomainIdentifier _: String
    ) {}

    func reportInsufficientQuotaSummary(forDomainIdentifier domainIdentifier: String) {
        capturedSummaryDomains.append(domainIdentifier)
    }

    func reportItemSyncFailed(_: String, relativePath _: String, fileName _: String, reason _: String, forDomainIdentifier _: String) {}
    func reportItemSyncFailureResolved(_: String, forDomainIdentifier _: String) {}
}

final class InsufficientQuotaReporterTests: XCTestCase {
    private let domainA = NSFileProviderDomainIdentifier("domain-a")
    private let domainB = NSFileProviderDomainIdentifier("domain-b")

    override func setUp() async throws {
        try await super.setUp()
        // Reset shared dedup state between tests so order doesn't matter.
        await InsufficientQuotaReporter.clearSummaryDedup(domainIdentifier: domainA)
        await InsufficientQuotaReporter.clearSummaryDedup(domainIdentifier: domainB)
    }

    /// The summary is the per-folder activity entry that carries the "Retry all uploads"
    /// button. Multiple refusals in the same domain must NOT pile up summaries.
    func testSummaryDedupesPerDomain() async {
        let proxy = CapturingAppProxy()
        for _ in 0 ..< 5 {
            await InsufficientQuotaReporter.reportSummary(
                domainIdentifier: domainA,
                appProxy: proxy,
                log: FileProviderLogMock()
            )
        }
        XCTAssertEqual(proxy.capturedSummaryDomains, ["domain-a"])
    }

    func testSummaryRearmsAfterClear() async {
        let proxy = CapturingAppProxy()
        await InsufficientQuotaReporter.reportSummary(
            domainIdentifier: domainA, appProxy: proxy, log: FileProviderLogMock()
        )
        await InsufficientQuotaReporter.reportSummary(
            domainIdentifier: domainA, appProxy: proxy, log: FileProviderLogMock()
        )
        await InsufficientQuotaReporter.clearSummaryDedup(domainIdentifier: domainA)
        await InsufficientQuotaReporter.reportSummary(
            domainIdentifier: domainA, appProxy: proxy, log: FileProviderLogMock()
        )
        XCTAssertEqual(proxy.capturedSummaryDomains, ["domain-a", "domain-a"])
    }

    func testSummaryDedupIsPerDomain() async {
        let proxy = CapturingAppProxy()
        await InsufficientQuotaReporter.reportSummary(
            domainIdentifier: domainA, appProxy: proxy, log: FileProviderLogMock()
        )
        await InsufficientQuotaReporter.reportSummary(
            domainIdentifier: domainB, appProxy: proxy, log: FileProviderLogMock()
        )
        await InsufficientQuotaReporter.reportSummary(
            domainIdentifier: domainA, appProxy: proxy, log: FileProviderLogMock()
        )
        XCTAssertEqual(proxy.capturedSummaryDomains, ["domain-a", "domain-b"])
    }

    func testSummaryWithoutProxyDropsSilently() async {
        await InsufficientQuotaReporter.reportSummary(
            domainIdentifier: domainA, appProxy: nil, log: FileProviderLogMock()
        )
    }
}
