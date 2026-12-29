//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import Testing
@testable import TestInterface
import UniformTypeIdentifiers

extension DatabaseTestSuites {
    ///
    /// Coverage for the mark which records the row state the system has received.
    ///
    @Suite("Reported state")
    struct ReportedStateTests {
        let manager = DatabaseTestSuites.makeManager()

        private func makeRow(ocId: String = "row", syncTime: TimeInterval) -> SendableItemMetadata {
            var metadata = DatabaseTestSuites.makeFile(ocId: ocId, fileName: "\(ocId).txt")
            metadata.downloaded = true
            metadata.syncTime = Date(timeIntervalSinceReferenceDate: syncTime)
            return metadata
        }

        private func synchronousLevel() throws -> Int? {
            try manager.writer.writeWithoutTransaction { db in try Int.fetchOne(db, sql: "PRAGMA synchronous") }
        }

        @Test func markingRecordsTheCurrentRevision() throws {
            let row = makeRow(syncTime: 1000)
            try manager.insertForTesting(row)
            #expect(manager.revisionsForTesting(ocId: "row")?.reported == nil)

            #expect(manager.markReported([row]))

            #expect(manager.isReportedForTesting(ocId: "row"))
            #expect(manager.itemMetadata(ocId: "row")?.syncTime == row.syncTime, "Marking the stored state does not stamp the row.")
        }

        @Test func aHandOverOfOtherStateLowersTheMarkAndStampsTheRow() throws {
            let row = makeRow(syncTime: 1000)
            try manager.insertForTesting(row)
            manager.markReported([row])
            var other = row
            other.etag = "other"
            let before = Date()

            manager.markReported([other])

            let revisions = try #require(manager.revisionsForTesting(ocId: "row"))
            #expect(try #require(revisions.reported) < revisions.current, "The system holds a state, but not the stored one.")
            #expect(try #require(manager.itemMetadata(ocId: "row")).syncTime >= before, "The stamp brings the row past every anchor taken before the hand-over.")
            #expect(manager.itemMetadata(ocId: "row")?.etag == row.etag, "Only the mark and the stamp change.")
        }

