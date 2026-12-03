/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import Foundation
@testable import SyncStatusWidgetKit
import Testing

struct SyncStatusSnapshotTests {
    /// The format the desktop client writes, see `SyncStatusWidgetPublisher::snapshot()`.
    static let clientJSON = """
    {
        "version": 1,
        "clientRunning": true,
        "canPause": true,
        "allPaused": false,
        "accounts": [
            {
                "id": "0",
                "displayName": "alice@cloud.example.com",
                "state": "upToDate",
                "pendingFiles": 0,
                "lastSyncTime": "2026-12-03T10:15:00Z"
            },
            {
                "id": "1",
                "displayName": "bob@cloud.example.com",
                "state": "syncing",
                "pendingFiles": 12
            }
        ]
    }
    """

    static func account(_ state: SyncState, pendingFiles: Int = 0, lastSyncTime: Date? = nil) -> AccountSyncStatus {
        AccountSyncStatus(id: UUID().uuidString, displayName: "alice@cloud.example.com", state: state, pendingFiles: pendingFiles, lastSyncTime: lastSyncTime)
    }

    static func snapshot(_ accounts: [AccountSyncStatus], clientRunning: Bool = true, canPause: Bool = true) -> SyncStatusSnapshot {
        SyncStatusSnapshot(clientRunning: clientRunning, canPause: canPause, allPaused: false, accounts: accounts)
    }

    @Test func decodesTheClientFormat() throws {
        let snapshot = try #require(SyncStatusSnapshot.decode(from: Data(Self.clientJSON.utf8)))

        #expect(snapshot.clientRunning)
        #expect(snapshot.canPause)
        #expect(!snapshot.allPaused)
        #expect(snapshot.accounts.count == 2)
        #expect(snapshot.accounts[0] == AccountSyncStatus(
            id: "0",
            displayName: "alice@cloud.example.com",
            state: .upToDate,
            lastSyncTime: try Date("2026-12-03T10:15:00Z", strategy: .iso8601)
        ))
        #expect(snapshot.accounts[1].state == .syncing)
        #expect(snapshot.accounts[1].pendingFiles == 12)
        #expect(snapshot.accounts[1].lastSyncTime == nil)
    }

    @Test func rejectsOtherVersions() {
        let json = Self.clientJSON.replacingOccurrences(of: "\"version\": 1", with: "\"version\": 2")
        #expect(SyncStatusSnapshot.decode(from: Data(json.utf8)) == nil)
    }

    @Test func rejectsUnknownStates() {
        let json = Self.clientJSON.replacingOccurrences(of: "\"syncing\"", with: "\"hibernating\"")
        #expect(SyncStatusSnapshot.decode(from: Data(json.utf8)) == nil)
    }

    @Test func rejectsMalformedData() {
        #expect(SyncStatusSnapshot.decode(from: Data()) == nil)
        #expect(SyncStatusSnapshot.decode(from: Data("{\"version\": 1}".utf8)) == nil)
    }

    @Test func overallStateIsTheMostPressingOne() {
        #expect(Self.snapshot([]).overallState == .upToDate)
        #expect(Self.snapshot([Self.account(.upToDate), Self.account(.paused)]).overallState == .paused)
        #expect(Self.snapshot([Self.account(.paused), Self.account(.syncing)]).overallState == .syncing)
        #expect(Self.snapshot([Self.account(.syncing), Self.account(.offline)]).overallState == .offline)
        #expect(Self.snapshot([Self.account(.error), Self.account(.offline), Self.account(.upToDate)]).overallState == .error)
    }

    @Test func pendingFilesAddUpOverAccounts() {
        let snapshot = Self.snapshot([Self.account(.syncing, pendingFiles: 3), Self.account(.syncing, pendingFiles: 4), Self.account(.upToDate)])
        #expect(snapshot.pendingFiles == 7)
    }

    @Test func lastSyncTimeIsTheLatestWhileEverythingIsUpToDate() {
        let earlier = Date(timeIntervalSince1970: 1000)
        let later = Date(timeIntervalSince1970: 2000)

        #expect(Self.snapshot([Self.account(.upToDate, lastSyncTime: earlier), Self.account(.upToDate, lastSyncTime: later)]).lastSyncTime == later)
        #expect(Self.snapshot([Self.account(.upToDate, lastSyncTime: earlier), Self.account(.syncing)]).lastSyncTime == nil)
        #expect(Self.snapshot([Self.account(.upToDate)]).lastSyncTime == nil)
    }

    @Test func pauseCanOnlyBeToggledWhileTheClientRuns() {
        #expect(Self.snapshot([], clientRunning: true, canPause: true).canTogglePause)
        #expect(!Self.snapshot([], clientRunning: false, canPause: true).canTogglePause)
        #expect(!Self.snapshot([], clientRunning: true, canPause: false).canTogglePause)
    }
}
