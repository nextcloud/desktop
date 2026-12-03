/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import WidgetKit

///
/// Whether syncing is enabled, as the desktop client last published it.
///
@available(macOS 26, *)
struct SyncEnabledValueProvider: ControlValueProvider {
    var previewValue: Bool {
        true
    }

    func currentValue() async throws -> Bool {
        !(ExtensionConfiguration.snapshotStore?.load()?.allPaused ?? false)
    }
}