        @Test func everyWriteOfARecordColumnRaisesTheRevision() throws {
            let row = makeRow(syncTime: 1000)
            manager.addItemMetadata(row)
            var revision = try #require(manager.revisionsForTesting(ocId: "row")?.current)

            func expectRaised(_ comment: Comment) throws {
                let raised = try #require(manager.revisionsForTesting(ocId: "row")?.current)
                #expect(raised > revision, comment)
                revision = raised
            }

            manager.addItemMetadata(row)
            try expectRaised("The upsert, even of the same state.")

            try manager.insertForTesting(row)
            try expectRaised("The cached upsert statement.")

            _ = try manager.beginContentUpload(ocId: row.ocId, destinationURL: row.remotePath(), baseVersion: Data(row.etag.utf8))
            try expectRaised("A status write.")

            manager.renameItemMetadata(ocId: "row", newServerUrl: row.serverUrl, newFileName: "renamed.txt")
            try expectRaised("A rename.")

            let lock = NKLock(owner: "alice", ownerEditor: "text", ownerType: .app, ownerDisplayName: "Alice", time: Date(), timeOut: nil, token: "token")
            let renamed = try #require(manager.itemMetadata(ocId: row.ocId))
            #expect(try manager.applyLockForTesting(lock, to: renamed))
            try expectRaised("A lock.")

            _ = try manager.set(keepDownloaded: true, for: row)
            try expectRaised("A pin.")

            manager.deleteItemMetadata(ocId: "row")
            try expectRaised("A partial update of one column.")

            try manager.markReported([#require(manager.itemMetadata(ocId: "row"))])
            #expect(manager.revisionsForTesting(ocId: "row")?.current == revision, "Marking does not raise the revision.")
            #expect(manager.isReportedForTesting(ocId: "row"))
        }

        @Test func everyRowRewriteKeepsTheMark() throws {
            let row = makeRow(syncTime: 1000)
            manager.addItemMetadata(row)
            manager.markReported([row])
            let mark = try #require(manager.revisionsForTesting(ocId: "row")?.reported)

            var changed = row
            changed.etag = "changed"
            manager.addItemMetadata(changed)
            #expect(manager.revisionsForTesting(ocId: "row")?.reported == mark, "The full-row upsert leaves the column alone.")

            manager.renameItemMetadata(ocId: "row", newServerUrl: changed.serverUrl, newFileName: "renamed.txt")
            #expect(manager.revisionsForTesting(ocId: "row")?.reported == mark)

            manager.deleteItemMetadata(ocId: "row")
            #expect(manager.revisionsForTesting(ocId: "row")?.reported == mark)
        }

        ///
        /// A rename and an upload are new revisions, whatever stamp they store, so a mark set before them no longer
        /// covers the row.
        ///
        @Test func aRenameOrAnUploadAfterTheReportIsPendingAgain() throws {
            let row = makeRow(syncTime: 1000)
            manager.addItemMetadata(row)
            manager.markReported([row])

            manager.renameItemMetadata(ocId: "row", newServerUrl: row.serverUrl, newFileName: "renamed.txt")

            #expect(manager.pendingWorkingSetChanges(since: anchor)?.updated.map(\.ocId) == ["row"])

            let renamed = try #require(manager.itemMetadata(ocId: "row"))
            manager.markReported([renamed])
            var uploaded = renamed
            uploaded.etag = "uploaded"
            uploaded.uploaded = true
            manager.addItemMetadata(uploaded)

            #expect(manager.pendingWorkingSetChanges(since: anchor)?.updated.map(\.ocId) == ["row"])
        }

        ///
        /// A paginated read of an unchanged row hands over a value with a fresh stamp which it never stored. When
        /// another write commits different state before the hand-over is marked, that state is not covered.
        ///
        @Test func anUnchangedPagedReadDoesNotMarkStateAnotherWriteCommitted() throws {
            let row = makeRow(syncTime: 1000)
            manager.addItemMetadata(row)
            var relisted = row
            relisted.syncTime = Date(timeIntervalSinceReferenceDate: 1100)
            let handed = try #require(manager.persistPaginatedMetadata(target: nil, children: [relisted])?.first)
            #expect(handed.syncTime == relisted.syncTime)

            var overlapping = row
            overlapping.etag = "overlapping"
            overlapping.syncTime = Date(timeIntervalSinceReferenceDate: 1050)
            manager.addItemMetadata(overlapping)

            manager.markReported([handed])

            #expect(manager.pendingWorkingSetChanges(since: anchor)?.updated.map(\.ocId) == ["row"])
        }

        ///
        /// A page delivered after a newer state replaces it in the system. The newer state is reported again even
        /// when a working-set derivation already moved its anchor past it.
        ///
        @Test func aLatePageWithAnOlderStateLeavesTheNewerStatePendingPastTheAnchor() throws {
            let older = makeRow(syncTime: 1000)
            var newer = older
            newer.etag = "newer"
            newer.syncTime = Date(timeIntervalSinceReferenceDate: 1200)
            manager.addItemMetadata(newer)
            manager.markReported([newer])
            let passedAnchor = Date(timeIntervalSinceReferenceDate: 1300)
            #expect(try #require(manager.pendingWorkingSetChanges(since: passedAnchor)).updated.isEmpty)

            manager.markReported([older])

            #expect(manager.pendingWorkingSetChanges(since: passedAnchor)?.updated.map(\.ocId) == ["row"])
            #expect(manager.itemMetadata(ocId: "row")?.etag == "newer")
        }

        ///
        /// A download can store a detected content type for a version whose listing carries another one. The listing
        /// hands over its own type, so the system does not hold the stored state.
        ///
        @Test func aHandOverOfAnotherContentTypeLeavesTheStoredStatePending() throws {
            var alias = makeRow(syncTime: 1000)
            alias.contentType = UTType.aliasFile.identifier
            manager.addItemMetadata(alias)
            var relisted = alias
            relisted.contentType = "application/octet-stream"
            relisted.syncTime = Date(timeIntervalSinceReferenceDate: 1100)
            let handed = try #require(manager.persistPaginatedMetadata(target: nil, children: [relisted])?.first)
            #expect(handed.contentType == relisted.contentType)
            #expect(manager.itemMetadata(ocId: "row")?.contentType == alias.contentType)

            manager.markReported([handed])

            let passedAnchor = Date(timeIntervalSinceReferenceDate: 1200)
            #expect(manager.pendingWorkingSetChanges(since: passedAnchor)?.updated.map(\.contentType) == [alias.contentType])
        }

        ///
        /// Raw content types the system receives as the same type deliver the same state: a MIME type is not a
        /// type identifier, so the system derives the type of both from the file name.
        ///
        @Test func rawContentTypesTheSystemReceivesAlikeDeliverTheSameState() throws {
            var row = makeRow(syncTime: 1000)
            row.contentType = ""
            try manager.insertForTesting(row)
            var listed = row
            listed.contentType = "text/plain"

            manager.markReported([listed])

            #expect(manager.isReportedForTesting(ocId: "row"))
        }

        @Test func markingAnUnknownItemOrNothingWritesNothing() throws {
            manager.addItemMetadata(makeRow(ocId: "known", syncTime: 1000))
            #expect(try synchronousLevel() == 2)

            #expect(manager.markReported([]))
            #expect(try synchronousLevel() == 2, "An empty list opens no transaction.")

            #expect(manager.markReported([makeRow(ocId: "unknown", syncTime: 1000)]))

            #expect(manager.itemMetadata(ocId: "unknown") == nil)
            #expect(manager.allItemMetadatasForTesting().count == 1)
        }

        @Test func markingCommitsWithRelaxedDurability() throws {
            let row = makeRow(syncTime: 1000)
            manager.addItemMetadata(row)
            #expect(try synchronousLevel() == 2)

            manager.markReported([row])

            #expect(try synchronousLevel() == 1, "A lost mark costs one redundant report, so the write is relaxed.")
        }

        // MARK: - Hand-over

        ///
        /// The framework can invalidate an enumerator while the marks of its page are written. A page for an
        /// invalidated enumerator may never be ingested, so the marks must not commit.
        ///
        @Test func anInvalidationWhileThePageIsMarkedLeavesItUnmarked() async throws {
            let account = DatabaseTestSuites.account
            let rootItem = MockRemoteItem.rootItem(account: account)
            let folder = MockRemoteItem(identifier: "folder", name: "folder", remotePath: account.davFilesUrl + "/folder", directory: true, account: account.ncKitAccount, username: account.username, userId: account.id, serverUrl: account.serverUrl)
            let file = MockRemoteItem(identifier: "file", name: "file", remotePath: account.davFilesUrl + "/folder/file", account: account.ncKitAccount, username: account.username, userId: account.id, serverUrl: account.serverUrl)
            rootItem.children = [folder]
            folder.parent = rootItem
            folder.children = [file]
            file.parent = folder
            manager.addItemMetadata(folder.toItemMetadata(account: account))

            let enumerator = try Enumerator(
                enumeratedItemIdentifier: .init(folder.identifier),
                account: account,
                remoteInterface: MockRemoteInterface(account: account, rootItem: rootItem),
                dbManager: manager,
                log: FileProviderLogMock()
            )
            try manager.setReportedStateWriteHandlerForTesting { enumerator.invalidate() }

            let observer = MockEnumerationObserver(enumerator: enumerator)
            try await observer.enumerateItems()

            #expect(observer.items.map(\.itemIdentifier.rawValue) == [file.identifier], "The child is still handed over.")
            for ocId in [folder.identifier, file.identifier] {
                #expect(manager.revisionsForTesting(ocId: ocId)?.reported == nil, "\(ocId) must stay pending.")
            }
        }

        ///
        /// A page abandoned while its marks are written may still reach the system. Its repairs commit, so a row it
        /// delivers an older state of is reported again; only the marks of rows it delivers as stored are dropped.
        ///
        @Test func anAbandonedHandOverKeepsItsRepairs() throws {
            let older = makeRow(syncTime: 1000)
            var newer = older
            newer.etag = "newer"
            newer.syncTime = Date(timeIntervalSinceReferenceDate: 1200)
            manager.addItemMetadata(newer)
            manager.markReported([newer])
            let same = makeRow(ocId: "same", syncTime: 1000)
            try manager.insertForTesting(same)
            let passedAnchor = Date(timeIntervalSinceReferenceDate: 1300)
            #expect(try #require(manager.pendingWorkingSetChanges(since: passedAnchor)).updated.isEmpty)
            let abandoned = InvalidationFlag()
            try manager.setReportedStateWriteHandlerForTesting { abandoned.set() }

            #expect(manager.markReported([older, same], unless: { abandoned.isSet }))

            #expect(abandoned.isSet)
            #expect(manager.pendingWorkingSetChanges(since: passedAnchor)?.updated.map(\.ocId) == ["row"])
            #expect(manager.revisionsForTesting(ocId: "same")?.reported == nil)
        }

        ///
        /// An eviction makes a reported file pending again, so its evicted snapshot is queued. When a page then delivers
        /// and marks a newer version which is downloaded before the batch drains, the system already has the newer
        /// version, so the batch hands over nothing for the row and leaves the mark as the page set it.
        ///
        @Test func aBufferedSnapshotOlderThanAMarkedRowIsNotHandedOver() async throws {
            let account = DatabaseTestSuites.account
            let rootItem = MockRemoteItem.rootItem(account: account)
            let folder = MockRemoteItem(identifier: "folder", name: "folder", remotePath: account.davFilesUrl + "/folder", directory: true, account: account.ncKitAccount, username: account.username, userId: account.id, serverUrl: account.serverUrl)
            rootItem.children = [folder]
            folder.parent = rootItem
            manager.addItemMetadata(rootItem.toItemMetadata(account: account))
            manager.addItemMetadata(folder.toItemMetadata(account: account))
            let anchorDate = Date().addingTimeInterval(-300)
            let anchor = Enumerator.syncAnchor(at: anchorDate, storeIdentity: manager.storeIdentity)
            let anchorKey = try #require(String(data: anchor.rawValue, encoding: .utf8))

            var v1 = makeChild(ocId: "file", of: folder.toItemMetadata(account: account), syncTime: Date().timeIntervalSinceReferenceDate)
            v1.etag = "v1"
            v1.downloaded = true
            manager.addItemMetadata(v1)
            manager.markReported([v1])
            manager.setMaterializationStates([(ocId: "file", downloaded: false, visitedDirectory: false)])
            let queued = try #require(manager.pendingWorkingSetChanges(since: anchorDate))
            #expect(queued.updated.map(\.etag) == ["v1"])

            let enumerator = try Enumerator(
                enumeratedItemIdentifier: .workingSet,
                account: account,
                remoteInterface: MockRemoteInterface(account: account, rootItem: rootItem),
                dbManager: manager,
                log: FileProviderLogMock()
            )
            enumerator.changeBuffer.prime(key: anchorKey, finalAnchorRawValue: anchor.rawValue, updated: queued.updated, deleted: [])

            var v2 = try #require(manager.itemMetadata(ocId: "file"))
            v2.etag = "v2"
            manager.addItemMetadata(v2)
            manager.markReported([v2])
            manager.setMaterializationStates([(ocId: "file", downloaded: true, visitedDirectory: nil)])
            let markLeftByThePage = try #require(manager.revisionsForTesting(ocId: "file")?.reported)

            let observer = MockChangeObserver(enumerator: enumerator)
            try await observer.enumerateChanges(from: anchor)

            #expect(observer.error == nil)
            #expect(observer.changedItems.isEmpty, "The queued v1 would replace the v2 the system received from the page.")
            #expect(manager.revisionsForTesting(ocId: "file")?.reported == markLeftByThePage)
        }

        ///
        /// A listing can store a newer state of a marked row after its batch was derived without handing it over. The
        /// queued snapshot is dropped all the same, as the derivation reports the stored state: the row's mark is below
        /// its revision and the listing stamped it after the batch's anchor.
        ///
        @Test func aDroppedSnapshotLeavesANewerListedStateToTheDerivation() throws {
            let directory = makeDirectory(ocId: "dir", fileName: "Dir", syncTime: 800)
            let handed = makeChild(ocId: "file", of: directory, syncTime: 800)
            try manager.insertForTesting(directory)
            try manager.insertForTesting(handed)
            manager.markReported([handed])

            var listed = handed
            listed.etag = "listed"
            listed.syncTime = Date(timeIntervalSinceReferenceDate: 1000)
            _ = manager.persistPaginatedMetadata(target: nil, children: [listed])

            #expect(manager.notYetReported([handed], metadata: \.self).isEmpty)
            #expect(manager.pendingWorkingSetChanges(since: anchor)?.updated.map(\.etag) == ["listed"])
        }

        // MARK: - Derivation

        private let anchor = Date(timeIntervalSinceReferenceDate: 900)

        private func makeDirectory(ocId: String, fileName: String, syncTime: TimeInterval, visited: Bool = true) -> SendableItemMetadata {
            var directory = DatabaseTestSuites.makeFile(ocId: ocId, fileName: fileName)
            directory.directory = true
            directory.visitedDirectory = visited
            directory.syncTime = Date(timeIntervalSinceReferenceDate: syncTime)
            return directory
        }

        private func makeChild(ocId: String, of directory: SendableItemMetadata, syncTime: TimeInterval, deleted: Bool = false) -> SendableItemMetadata {
            var child = DatabaseTestSuites.makeFile(ocId: ocId, fileName: "\(ocId).txt", serverUrl: directory.serverUrl + "/" + directory.fileName)
            child.deleted = deleted
            child.syncTime = Date(timeIntervalSinceReferenceDate: syncTime)
            return child
        }

        @Test func reportedRowsLeaveThePendingWorkingSetChanges() throws {
            let row = makeRow(syncTime: 1000)
            try manager.insertForTesting(row)
            #expect(manager.pendingWorkingSetChanges(since: anchor)?.updated.map(\.ocId) == ["row"])

            manager.markReported([row])

            #expect(try #require(manager.pendingWorkingSetChanges(since: anchor)).updated.isEmpty)
        }

        @Test func aRowRewrittenAfterItsReportIsPendingAgain() throws {
            let row = makeRow(syncTime: 1000)
            manager.addItemMetadata(row)
            manager.markReported([row])

            var changed = row
            changed.etag = "changed"
            changed.syncTime = Date(timeIntervalSinceReferenceDate: 1001)
            manager.addItemMetadata(changed)
            #expect(manager.pendingWorkingSetChanges(since: anchor)?.updated.map(\.ocId) == ["row"])

            manager.markReported([changed])
            #expect(try #require(manager.pendingWorkingSetChanges(since: anchor)).updated.isEmpty)
        }

        @Test func aMarkedDirectoryIsStillExpanded() throws {
            let directory = makeDirectory(ocId: "dir", fileName: "Dir", syncTime: 1000)
            let reportedChild = makeChild(ocId: "reported", of: directory, syncTime: 1000)
            let pendingChild = makeChild(ocId: "pending", of: directory, syncTime: 1000)
            let tombstone = makeChild(ocId: "gone", of: directory, syncTime: 1000, deleted: true)
            for row in [directory, reportedChild, pendingChild, tombstone] {
                try manager.insertForTesting(row)
            }
            manager.markReported([directory, reportedChild, tombstone])

            let changes = try #require(manager.pendingWorkingSetChanges(since: anchor))

            #expect(changes.updated.map(\.ocId) == ["pending"], "The directory and the reported child are known to the system; the pending child is not.")
            #expect(changes.deleted.map(\.ocId) == ["gone"], "A deletion is reported whether the row was marked or not.")
        }

        @Test func theRootContainerIsExpandedButNotReported() throws {
            var root = makeDirectory(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue, fileName: "", syncTime: 1000)
            root.serverUrl = DatabaseTestSuites.account.davFilesUrl
            try manager.insertForTesting(root)
            try manager.insertForTesting(makeRow(ocId: "child", syncTime: 1000))

            let changes = try #require(manager.pendingWorkingSetChanges(since: anchor))

            #expect(changes.updated.map(\.ocId) == ["child"], "The root row is rewritten by every root listing and never handed over; the system synthesises the root item.")
        }

        @Test func aReportedRowSoftDeletedLaterIsReportedAsDeleted() throws {
            let row = makeRow(syncTime: 1000)
            manager.addItemMetadata(row)
            manager.markReported([row])

            manager.deleteItemMetadata(ocId: "row")

            let changes = try #require(manager.pendingWorkingSetChanges(since: anchor))
            #expect(changes.updated.isEmpty)
            #expect(changes.deleted.map(\.ocId) == ["row"])
        }

        @Test func aListingWhichChangedNothingKeepsTheRowReported() throws {
            let row = makeRow(syncTime: 1000)
            manager.addItemMetadata(row)
            manager.markReported([row])

            var relisted = row
            relisted.syncTime = Date(timeIntervalSinceReferenceDate: 1100)
            _ = manager.persistPaginatedMetadata(target: nil, children: [relisted])

            #expect(manager.isReportedForTesting(ocId: "row"), "A listing which changes nothing does not rewrite the row, so the mark still covers it.")
            #expect(try #require(manager.pendingWorkingSetChanges(since: anchor)).updated.isEmpty)

            var changed = relisted
            changed.etag = "changed"
            changed.syncTime = Date(timeIntervalSinceReferenceDate: 1200)
            _ = manager.persistPaginatedMetadata(target: nil, children: [changed])

            #expect(!manager.isReportedForTesting(ocId: "row"), "A remote change is a revision the system has not received.")
            #expect(manager.pendingWorkingSetChanges(since: anchor)?.updated.map(\.ocId) == ["row"])
        }

        ///
        /// A visit is local state, so recording it rewrites a row whose remote state the system already has.
        ///
        /// The row is stamped anew by that write, and the mark has to follow, or the directory comes back as
        /// a working-set change for a visit the system itself asked for.
        ///
        @Test func recordingAVisitKeepsAnUnchangedRowReported() throws {
            var directory = makeRow(syncTime: 1000)
            directory.directory = true
            directory.downloaded = false
            manager.addItemMetadata(directory)
            manager.markReported([directory])

            var visited = directory
            visited.visitedDirectory = true
            visited.syncTime = Date(timeIntervalSinceReferenceDate: 1100)
            _ = manager.persistPaginatedMetadata(target: visited, children: [])

            #expect(manager.itemMetadata(ocId: "row")?.visitedDirectory == true)
            #expect(manager.isReportedForTesting(ocId: "row"), "The mark follows the rewrite because the system has this remote state.")
            #expect(try #require(manager.pendingWorkingSetChanges(since: anchor)).updated.isEmpty)
        }

        ///
        /// Moving a folder in the database, as a rename in Finder and the first step of a move to the trash do, takes every
        /// row below the folder along. The rows keep their parent and name, so the rows the system received stay reported.
        /// Pending are the folder itself, a child the system never received, a child changed after the system received it,
        /// and a locked child, as clearing its lock token changes what the system shows.
        ///
        @Test(arguments: [DatabaseTestSuites.account.davFilesUrl, DatabaseTestSuites.account.trashUrl])
        func aMovedFolderKeepsWhatTheSystemReceivedBelowItReported(destination: String) throws {
            let folder = makeDirectory(ocId: "dir", fileName: "Dir", syncTime: 1000)
            var subfolder = makeDirectory(ocId: "sub", fileName: "Sub", syncTime: 1000)
            subfolder.serverUrl = folder.remotePath()
            var locked = makeChild(ocId: "locked", of: folder, syncTime: 1000)
            locked.lockToken = "token"
            var changed = makeChild(ocId: "changed", of: folder, syncTime: 1000)
            let received = [folder, subfolder, makeChild(ocId: "file", of: folder, syncTime: 1000), makeChild(ocId: "nested", of: subfolder, syncTime: 1000), locked, changed]
            for row in received + [makeChild(ocId: "unreceived", of: folder, syncTime: 1000)] {
                try manager.insertForTesting(row)
            }
            manager.markReported(received)
            changed.etag = "changed"
            manager.addItemMetadata(changed)

            _ = manager.renameDirectoryAndPropagateToChildren(ocId: "dir", newServerUrl: destination, newFileName: "Moved")

            let pending = try #require(manager.pendingWorkingSetChanges(since: anchor))
            #expect(pending.updated.map(\.ocId).sorted() == ["changed", "dir", "locked", "unreceived"])
        }

        ///
        /// A late page can deliver an older state of a row outside the materialized set after the anchor passed
        /// its parent's stamp. Nothing else reaches the row then, so the repair is reported on its own.
        ///
        @Test func aLatePageRepairsAnUndownloadedChildOfAnUnchangedDirectory() throws {
            let directory = makeDirectory(ocId: "dir", fileName: "Dir", syncTime: 1000)
            let older = makeChild(ocId: "child", of: directory, syncTime: 1000)
            var newer = older
            newer.etag = "newer"
            newer.syncTime = Date(timeIntervalSinceReferenceDate: 1200)
            try manager.insertForTesting(directory)
            manager.addItemMetadata(newer)
            manager.markReported([directory, newer])
            let passedAnchor = Date(timeIntervalSinceReferenceDate: 1300)
            #expect(try #require(manager.pendingWorkingSetChanges(since: passedAnchor)).updated.isEmpty)

            manager.markReported([older])

            let changes = try #require(manager.pendingWorkingSetChanges(since: passedAnchor))
            #expect(changes.updated.map(\.ocId) == ["child"])
            #expect(changes.updated.first?.etag == "newer")
        }

        ///
        /// A row the system received in an older state is reported once a write stored a newer one, also when
        /// the row is outside the materialized set and its parent's stamp is behind the anchor. A row the system
        /// never received stays out, and so do the children of a directory which is not materialized.
        ///
        @Test func rowsTheSystemHoldsAnOlderStateOfAreReportedOutsideTheMaterializedSet() throws {
            let directory = makeDirectory(ocId: "dir", fileName: "Dir", syncTime: 800)
            let unvisited = makeDirectory(ocId: "unvisited", fileName: "Unvisited", syncTime: 800, visited: false)
            let handed = makeChild(ocId: "handed", of: directory, syncTime: 800)
            for row in [directory, unvisited, handed] {
                try manager.insertForTesting(row)
            }
            manager.markReported([directory, unvisited, handed])

            var listed = handed
            listed.etag = "listed"
            listed.syncTime = Date(timeIntervalSinceReferenceDate: 1000)
            _ = manager.persistPaginatedMetadata(target: nil, children: [listed])
            var stale = unvisited
            stale.etag = "stale"
            manager.markReported([stale])
            try manager.insertForTesting(makeChild(ocId: "never", of: directory, syncTime: 1000))
            try manager.insertForTesting(makeChild(ocId: "inside", of: unvisited, syncTime: 1000))

            let changes = try #require(manager.pendingWorkingSetChanges(since: anchor))

            #expect(Set(changes.updated.map(\.ocId)) == ["handed", "unvisited"])
            #expect(changes.deleted.isEmpty)
        }

        @Test func aListingOfAnUnreportedRowDoesNotMarkIt() {
            let row = makeRow(syncTime: 1000)
            manager.addItemMetadata(row)

            var relisted = row
            relisted.syncTime = Date(timeIntervalSinceReferenceDate: 1100)
            _ = manager.persistPaginatedMetadata(target: nil, children: [relisted])

            #expect(manager.revisionsForTesting(ocId: "row")?.reported == nil)
            #expect(manager.pendingWorkingSetChanges(since: anchor)?.updated.map(\.ocId) == ["row"])
        }

        ///
        /// A buffered snapshot is dropped only when its row carries a mark and the snapshot would replace the stored
        /// state with something else, whether the mark covers the stored revision or an older one. Its stamp does not
        /// matter: some writers store values built earlier.
        ///
        @Test func theDeliveryFilterDropsOnlySnapshotsWhichDifferFromAMarkedRow() {
            let marked = makeRow(ocId: "marked", syncTime: 1000)
            manager.addItemMetadata(marked)
            manager.markReported([marked])
            var uploaded = marked
            uploaded.etag = "uploaded"
            manager.addItemMetadata(uploaded)
            manager.markReported([uploaded])
            manager.addItemMetadata(makeRow(ocId: "unmarked", syncTime: 1000))
            var changedSinceItsReport = makeRow(ocId: "changed", syncTime: 1000)
            manager.addItemMetadata(changedSinceItsReport)
            manager.markReported([changedSinceItsReport])
            changedSinceItsReport.etag = "changed"
            manager.addItemMetadata(changedSinceItsReport)

            var restamped = uploaded
            restamped.syncTime = Date(timeIntervalSinceReferenceDate: 500)
            var olderUnmarked = makeRow(ocId: "unmarked", syncTime: 500)
            olderUnmarked.etag = "older"
            let kept = manager.notYetReported([
                marked,
                restamped,
                olderUnmarked,
                makeRow(ocId: "changed", syncTime: 500),
                makeRow(ocId: "unknown", syncTime: 500)
            ], metadata: \.self)

            #expect(kept.map(\.ocId) == ["marked", "unmarked", "unknown"], "The snapshot from before the change of a marked row is dropped; one of a row without a mark is kept.")
            #expect(kept.first?.etag == "uploaded", "The snapshot from before the upload is dropped although it carries the same stamp; the uploaded state is delivered whatever its stamp.")
            #expect(manager.notYetReported([SendableItemMetadata](), metadata: \.self).isEmpty)
        }

        @Test func theDeliveryFilterHandlesMoreThanOneChunkOfIdentifiers() throws {
            let count = FilesDatabaseManager.inClauseChunkSize + 7
            var snapshots: [SendableItemMetadata] = []
            for index in 0 ..< count {
                var row = makeRow(ocId: "row-\(index)", syncTime: 1000)
                try manager.insertForTesting(row)
                manager.markReported([row])
                if index.isMultiple(of: 2) {
                    row.etag = "previous"
                }
                snapshots.append(row)
            }

            let kept = manager.notYetReported(snapshots, metadata: \.self)

            #expect(kept.count == count / 2, "Every even snapshot differs from its reported row, every odd one is kept.")
        }
    }
}
