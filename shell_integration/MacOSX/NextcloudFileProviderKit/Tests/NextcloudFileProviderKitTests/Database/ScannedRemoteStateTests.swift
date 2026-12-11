//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import Testing

extension DatabaseTestSuites {
    ///
    /// Coverage for what the working-set scan remembers per directory and asks while it walks.
    ///
    @Suite("Scanned remote state")
    struct ScannedRemoteStateTests {
        let manager = DatabaseTestSuites.makeManager()

        private func makeDirectory(ocId: String, fileName: String, serverUrl: String? = nil, visited: Bool = false) -> SendableItemMetadata {
            var directory = DatabaseTestSuites.makeFile(ocId: ocId, fileName: fileName, serverUrl: serverUrl)
            directory.directory = true
            directory.visitedDirectory = visited
            directory.etag = "\(ocId)-etag"
            return directory
        }

        @Test func theStateIsBuiltFromEtagAndPermissions() {
            var metadata = DatabaseTestSuites.makeFile(ocId: "d", fileName: "d")
            metadata.etag = "e1"
            metadata.permissions = "RGDNVW"

            #expect(FilesDatabaseManager.scanRemoteState(of: metadata) == "e1|RGDNVW")
        }

        @Test func recordedStatesAreReadBackForDirectoriesOnly() throws {
            try manager.insertForTesting(makeDirectory(ocId: "a", fileName: "a"))
            try manager.insertForTesting(makeDirectory(ocId: "b", fileName: "b"))
            try manager.insertForTesting(DatabaseTestSuites.makeFile(ocId: "f", fileName: "f.txt"))
            #expect(manager.scannedRemoteStates() == [:])

            manager.recordScannedRemoteStates(["a": "a-state", "f": "f-state", "unknown": "x"], forgetting: [])

            #expect(manager.scannedRemoteStates() == ["a": "a-state"], "Files and unknown identifiers are not remembered.")
            #expect(manager.scannedRemoteStateForTesting(ocId: "b") == nil)
        }

        @Test func theStatesOfGivenDirectoriesAreReadBack() throws {
            let count = FilesDatabaseManager.inClauseChunkSize + 2
            var states: [String: String] = [:]
            for index in 0 ..< count {
                try manager.insertForTesting(makeDirectory(ocId: "d-\(index)", fileName: "d-\(index)"))
                states["d-\(index)"] = "s-\(index)"
            }
            try manager.insertForTesting(makeDirectory(ocId: "never", fileName: "never"))
            manager.recordScannedRemoteStates(states, forgetting: [])

            let asked = Array(states.keys) + ["never", "unknown"]

            #expect(manager.scannedRemoteStates(itemIdentifiers: asked) == states, "Directories never reconciled and unknown identifiers are left out.")
            #expect(manager.scannedRemoteStates(itemIdentifiers: []) == [:])
        }

        @Test func forgettingWinsOverRecordingInTheSameWrite() throws {
            try manager.insertForTesting(makeDirectory(ocId: "a", fileName: "a"))
            try manager.insertForTesting(makeDirectory(ocId: "b", fileName: "b"))
            manager.recordScannedRemoteStates(["a": "a-state", "b": "b-state"], forgetting: [])

            manager.recordScannedRemoteStates(["a": "a-newer", "b": "b-newer"], forgetting: ["a"])

            #expect(manager.scannedRemoteStates() == ["b": "b-newer"], "A directory on a failed chain is forgotten even if a sibling walk reconciled it.")
        }

        @Test func theStateSurvivesEveryRowRewrite() {
            let directory = makeDirectory(ocId: "a", fileName: "a")
            manager.addItemMetadata(directory)
            manager.recordScannedRemoteStates(["a": "a-state"], forgetting: [])

            var changed = directory
            changed.etag = "changed"
            manager.addItemMetadata(changed)
            _ = manager.persistPaginatedMetadata(target: nil, children: [changed])
            manager.renameItemMetadata(itemIdentifier: "a", newServerUrl: changed.serverUrl, newFileName: "renamed")

            #expect(manager.scannedRemoteStateForTesting(ocId: "a") == "a-state", "The record's upsert does not touch the column.")
        }

        @Test func forgettingMoreThanOneChunkOfIdentifiers() throws {
            let count = FilesDatabaseManager.inClauseChunkSize + 3
            var states: [String: String] = [:]
            for index in 0 ..< count {
                try manager.insertForTesting(makeDirectory(ocId: "d-\(index)", fileName: "d-\(index)"))
                states["d-\(index)"] = "s"
            }
            manager.recordScannedRemoteStates(states, forgetting: [])
            #expect(manager.scannedRemoteStates()?.count == count)

            manager.recordScannedRemoteStates([:], forgetting: Set(states.keys))

            #expect(manager.scannedRemoteStates() == [:])
        }

