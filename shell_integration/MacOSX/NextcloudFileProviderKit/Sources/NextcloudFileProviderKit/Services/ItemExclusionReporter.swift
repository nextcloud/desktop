//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import Foundation
import NextcloudFileProviderXPC

///
/// Reports an item that the extension refused to synchronize to the main app over the existing
/// XPC channel.
///
/// The main app surfaces the report in the systray's activity view — the same surface used by the
/// classic sync engine for excluded items. See `AppProtocol.reportItemExcludedFromSync(...)` for
/// the wire-level contract.
///
enum ItemExclusionReporter {
    enum Reason {
        /// A new bundle holds the entry at this path inside it, which cannot be synchronized.
        case bundleWithUnsupportedEntry(String)
        /// A synchronized bundle gained the entry at this path inside it, which cannot be synchronized.
        case bundleGainedUnsupportedEntry(String)
        /// The server copy of a bundle holds the entry at this path inside it and another one whose name differs only in case.
        case bundleWithCaseOnlyNames(String)
        case excludedDestination
        case remoteDeletionFailed

        var localizedText: String {
            switch self {
                case let .bundleWithUnsupportedEntry(path):
                    String(format: NSLocalizedString(
                        "BundleExclusion.UnsupportedEntryReason",
                        bundle: .module,
                        value: "This macOS bundle cannot be synchronized because of “%@”: symbolic links, executable files and names the server does not accept, such as the hidden “Icon” file of a custom Finder icon, are not supported. It remains on this Mac only.",
                        comment: "Activity-view and notification explanation when a new macOS bundle is refused. %@ is the path of the refused entry inside the bundle, for example “Contents/MacOS/Tool” or “Icon”."
                    ), ItemExclusionReporter.displayed(path))
                case let .bundleGainedUnsupportedEntry(path):
                    String(format: NSLocalizedString(
                        "BundleExclusion.GainedUnsupportedEntryReason",
                        bundle: .module,
                        value: "This macOS bundle is no longer synchronized because of “%@”: symbolic links, executable files and names the server does not accept, such as the hidden “Icon” file of a custom Finder icon, are not supported. The server keeps its last synchronized version.",
                        comment: "Activity-view and notification explanation when a synchronized macOS bundle stops being synchronized. %@ is the path of the refused entry inside the bundle, for example “Contents/MacOS/Tool” or “Icon”."
                    ), ItemExclusionReporter.displayed(path))
                case let .bundleWithCaseOnlyNames(path):
                    String(format: NSLocalizedString(
                        "BundleExclusion.CaseOnlyNamesReason",
                        bundle: .module,
                        value: "This macOS bundle is not synchronized because the server holds names in it which differ only in case, such as “%@”, and this Mac cannot keep them apart. Rename one of them on the server.",
                        comment: "Activity-view and notification explanation when the server copy of a macOS bundle holds names which differ only in case. %@ is the path of one of those entries inside the bundle, for example “Resources/take.wav”."
                    ), ItemExclusionReporter.displayed(path))
                case .excludedDestination:
                    NSLocalizedString(
                        "ExcludedDestination.Reason",
                        bundle: .module,
                        value: "This item was moved into a destination excluded from synchronization — it remains on this Mac only.",
                        comment: "Activity-view explanation when an item is moved into a folder excluded from synchronization."
                    )
                case .remoteDeletionFailed:
                    NSLocalizedString(
                        "ExcludedDestination.RemoteDeletionFailedReason",
                        bundle: .module,
                        value: "This item was moved into a destination excluded from synchronization, but its remote copy could not be removed.",
                        comment: "Activity-view explanation when the remote copy of an item moved into an excluded folder could not be removed."
                    )
            }
        }
    }

    ///
    /// A path with its control characters written out, as `\r` in the `Icon\r` file of a custom Finder icon, so that it shows on one line.
    ///
    private static func displayed(_ path: String) -> String {
        path.unicodeScalars.map { scalar in
            switch scalar.value {
                case 0x0D: "\\r"
                case 0 ..< 0x20, 0x7F: String(format: "\\u{%02X}", scalar.value)
                default: String(scalar)
            }
        }.joined()
    }

    ///
    /// Localized human-readable reason shown to the user in the activity view.
    ///
    static func reasonText(for reason: Reason) -> String {
        reason.localizedText
    }

    ///
    /// Send a one-shot report to the main app over XPC. Best-effort: errors are logged at `info`
    /// and never thrown.
    ///
    /// - Parameters:
    ///   - relativePath: The item's path relative to the file provider domain root.
    ///   - fileName: The display name of the item, e.g. `PluginKit Monitor.app`.
    ///   - reason: The localized explanation shown in the activity view.
    ///   - domainIdentifier: The file provider domain identifier for the affected account.
    ///   - appProxy: The cached `id<AppProtocol>` proxy held by the running `FileProviderExtension`. May be `nil` (e.g. main app not running) — in which case the report is dropped silently.
    ///   - log: The logger used for diagnostic output.
    ///
    static func report(
        relativePath: String,
        fileName: String,
        reason: Reason,
        domainIdentifier: NSFileProviderDomainIdentifier,
        appProxy: (any AppProtocol)?,
        log: any FileProviderLogging
    ) {
        let logger = FileProviderLogger(category: "ItemExclusionReporter", log: log)

        guard let appProxy else {
            logger.info("No XPC proxy to the main app — exclusion report dropped.", [.name: fileName])
            return
        }

        logger.info("Reporting item exclusion to main app via XPC.", [.name: fileName])

        appProxy.reportItemExcluded(
            fromSync: relativePath,
            fileName: fileName,
            reason: reasonText(for: reason),
            forDomainIdentifier: domainIdentifier.rawValue
        )
    }
}
