/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import Foundation

///
/// Decides when the broker relaunches the app after macOS terminated it.
///
/// A plain value with no clock and no AppKit, so it can be tested on its own. Two bounds keep it
/// from fighting the system or an app that keeps crashing:
///
/// - Each termination gets a fixed ladder of delayed launch attempts. The first attempt is not
///   immediate because CacheDelete forbids launching the app while it purges the app's caches.
/// - Successful relaunches are counted in a sliding window. An app that keeps dying shortly after
///   being relaunched is left alone rather than restarted in a loop.
///
struct AppRelaunchPolicy {
    /// Delay before each launch attempt after one termination. Its length is the attempt budget.
    let attemptDelays: [TimeInterval]

    /// Most relaunches allowed within `window`.
    let maxRelaunchesPerWindow: Int

    let window: TimeInterval

    private(set) var recentRelaunches: [Date] = []

    static let standard = AppRelaunchPolicy(attemptDelays: [5, 15, 30, 60, 120],
                                            maxRelaunchesPerWindow: 1,
                                            window: 10 * 60)

    /// The delay before zero-based launch attempt `attempt`, or nil once the budget is spent.
    func delay(beforeAttempt attempt: Int) -> TimeInterval? {
        attemptDelays.indices.contains(attempt) ? attemptDelays[attempt] : nil
    }

    /// Whether another relaunch is allowed at `now`, given the relaunches recorded so far.
    mutating func allowsRelaunch(at now: Date) -> Bool {
        forgetRelaunches(olderThanWindowAt: now)
        return recentRelaunches.count < maxRelaunchesPerWindow
    }

    mutating func recordRelaunch(at now: Date) {
        forgetRelaunches(olderThanWindowAt: now)
        recentRelaunches.append(now)
    }

    private mutating func forgetRelaunches(olderThanWindowAt now: Date) {
        recentRelaunches.removeAll { now.timeIntervalSince($0) >= window }
    }
}