        @Test func anEnumeratedDirectoryIsNotRecordedOverAVisitedDirectoryBelowWhichIsNotReconciled() throws {
            let root = DatabaseTestSuites.account.davFilesUrl
            let a = makeDirectory(ocId: "a", fileName: "a")
            try manager.insertForTesting(a)
            try manager.insertForTesting(makeDirectory(ocId: "b", fileName: "b", serverUrl: root + "/a"))
            try manager.insertForTesting(makeDirectory(ocId: "c", fileName: "c", serverUrl: root + "/a/b", visited: true))

            #expect(manager.recordEnumeratedDirectoryState("a-state", of: a) == false)
            #expect(manager.scannedRemoteStateForTesting(ocId: "a") == nil, "c's first visit was stored after a's listing read the rows below it.")

            manager.recordScannedRemoteStates(["c": "c-state"], forgetting: [])

            #expect(manager.recordEnumeratedDirectoryState("a-state", of: a))
            #expect(manager.scannedRemoteStateForTesting(ocId: "a") == "a-state")
        }

        @Test func materialisedItemsBelowADirectoryAreFound() throws {
            let root = DatabaseTestSuites.account.davFilesUrl
            try manager.insertForTesting(makeDirectory(ocId: "a", fileName: "a"))
            try manager.insertForTesting(makeDirectory(ocId: "b", fileName: "b", serverUrl: root + "/a"))
            var deep = DatabaseTestSuites.makeFile(ocId: "deep", fileName: "deep.txt", serverUrl: root + "/a/b")
            deep.downloaded = true
            try manager.insertForTesting(deep)
            var gone = DatabaseTestSuites.makeFile(ocId: "gone", fileName: "gone.txt", serverUrl: root + "/other")
            gone.downloaded = true
            gone.deleted = true
            try manager.insertForTesting(gone)
            try manager.insertForTesting(makeDirectory(ocId: "other", fileName: "other"))

            #expect(manager.hasMaterialisedItem(below: root + "/a") == true)
            #expect(manager.hasMaterialisedItem(below: root + "/a/b") == true)
            #expect(manager.hasMaterialisedItem(below: root + "/other") == false, "A deleted row does not count.")
            #expect(manager.hasMaterialisedItem(below: root + "/a/bb") == false, "A sibling with a common prefix is not below.")
        }

        @Test func materialisedItemsOfTheAccountAreFoundUnderAnyFilesRoot() throws {
            let account = DatabaseTestSuites.account
            var trashed = DatabaseTestSuites.makeFile(ocId: "trashed", fileName: "trashed.txt", serverUrl: account.trashUrl)
            trashed.downloaded = true
            try manager.insertForTesting(trashed)
            var gone = DatabaseTestSuites.makeFile(ocId: "gone", fileName: "gone.txt", serverUrl: account.davFilesUrl)
            gone.downloaded = true
            gone.deleted = true
            try manager.insertForTesting(gone)
            let previousAccount = Account(user: account.username, id: account.id, serverUrl: "https://previous.example.com", password: account.password)
            var stale = DatabaseTestSuites.makeFile(ocId: "stale", fileName: "stale.txt", serverUrl: previousAccount.davFilesUrl, account: previousAccount)
            stale.downloaded = true
            try manager.insertForTesting(stale)

            #expect(manager.hasMaterialisedItem(of: account) == false, "Neither a trashed, a deleted nor another account's row counts.")

            var normalized = DatabaseTestSuites.makeFile(ocId: "normalized", fileName: "kept.txt", serverUrl: account.serverUrl + "/other-root")
            normalized.downloaded = true
            try manager.insertForTesting(normalized)

            #expect(manager.hasMaterialisedItem(of: account) == true)
        }

        @Test func aRevivedTombstoneOfAReportedRowStaysReported() {
            var reported = DatabaseTestSuites.makeFile(ocId: "reported", fileName: "reported.txt")
            reported.downloaded = true
            manager.addItemMetadata(reported)
            manager.markReported([reported])
            var changed = DatabaseTestSuites.makeFile(ocId: "changed", fileName: "changed.txt")
            changed.downloaded = true
            manager.addItemMetadata(changed)
            manager.markReported([changed])
            changed.etag = "changed"
            manager.addItemMetadata(changed)
            manager.deleteItemMetadata(itemIdentifier: "reported")
            manager.deleteItemMetadata(itemIdentifier: "changed")

            manager.reviveTombstones(itemIdentifiers: ["reported", "changed"])

            #expect(manager.itemMetadata(ocId: "reported")?.deleted == false)
            #expect(manager.isReportedForTesting(ocId: "reported"), "The system still has the state the tombstone hid.")
            #expect(!manager.isReportedForTesting(ocId: "changed"), "A change before the tombstone is still pending.")
        }

