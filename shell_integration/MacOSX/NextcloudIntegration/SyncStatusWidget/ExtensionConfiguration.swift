/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import Foundation
import SyncStatusWidgetKit

///
/// Branding values the build writes into the extension's Info.plist.
///
enum ExtensionConfiguration {
    /// The app group shared with the desktop client.
    static var appGroupIdentifier: String? {
        Bundle.main.object(forInfoDictionaryKey: "NCApplicationGroupIdentifier") as? String
    }

    /// The branded name of the desktop client.
    static var applicationName: String {
        Bundle.main.object(forInfoDictionaryKey: "NCApplicationName") as? String ?? ""
    }

    /// Where the desktop client publishes its sync status.
    static var snapshotStore: SyncStatusSnapshotStore? {
        appGroupIdentifier.flatMap(SyncStatusSnapshotStore.init(appGroupIdentifier:))
    }
}
