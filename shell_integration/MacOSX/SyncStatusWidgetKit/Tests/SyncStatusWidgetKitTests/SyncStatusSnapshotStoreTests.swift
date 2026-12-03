/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import Foundation
import SyncStatusWidgetKit
import Testing

struct SyncStatusSnapshotStoreTests {
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    @Test func loadsTheSnapshotFile() throws {
        let fileURL = directory.appendingPathComponent(SyncStatusSnapshotStore.fileName)
        try Data(SyncStatusSnapshotTests.clientJSON.utf8).write(to: fileURL)

        let snapshot = try #require(SyncStatusSnapshotStore(fileURL: fileURL).load())
        #expect(snapshot.accounts.map(\.displayName) == ["alice@cloud.example.com", "bob@cloud.example.com"])
    }

    @Test func returnsNothingWithoutAFile() {
        let fileURL = directory.appendingPathComponent(SyncStatusSnapshotStore.fileName)
        #expect(SyncStatusSnapshotStore(fileURL: fileURL).load() == nil)
    }

    @Test func returnsNothingForAnUnreadableFile() throws {
        let fileURL = directory.appendingPathComponent(SyncStatusSnapshotStore.fileName)
        try Data("not json".utf8).write(to: fileURL)

        #expect(SyncStatusSnapshotStore(fileURL: fileURL).load() == nil)
    }

    @Test func locatesTheFileInTheAppGroupContainer() throws {
        let store = try #require(SyncStatusSnapshotStore(appGroupIdentifier: "TEAMID.com.example.desktopclient"))
        #expect(store.fileURL.lastPathComponent == SyncStatusSnapshotStore.fileName)
        #expect(store.fileURL.deletingLastPathComponent().lastPathComponent == "TEAMID.com.example.desktopclient")
    }
}
