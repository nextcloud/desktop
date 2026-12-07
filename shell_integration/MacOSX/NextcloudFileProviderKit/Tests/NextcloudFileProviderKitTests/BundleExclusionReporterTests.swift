//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
import XCTest

/// Captures `AppProtocol` calls in-memory so the reporter can be exercised without a real XPC
/// connection.
final class ExclusionCapturingAppProxy: NSObject, AppProtocol {
    struct Capture: Equatable {
        let relativePath: String
        let fileName: String
        let reason: String
        let domainIdentifier: String
    }

    var presentedFileActions: [String] = []
    var reportedSyncStatuses: [String] = []
    var captured: [Capture] = []

    func presentFileActions(
        _ fileId: String,
        path _: String,
        remoteItemPath _: String,
        withDomainIdentifier _: String
    ) {
        presentedFileActions.append(fileId)
    }

    func presentUnifiedSharing(
        forItem _: String,
        localPath _: String,
        remoteItemPath _: String,
        forDomainIdentifier _: String
    ) {}

    /// Unused by these tests but required for protocol conformance — see
    /// `FileProviderExtensionOpenInBrowserTests` for the dedicated coverage.
    func openItemInBrowser(_: String, remoteItemPath _: String, forDomainIdentifier _: String) {}

    /// Unused by these tests but required for protocol conformance — see
    /// `ItemPropertyTests` for coverage of the userInfo gate.
    func copyInternalLink(forItem _: String, remoteItemPath _: String, forDomainIdentifier _: String) {}

    func reportSyncStatus(_ status: String, forDomainIdentifier _: String) {
        reportedSyncStatuses.append(status)
    }

    func reportItemExcluded(
        fromSync relativePath: String,
        fileName: String,
        reason: String,
        forDomainIdentifier domainIdentifier: String
    ) {
        captured.append(
            Capture(
                relativePath: relativePath,
                fileName: fileName,
                reason: reason,
                domainIdentifier: domainIdentifier
            )
        )
    }

    /// Unused by these tests but required for protocol conformance — see
    /// `InsufficientQuotaReporterTests` for the dedicated coverage.
    func reportInsufficientQuota(
        forItem _: String,
        fileName _: String,
        fileBytes _: NSNumber?,
        availableBytes _: NSNumber?,
        forDomainIdentifier _: String
    ) {}

    func reportInsufficientQuotaSummary(forDomainIdentifier _: String) {}
}

final class BundleExclusionReporterTests: XCTestCase {
    func testReportSendsExpectedArgumentsToProxy() {
        let proxy = ExclusionCapturingAppProxy()

        ItemExclusionReporter.report(
            relativePath: "/Inbox/PluginKit Monitor.app",
            fileName: "PluginKit Monitor.app",
            reason: .bundleWithUnsupportedEntry("Contents/MacOS/Tool"),
            domainIdentifier: NSFileProviderDomainIdentifier("test-domain"),
            appProxy: proxy,
            log: FileProviderLogMock()
        )

        XCTAssertEqual(proxy.captured.count, 1)
        let capture = try? XCTUnwrap(proxy.captured.first)
        XCTAssertEqual(capture?.relativePath, "/Inbox/PluginKit Monitor.app")
        XCTAssertEqual(capture?.fileName, "PluginKit Monitor.app")
        XCTAssertEqual(capture?.domainIdentifier, "test-domain")
        XCTAssertEqual(capture?.reason, ItemExclusionReporter.reasonText(for: .bundleWithUnsupportedEntry("Contents/MacOS/Tool")))
    }

    func testReportWithoutProxyDropsSilently() {
        // No assertion crash, no exception, just an info-level log line.
        ItemExclusionReporter.report(
            relativePath: "/Inbox/foo.app",
            fileName: "foo.app",
            reason: .bundleWithUnsupportedEntry("Contents/MacOS/Tool"),
            domainIdentifier: NSFileProviderDomainIdentifier("test-domain"),
            appProxy: nil,
            log: FileProviderLogMock()
        )
    }

    func testReasonTextIsNonEmpty() {
        XCTAssertTrue(ItemExclusionReporter.reasonText(for: .bundleWithUnsupportedEntry("Contents/MacOS/Tool")).contains("Contents/MacOS/Tool"))
        XCTAssertTrue(ItemExclusionReporter.reasonText(for: .bundleWithCaseOnlyNames("Resources/take.wav")).contains("Resources/take.wav"))
        // A control character is written out, so the reason stays on one line.
        XCTAssertTrue(ItemExclusionReporter.reasonText(for: .bundleGainedUnsupportedEntry("Icon\r")).contains("Icon\\r"))
        XCTAssertFalse(ItemExclusionReporter.reasonText(for: .bundleGainedUnsupportedEntry("Icon\r")).contains("\r"))
        XCTAssertNotEqual(ItemExclusionReporter.reasonText(for: .bundleWithUnsupportedEntry("x")), ItemExclusionReporter.reasonText(for: .bundleGainedUnsupportedEntry("x")))
    }

    func testReportUsesExcludedDestinationReason() {
        let proxy = ExclusionCapturingAppProxy()

        ItemExclusionReporter.report(
            relativePath: "/ignored/item.blend1",
            fileName: "item.blend1",
            reason: .excludedDestination,
            domainIdentifier: NSFileProviderDomainIdentifier("test-domain"),
            appProxy: proxy,
            log: FileProviderLogMock()
        )

        XCTAssertEqual(proxy.captured.first?.reason, ItemExclusionReporter.reasonText(for: .excludedDestination))
    }
}
