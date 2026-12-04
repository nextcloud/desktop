/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import WidgetKit

/// Reloads the widgets and controls of the extensions embedded in the client's bundle.
@_cdecl("ncReloadSyncStatusWidgets")
public func reloadSyncStatusWidgets() {
    WidgetCenter.shared.reloadAllTimelines()

    // Controls came with the macOS 26 SDK, whose Swift compiler is 6.2.
    #if compiler(>=6.2)
        if #available(macOS 26, *) {
            ControlCenter.shared.reloadAllControls()
        }
    #endif
}
