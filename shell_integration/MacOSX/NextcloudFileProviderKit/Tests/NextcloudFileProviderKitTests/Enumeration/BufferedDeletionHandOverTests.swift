//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import os
import Testing
import TestInterface

///
/// Coverage for the deletions of a buffered change batch, which are checked against the stored rows when the batch is handed over.
///
struct BufferedDeletionHandOverTests {
    /// An account of its own, so no other test has cached its capabilities and the conversion of the batch fetches them.
    let account = Account(user: UUID().uuidString, id: "user", serverUrl: "https://mock.nc.com", password: "password")

    @Test func aDeletionWhoseItemIsLiveAgainAtTheHandOverIsLeftOut() async throws {
        let manager = DatabaseTestSuites.makeManager(account: account)
        var back = DatabaseTestSuites.makeFile(ocId: "back", fileName: "back.txt", account: account)
        back.deleted = true
        var gone = DatabaseTestSuites.makeFile(ocId: "gone", fileName: "gone.txt", account: account)
        gone.deleted = true
        for row in [back, gone] {
            try manager.insertForTesting(row)
        }

        let anchor = Enumerator.syncAnchor(at: Date().addingTimeInterval(-300), storeIdentity: manager.storeIdentity)
        let anchorKey = try #require(String(data: anchor.rawValue, encoding: .utf8))
        let remoteInterface = MockRemoteInterface(account: account, rootItem: MockRemoteItem.rootItem(account: account))
        let listed = OSAllocatedUnfairLock(initialState: false)
        // A listing writes the item back alive and hands it over while the batch is converted.
        remoteInterface.capabilitiesHandler = { [back] _, _ in
            listed.withLock { listed in
                guard !listed else {
                    return
                }

                listed = true
                var alive = back
                alive.deleted = false
                manager.addItemMetadata(alive)
                manager.markReported([alive])
            }
        }

        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: manager,
            log: FileProviderLogMock()
        )
        enumerator.changeBuffer.prime(key: anchorKey, finalAnchorRawValue: anchor.rawValue, updated: [], deleted: [back, gone])

        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges(from: anchor)

        #expect(listed.withLock { $0 }, "The listing must land while the batch is converted.")
        #expect(observer.deletedItemIdentifiers.map(\.rawValue) == ["gone"])
        #expect(manager.itemMetadata(ocId: "back")?.deleted == false)
    }
}
