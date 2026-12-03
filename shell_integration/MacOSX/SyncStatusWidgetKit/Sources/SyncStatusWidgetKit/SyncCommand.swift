/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import CoreFoundation

///
/// A request from a widget or control to the desktop client.
///
/// Commands are Darwin notifications. They carry no payload and need no connection, which suits
/// sandboxed extensions that only run for the duration of an intent. The client observes the same
/// names (see `SyncStatusWidgetCommandObserver` in `src/gui/macOS`).
///
public enum SyncCommand: String, Sendable, CaseIterable {
    case pause
    case resume

    /// Darwin notification name of the command, prefixed with the app group like every name the
    /// sandboxed processes of the app group share.
    public func notificationName(appGroupIdentifier: String) -> String {
        "\(appGroupIdentifier).syncstatuswidget.\(rawValue)"
    }

    /// Asks the client to perform the command.
    public func post(appGroupIdentifier: String) {
        let name = CFNotificationName(notificationName(appGroupIdentifier: appGroupIdentifier) as CFString)
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), name, nil, nil, true)
    }
}
