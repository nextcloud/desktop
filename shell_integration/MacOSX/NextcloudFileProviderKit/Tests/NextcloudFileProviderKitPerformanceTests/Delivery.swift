//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import TestInterface

///
/// What a pass delivered to the system.
///
struct Delivery {
    let reported: Int
    let batches: Int

    init(_ observer: MockChangeObserver) {
        reported = observer.changedItems.count + observer.deletedItemIdentifiers.count
        batches = observer.finishes.count
    }

    init(_ observer: MockEnumerationObserver) {
        reported = observer.items.count
        batches = observer.observedPages.count
    }

    init(reported: Int, batches: Int) {
        self.reported = reported
        self.batches = batches
    }
}
