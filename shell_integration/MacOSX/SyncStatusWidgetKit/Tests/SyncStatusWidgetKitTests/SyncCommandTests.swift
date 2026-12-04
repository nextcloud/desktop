/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import notify
import Foundation
import SyncStatusWidgetKit
import Testing

struct SyncCommandTests {
    static let appGroupIdentifier = "TEAMID.com.example.desktopclient"
    static let deliveryTimeout = DispatchTimeInterval.seconds(5)

    /// Signals a semaphore for every delivery of one Darwin notification.
    final class Observer {
        let deliveries = DispatchSemaphore(value: 0)
        private var token: Int32 = 0

        init(name: String) {
            let deliveries = deliveries
            notify_register_dispatch(name, &token, DispatchQueue.global()) { _ in
                deliveries.signal()
            }
        }

        deinit {
            notify_cancel(token)
        }
    }

    @Test func namesArePrefixedWithTheAppGroup() {
        #expect(SyncCommand.pause.notificationName(appGroupIdentifier: Self.appGroupIdentifier) == "TEAMID.com.example.desktopclient.syncstatuswidget.pause")
        #expect(SyncCommand.resume.notificationName(appGroupIdentifier: Self.appGroupIdentifier) == "TEAMID.com.example.desktopclient.syncstatuswidget.resume")
    }

    @Test func postingReachesOnlyObserversOfThatCommand() {
        let pauseObserver = Observer(name: SyncCommand.pause.notificationName(appGroupIdentifier: Self.appGroupIdentifier))
        let resumeObserver = Observer(name: SyncCommand.resume.notificationName(appGroupIdentifier: Self.appGroupIdentifier))

        SyncCommand.pause.post(appGroupIdentifier: Self.appGroupIdentifier)

        #expect(pauseObserver.deliveries.wait(timeout: .now() + Self.deliveryTimeout) == .success)
        #expect(resumeObserver.deliveries.wait(timeout: .now()) == .timedOut)

        SyncCommand.resume.post(appGroupIdentifier: Self.appGroupIdentifier)

        #expect(resumeObserver.deliveries.wait(timeout: .now() + Self.deliveryTimeout) == .success)
        #expect(pauseObserver.deliveries.wait(timeout: .now()) == .timedOut)
    }
}
