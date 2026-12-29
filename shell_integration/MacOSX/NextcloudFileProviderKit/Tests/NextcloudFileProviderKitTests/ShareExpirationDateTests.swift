//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import NextcloudFileProviderKit
import XCTest

final class ShareExpirationDateTests: XCTestCase {
    func testExpirationUsesLocalCalendarYear() throws {
        let calendar = Calendar(identifier: .gregorian)
        let december = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 23)))
        let january = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 1, day: 1)))

        XCTAssertEqual(ShareExpirationDate.string(from: december), "2026-12-28 23:00:00")
        XCTAssertEqual(ShareExpirationDate.string(from: january), "2027-01-01 00:00:00")
    }
}
