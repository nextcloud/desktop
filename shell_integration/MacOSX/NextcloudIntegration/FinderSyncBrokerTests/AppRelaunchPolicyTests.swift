/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

@testable import FinderSyncBroker
import XCTest

final class AppRelaunchPolicyTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 0)

    private func makePolicy() -> AppRelaunchPolicy {
        AppRelaunchPolicy(attemptDelays: [5, 15, 30], maxRelaunchesPerWindow: 2, window: 600)
    }

    func testDelaysFollowTheLadderAndEndWithTheBudget() {
        let policy = makePolicy()

        XCTAssertEqual(policy.delay(beforeAttempt: 0), 5)
        XCTAssertEqual(policy.delay(beforeAttempt: 1), 15)
        XCTAssertEqual(policy.delay(beforeAttempt: 2), 30)
        XCTAssertNil(policy.delay(beforeAttempt: 3))
        XCTAssertNil(policy.delay(beforeAttempt: -1))
    }

    func testFirstAttemptIsDeferredWhileCacheDeleteBlocksLaunching() throws {
        let firstDelay = try XCTUnwrap(AppRelaunchPolicy.standard.delay(beforeAttempt: 0))
        XCTAssertGreaterThan(firstDelay, 0)
    }

    func testAllowsRelaunchesUpToTheLimitWithinTheWindow() {
        var policy = makePolicy()

        XCTAssertTrue(policy.allowsRelaunch(at: start))
        policy.recordRelaunch(at: start)

        XCTAssertTrue(policy.allowsRelaunch(at: start.addingTimeInterval(60)))
        policy.recordRelaunch(at: start.addingTimeInterval(60))

        XCTAssertFalse(policy.allowsRelaunch(at: start.addingTimeInterval(120)))
    }

    func testRelaunchesOutsideTheWindowNoLongerCount() {
        var policy = makePolicy()
        policy.recordRelaunch(at: start)
        policy.recordRelaunch(at: start.addingTimeInterval(60))

        XCTAssertFalse(policy.allowsRelaunch(at: start.addingTimeInterval(599)))
        XCTAssertTrue(policy.allowsRelaunch(at: start.addingTimeInterval(600)))
        XCTAssertEqual(policy.recentRelaunches, [start.addingTimeInterval(60)])
    }

    func testZeroLimitNeverRelaunches() {
        var policy = AppRelaunchPolicy(attemptDelays: [5], maxRelaunchesPerWindow: 0, window: 600)

        XCTAssertFalse(policy.allowsRelaunch(at: start))
    }
}
