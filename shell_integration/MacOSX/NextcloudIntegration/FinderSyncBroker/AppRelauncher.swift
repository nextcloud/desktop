/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import AppKit
import os

///
/// Relaunches the app after macOS terminated it, paced by `AppRelaunchPolicy`.
///
/// Each termination starts a new episode. The app reconnecting, or a later termination, starts
/// another one, and attempts that belong to an older episode do nothing; that is how a pending
/// relaunch is cancelled.
///
/// `@unchecked Sendable`: all mutable state is confined to `queue`.
///
final class AppRelauncher: @unchecked Sendable {
    private let appURL: URL
    private let log: Logger
    private let queue = DispatchQueue(label: "FinderSyncBroker.AppRelauncher")

    private var policy: AppRelaunchPolicy
    private var episode: UInt64 = 0

    init(appURL: URL, log: Logger, policy: AppRelaunchPolicy = .standard) {
        self.appURL = appURL
        self.log = log
        self.policy = policy
    }

    /// The app's connection dropped while it had asked to be relaunched.
    func appTerminatedUnexpectedly() {
        queue.async { [self] in
            episode += 1

            guard policy.allowsRelaunch(at: Date()) else {
                log.error("""
                    App terminated unexpectedly, but at most \
                    \(self.policy.maxRelaunchesPerWindow, privacy: .public) relaunch(es) are allowed per \
                    \(Int(self.policy.window), privacy: .public) s and that is used up; not relaunching it again
                    """)
                return
            }

            scheduleAttempt(0, in: episode)
        }
    }

    /// The app is running and connected, so any pending relaunch is no longer needed.
    func appConnected() {
        queue.async { [self] in
            episode += 1
        }
    }

    private func scheduleAttempt(_ attempt: Int, in scheduledEpisode: UInt64) {
        guard let delay = policy.delay(beforeAttempt: attempt) else {
            log.error("Could not relaunch the app after \(attempt, privacy: .public) attempts; giving up")
            return
        }

        queue.asyncAfter(deadline: .now() + delay) { [self] in
            guard scheduledEpisode == episode else {
                return
            }
            launch(attempt: attempt, in: scheduledEpisode)
        }
    }

    private func launch(attempt: Int, in scheduledEpisode: UInt64) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false

        log.info("Relaunching the app after an unexpected termination, attempt \(attempt + 1, privacy: .public)")

        NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { [self] _, error in
            queue.async { [self] in
                guard scheduledEpisode == episode else {
                    return
                }

                if let error {
                    log.error("Relaunch attempt \(attempt + 1, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                    scheduleAttempt(attempt + 1, in: scheduledEpisode)
                    return
                }

                policy.recordRelaunch(at: Date())
                episode += 1
            }
        }
    }
}
