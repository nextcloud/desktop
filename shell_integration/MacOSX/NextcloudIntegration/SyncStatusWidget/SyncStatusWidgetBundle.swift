/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import SwiftUI
import WidgetKit

@main
struct SyncStatusWidgetBundle: WidgetBundle {
    var body: some Widget {
        SyncStatusWidget()

        if #available(macOS 26, *) {
            SyncControl()
        }
    }
}