        @Test func twoMountsOfOneDirectoryKeepTheirStatesAndTombstonesApart() throws {
            let root = DatabaseTestSuites.account.davFilesUrl
            for (folder, itemIdentifier) in [("a", "mount-a"), ("b", "mount-b")] {
                try manager.insertForTesting(makeDirectory(ocId: folder, fileName: folder))
                var mount = makeDirectory(ocId: "shared", fileName: "shared", serverUrl: root + "/" + folder)
                mount.itemIdentifier = itemIdentifier
                try manager.insertForTesting(mount)
            }

            manager.recordScannedRemoteStates(["mount-a": "a-state", "mount-b": "b-state"], forgetting: [])
            #expect(manager.scannedRemoteStates(itemIdentifiers: ["mount-a"]) == ["mount-a": "a-state"])

            manager.recordScannedRemoteStates([:], forgetting: ["mount-a"])
            #expect(manager.scannedRemoteStates() == ["mount-b": "b-state"], "Forgetting one mount leaves the other reconciled.")

            manager.deleteItemMetadata(itemIdentifier: "mount-a")
            manager.deleteItemMetadata(itemIdentifier: "mount-b")
            #expect(manager.reviveTombstones(itemIdentifiers: ["mount-a"]))
            #expect(manager.itemMetadata(NSFileProviderItemIdentifier("mount-a"))?.deleted == false)
            #expect(manager.itemMetadata(NSFileProviderItemIdentifier("mount-b"))?.deleted == true, "The other mount's tombstone stands.")
        }

        @Test func externalStoragesBelowADirectoryAreFound() throws {
            let root = DatabaseTestSuites.account.davFilesUrl
            try manager.insertForTesting(makeDirectory(ocId: "a", fileName: "a"))
            var mount = makeDirectory(ocId: "mount", fileName: "mount", serverUrl: root + "/a")
            mount.mountType = "external-session"
            try manager.insertForTesting(mount)
            var gone = makeDirectory(ocId: "gone", fileName: "gone", serverUrl: root + "/b")
            gone.mountType = "external"
            gone.deleted = true
            try manager.insertForTesting(gone)
            try manager.insertForTesting(makeDirectory(ocId: "b", fileName: "b"))

            #expect(manager.hasExternalStorage(below: root + "/a") == true)
            #expect(manager.hasExternalStorage(below: root) == true)
            #expect(manager.hasExternalStorage(below: root + "/b") == false, "A deleted row does not count.")
            #expect(manager.hasExternalStorage(below: root + "/a/mount") == false, "The mount's own row is not below itself.")
        }

        @Test func aLiveOccupantOfAnAddressIsFound() throws {
            let root = DatabaseTestSuites.account.davFilesUrl
            var old = makeDirectory(ocId: "d-old", fileName: "d")
            old.deleted = true
            try manager.insertForTesting(old)
            #expect(manager.liveDirectoryOccupies(serverUrl: root, fileName: "d", otherThan: "d-old") == false)

            try manager.insertForTesting(DatabaseTestSuites.makeFile(ocId: "d-file", fileName: "d", serverUrl: root))
            #expect(manager.liveDirectoryOccupies(serverUrl: root, fileName: "d", otherThan: "d-old") == false, "A file cannot hold the old directory's children.")

            manager.deleteItemMetadata(itemIdentifier: "d-file")
            try manager.insertForTesting(makeDirectory(ocId: "d-new", fileName: "d"))

            #expect(manager.liveDirectoryOccupies(serverUrl: root, fileName: "d", otherThan: "d-old") == true)
            #expect(manager.liveDirectoryOccupies(serverUrl: root, fileName: "d", otherThan: "d-new") == false, "The row itself does not count.")
        }

        @Test func failedReadsAnswerNilAndFailedWritesAreLogged() throws {
            try manager.insertForTesting(makeDirectory(ocId: "a", fileName: "a"))
            manager.recordScannedRemoteStates(["a": "a-state"], forgetting: [])
            try manager.breakTableForTesting(ItemMetadataRecord.databaseTableName)

            #expect(manager.scannedRemoteStates() == nil)
            #expect(manager.scannedRemoteStates(itemIdentifiers: ["a"]) == nil)
            #expect(manager.hasMaterialisedItem(below: DatabaseTestSuites.account.davFilesUrl + "/a") == nil)
            #expect(manager.hasMaterialisedItem(of: DatabaseTestSuites.account) == nil)
            #expect(manager.hasExternalStorage(below: DatabaseTestSuites.account.davFilesUrl + "/a") == nil)
            #expect(manager.liveDirectoryOccupies(serverUrl: DatabaseTestSuites.account.davFilesUrl, fileName: "a", otherThan: "x") == nil)
            manager.recordScannedRemoteStates(["a": "b"], forgetting: ["a"])
            manager.recordScannedRemoteStates([:], forgetting: [])
        }
    }
}
