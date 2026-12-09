//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import Testing
@testable import TestInterface

extension DatabaseTestSuites {
    ///
    /// Reads of an item the server lists at several paths with one `ocId`, such as a file shared into two folders (#10106).
    ///
    @Suite("Multi-mount")
    struct MultiMountTests {
        /// The reads which write a folder listing.
        enum Read: CaseIterable {
            case depthOne
            case paged
        }

        /// An account of its own, because a paginated listing patches the capabilities cached per account.
        let account = DatabaseTestSuites.isolatedAccount()
        let manager: FilesDatabaseManager
        let log = FileProviderLogMock()

        init() {
            manager = DatabaseTestSuites.makeManager(account: account, identifierScheme: .uuid)
        }

        var filesUrl: String {
            account.davFilesUrl
        }

        /// A server with only the files root.
        private func server(pagination: Bool = false) -> MockRemoteInterface {
            MockRemoteInterface(account: account, rootItem: MockRemoteItem.rootItem(account: account), pagination: pagination)
        }

        @discardableResult
        private func add(_ ocId: String, _ name: String, to parent: MockRemoteItem?, directory: Bool = false) throws -> MockRemoteItem {
            let parent = try #require(parent)
            let item = MockRemoteItem(
                identifier: ocId,
                name: name,
                remotePath: parent.remotePath + "/" + name,
                directory: directory,
                creationDate: Date(timeIntervalSince1970: 1_700_000_000),
                modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
                account: account.ncKitAccount,
                username: account.username,
                userId: account.id,
                serverUrl: account.serverUrl
            )
            item.parent = parent
            parent.children.append(item)
            return item
        }

        private func read(_ path: String, through read: Read = .depthOne, depth: EnumerateDepth = .targetAndDirectChildren, from remoteInterface: MockRemoteInterface, in manager: FilesDatabaseManager? = nil) async -> RemoteReadResult {
            await Enumerator.readServerUrl(
                filesUrl + path,
                pageSettings: read == .paged ? (page: nil, index: 0, size: 100) : nil,
                account: account,
                remoteInterface: remoteInterface,
                dbManager: manager ?? self.manager,
                depth: depth,
                log: log
            )
        }

        /// A stored row of an item, with its path below the files root.
        struct StoredRow: Equatable {
            var itemIdentifier: String
            var path: String
            var deleted = false
        }

        /// What a depth-1 read reports for one `ocId`, as item identifiers.
        struct Reported: Equatable {
            var created: Set<String> = []
            var updated: Set<String> = []
            var deleted: Set<String> = []
        }

        /// Every row of `ocId`, tombstones included, ordered by path.
        private func rows(of ocId: String, in manager: FilesDatabaseManager? = nil) throws -> [StoredRow] {
            try (manager ?? self.manager).writer.read { db in
                try Row.fetchAll(db, sql: "SELECT itemIdentifier, serverUrl, fileName, deleted FROM itemMetadata WHERE ocId = ?", arguments: [ocId])
            }.map { row in
                let serverUrl: String = row["serverUrl"]
                let fileName: String = row["fileName"]
                return StoredRow(itemIdentifier: row["itemIdentifier"], path: String((serverUrl + "/" + fileName).dropFirst(filesUrl.count)), deleted: row["deleted"])
            }.sorted { $0.path < $1.path }
        }

        /// The item identifiers of the live rows of `ocId`, keyed by their path below the files root.
        private func mounts(of ocId: String, in manager: FilesDatabaseManager? = nil) throws -> [String: String] {
            try rows(of: ocId, in: manager).filter { !$0.deleted }.reduce(into: [:]) { mounts, row in
                mounts[row.path] = row.itemIdentifier
            }
        }

        private func reported(_ result: RemoteReadResult, of ocId: String) throws -> Reported {
            let changes = try #require(result.changes)
            let identifiers = { (items: [SendableItemMetadata]) in Set(items.filter { $0.ocId == ocId }.map(\.itemIdentifier)) }
            return Reported(created: identifiers(changes.created), updated: identifiers(changes.updated), deleted: identifiers(changes.deleted))
        }

        /// The item identifiers of `ocId` among the items a read returned.
        private func listed(_ result: RemoteReadResult, of ocId: String) -> [String]? {
            result.metadatas?.filter { $0.ocId == ocId }.map(\.itemIdentifier)
        }

        private func isMinted(_ itemIdentifier: String) -> Bool {
            UUID(uuidString: itemIdentifier) != nil
        }

        private func set(_ column: String, of itemIdentifier: String) throws {
            try manager.writer.write { db in
                try db.execute(sql: "UPDATE itemMetadata SET \(column) = 1 WHERE itemIdentifier = ?", arguments: [itemIdentifier])
            }
        }

        /// The server with `shared.png` in both `/a` and `/b`.
        private func serverSharingOneFileIntoTwoFolders(pagination: Bool = false) throws -> MockRemoteInterface {
            let remoteInterface = server(pagination: pagination)
            try add("shared", "shared.png", to: add("a", "a", to: remoteInterface.rootItem, directory: true))
            try add("shared", "shared.png", to: add("b", "b", to: remoteInterface.rootItem, directory: true))
            return remoteInterface
        }

        @Test(arguments: Read.allCases)
        func aSecondPathListedWhileTheFirstIsStillListedGetsARowOfItsOwn(read: Read) async throws {
            let remoteInterface = try serverSharingOneFileIntoTwoFolders(pagination: read == .paged)
            _ = await self.read("/a", from: remoteInterface)
            let first = try #require(mounts(of: "shared")["/a/shared.png"])
            let recorder = EnumeratePathRecorder()
            recorder.record(on: remoteInterface)

            let result = await self.read("/b", through: read, from: remoteInterface)

            #expect(result.error == nil)
            let second = try #require(mounts(of: "shared")["/b/shared.png"])
            #expect(second != first)
            #expect(isMinted(second))
            #expect(try rows(of: "shared") == [StoredRow(itemIdentifier: first, path: "/a/shared.png"), StoredRow(itemIdentifier: second, path: "/b/shared.png")], "The first mount keeps its row.")
            #expect(listed(result, of: "shared") == [second])
            if read == .depthOne {
                #expect(try reported(result, of: "shared") == Reported(created: [second]))
            }
            #expect(recorder.paths.contains(filesUrl + "/a/shared.png"), "The first mount is checked at its stored path.")
        }

        @Test(arguments: Read.allCases)
        func aFileTheServerMovedKeepsItsIdentifier(read: Read) async throws {
            let remoteInterface = server(pagination: read == .paged)
            let a = try add("a", "a", to: remoteInterface.rootItem, directory: true)
            let b = try add("b", "b", to: remoteInterface.rootItem, directory: true)
            try add("moved", "moved.txt", to: a)
            _ = await self.read("/a", from: remoteInterface)
            let identifier = try #require(mounts(of: "moved")["/a/moved.txt"])
            a.children.removeAll()
            try add("moved", "moved.txt", to: b)

            let result = await self.read("/b", through: read, from: remoteInterface)

            #expect(result.error == nil)
            #expect(try rows(of: "moved") == [StoredRow(itemIdentifier: identifier, path: "/b/moved.txt")])
            #expect(listed(result, of: "moved") == [identifier])
            if read == .depthOne {
                #expect(try reported(result, of: "moved") == Reported(updated: [identifier]), "The move is reported under the identifier the item had.")
            }
        }

        @Test(arguments: Read.allCases)
        func aFileListedAgainAtItsPathKeepsItsRow(read: Read) async throws {
            let remoteInterface = server(pagination: read == .paged)
            try add("file", "file.txt", to: add("a", "a", to: remoteInterface.rootItem, directory: true))
            _ = await self.read("/a", from: remoteInterface)
            let identifier = try #require(mounts(of: "file")["/a/file.txt"])
            let recorder = EnumeratePathRecorder()
            recorder.record(on: remoteInterface)

            let result = await self.read("/a", through: read, from: remoteInterface)

            #expect(result.error == nil)
            #expect(isMinted(identifier))
            #expect(try rows(of: "file") == [StoredRow(itemIdentifier: identifier, path: "/a/file.txt")])
            #expect(listed(result, of: "file") == [identifier])
            if read == .depthOne {
                #expect(try reported(result, of: "file") == Reported())
            }
            #expect(recorder.paths == [filesUrl + "/a"])
        }

        /// One image shared into a Talk conversation folder and into its yearly subfolder, listed in turn as the system browses both.
        @Test(arguments: Read.allCases)
        func aFileInTwoFoldersListedInTurnKeepsBothRowsWithoutFurtherChecks(read: Read) async throws {
            let remoteInterface = server(pagination: read == .paged)
            let talk = try add("talk", "Talk", to: remoteInterface.rootItem, directory: true)
            try add("image", "20250825_174132.png", to: talk)
            try add("image", "20250825_174132.png", to: add("year", "2025", to: talk, directory: true))
            let firstListing = await self.read("/Talk", from: remoteInterface)
            let inTalk = try #require(mounts(of: "image")["/Talk/20250825_174132.png"])
            let secondListing = await self.read("/Talk/2025", from: remoteInterface)
            let inYear = try #require(mounts(of: "image")["/Talk/2025/20250825_174132.png"])
            let discovered = [StoredRow(itemIdentifier: inYear, path: "/Talk/2025/20250825_174132.png"), StoredRow(itemIdentifier: inTalk, path: "/Talk/20250825_174132.png")]
            #expect(isMinted(inTalk) && isMinted(inYear))
            #expect(inTalk != inYear)
            #expect(try rows(of: "image") == discovered)
            #expect(try reported(firstListing, of: "image") == Reported(created: [inTalk]))
            #expect(try reported(secondListing, of: "image") == Reported(created: [inYear]))
            let recorder = EnumeratePathRecorder()
            recorder.record(on: remoteInterface)
            let paths = ["/Talk", "/Talk/2025", "/Talk", "/Talk/2025", "/Talk", "/Talk/2025"]

            for path in paths {
                let result = await self.read(path, through: read, from: remoteInterface)

                #expect(result.error == nil)
                #expect(listed(result, of: "image") == [path == "/Talk" ? inTalk : inYear], "Each listing returns the mount at its own path.")
                if read == .depthOne {
                    #expect(try reported(result, of: "image") == Reported(), "Neither mount is reported as created, moved or deleted.")
                }
                #expect(try rows(of: "image") == discovered, "Exactly the two rows stay, each at its own path.")
            }

            #expect(recorder.paths == paths.map { filesUrl + $0 }, "Only the listings themselves are read.")
        }

        /// A failed check of the stored location moves the row when the server reports that location missing or not readable for the account. A server failure leaves the listed location to the next listing.
        @Test(arguments: [404, 403, 500], Read.allCases)
        func aFailedCheckMovesTheRowOnlyWhenTheStoredLocationIsMissing(statusCode: Int, read: Read) async throws {
            let remoteInterface = try serverSharingOneFileIntoTwoFolders(pagination: read == .paged)
            _ = await self.read("/a", from: remoteInterface)
            let first = try #require(mounts(of: "shared")["/a/shared.png"])
            remoteInterface.enumerateErrorBySuffix = ["/a/shared.png": NKError(statusCode: statusCode, fallbackDescription: "Failed check")]

            let result = await self.read("/b", through: read, from: remoteInterface)

            #expect(result.error == nil)
            if statusCode < 500 {
                #expect(try mounts(of: "shared") == ["/b/shared.png": first], "A stored location the server reports missing is a move.")
                #expect(listed(result, of: "shared") == [first])
                #expect(result.changes?.hasDeferredRemoteChanges != true)
            } else {
                #expect(try rows(of: "shared") == [StoredRow(itemIdentifier: first, path: "/a/shared.png")], "A transient failure neither moves the row nor mints one.")
                #expect(listed(result, of: "shared")?.isEmpty == true, "The listed location is left to the next listing.")
                #expect(result.changes?.hasDeferredRemoteChanges == true)
                if read == .depthOne {
                    #expect(try reported(result, of: "shared") == Reported())
                }
            }

            remoteInterface.enumerateErrorBySuffix = [:]
            let relisted = await self.read("/b", through: read, from: remoteInterface)
            _ = await self.read("/a", from: remoteInterface)
            let healed = try mounts(of: "shared")

            #expect(relisted.error == nil)
            #expect(relisted.changes?.hasDeferredRemoteChanges != true)
            #expect(healed.count == 2, "Both mounts have rows once their stored locations can be read.")
            let original = statusCode < 500 ? "/b/shared.png" : "/a/shared.png"
            let minted = try #require(healed[statusCode < 500 ? "/a/shared.png" : "/b/shared.png"])
            #expect(healed[original] == first)
            #expect(isMinted(minted) && minted != first)
            if statusCode >= 500 {
                #expect(listed(relisted, of: "shared") == [minted])
                if read == .depthOne {
                    #expect(try reported(relisted, of: "shared") == Reported(created: [minted]))
                }
            }
        }

        @Test func aFileReadOnItsOwnWhileAnotherRowOfItCannotBeCheckedIsReadAgain() async throws {
            let remoteInterface = try serverSharingOneFileIntoTwoFolders()
            _ = await read("/a", from: remoteInterface)
            let first = try #require(mounts(of: "shared")["/a/shared.png"])
            remoteInterface.enumerateErrorBySuffix = ["/a/shared.png": NKError(statusCode: 500, fallbackDescription: "Failed check")]

            let result = await read("/b/shared.png", depth: .target, from: remoteInterface)

            #expect(result.error == .staleRemoteRead)
            #expect(try rows(of: "shared") == [StoredRow(itemIdentifier: first, path: "/a/shared.png")])

            remoteInterface.enumerateErrorBySuffix = [:]
            let retried = await read("/b/shared.png", depth: .target, from: remoteInterface)

            #expect(retried.error == nil)
            let second = try #require(mounts(of: "shared")["/b/shared.png"])
            #expect(isMinted(second) && second != first)
            #expect(retried.metadatas?.map(\.itemIdentifier) == [second])
        }

        /// A complete listing shows the old name of a file renamed in the folder listed gone, so the file keeps its row without a decision on another mount whose check fails.
        @Test func aFileRenamedInTheListedFolderKeepsItsRowWhileAnotherMountCannotBeChecked() async throws {
            let remoteInterface = server()
            let folder = try add("folder", "folder", to: remoteInterface.rootItem, directory: true)
            try add("p", "p.txt", to: folder)
            try add("p", "p.txt", to: add("other", "other", to: remoteInterface.rootItem, directory: true))
            _ = await read("/folder", from: remoteInterface)
            _ = await read("/other", from: remoteInterface)
            let stored = try mounts(of: "p")
            let inFolder = try #require(stored["/folder/p.txt"])
            let inOther = try #require(stored["/other/p.txt"])
            folder.children.removeAll()
            try add("p", "p-renamed.txt", to: folder)
            remoteInterface.enumerateErrorBySuffix = ["/other/p.txt": NKError(statusCode: 500, fallbackDescription: "Failed check")]

            let result = await read("/folder", from: remoteInterface)

            #expect(result.error == nil)
            #expect(try mounts(of: "p") == ["/folder/p-renamed.txt": inFolder, "/other/p.txt": inOther])
            #expect(try reported(result, of: "p") == Reported(updated: [inFolder]))
            #expect(result.changes?.hasDeferredRemoteChanges == false)
        }

        @Test(arguments: [false, true])
        func aFileReadOnItsOwnAtASecondPathDoesNotTakeTheRowOfTheFirst(withChildren: Bool) async throws {
            let remoteInterface = try serverSharingOneFileIntoTwoFolders()
            _ = await read("/a", from: remoteInterface)
            let first = try #require(mounts(of: "shared")["/a/shared.png"])

            let result = await read("/b/shared.png", depth: withChildren ? .targetAndDirectChildren : .target, from: remoteInterface)

            #expect(result.error == nil)
            let stored = try mounts(of: "shared")
            #expect(stored["/a/shared.png"] == first)
            let second = try #require(stored["/b/shared.png"])
            #expect(second != first)
            #expect(result.metadatas?.map(\.itemIdentifier) == [second])
        }

        /// Two items renamed in the folder listed keep their identifiers. A complete listing shows that their old names are gone without further reads, and a listing in pages reads each old name on its own instead of listing the folder again.
        @Test(arguments: Read.allCases)
        func itemsRenamedInTheListedFolderKeepTheirIdentifiers(read: Read) async throws {
            let remoteInterface = server(pagination: read == .paged)
            let folder = try add("folder", "folder", to: remoteInterface.rootItem, directory: true)
            try add("p", "p.txt", to: folder)
            try add("q", "q.txt", to: folder)
            _ = await self.read("/folder", from: remoteInterface)
            let p = try #require(mounts(of: "p")["/folder/p.txt"])
            let q = try #require(mounts(of: "q")["/folder/q.txt"])
            folder.children.removeAll()
            try add("p", "p-renamed.txt", to: folder)
            try add("q", "q-renamed.txt", to: folder)
            let recorder = EnumeratePathRecorder()
            recorder.record(on: remoteInterface)

            let result = await self.read("/folder", through: read, from: remoteInterface)

            #expect(result.error == nil)
            #expect(try mounts(of: "p") == ["/folder/p-renamed.txt": p])
            #expect(try mounts(of: "q") == ["/folder/q-renamed.txt": q])
            if read == .depthOne {
                #expect(result.changes?.deleted.isEmpty == true)
                #expect(recorder.paths == [filesUrl + "/folder"])
            } else {
                #expect(recorder.paths.count == 3)
                #expect(recorder.paths.first == filesUrl + "/folder")
                #expect(Set(recorder.paths.dropFirst()) == [filesUrl + "/folder/p.txt", filesUrl + "/folder/q.txt"])
            }
        }

        @Test func twoMountsInOneFolderKeepTheirOwnLocalState() async throws {
            let remoteInterface = server()
            let folder = try add("folder", "folder", to: remoteInterface.rootItem, directory: true)
            try add("shared", "x.png", to: folder)
            try add("shared", "y.png", to: folder)
            _ = await read("/folder", from: remoteInterface)
            let stored = try mounts(of: "shared")
            let x = try #require(stored["/folder/x.png"])
            let y = try #require(stored["/folder/y.png"])
            try set("downloaded", of: y)

            let listing = try #require(await read("/folder", from: remoteInterface).metadatas)
            let handedOver = await manager.perform { Enumerator.storedRows(for: listing, dbManager: $0) }

            let handedX = try #require(handedOver.first { $0.fileName == "x.png" })
            let handedY = try #require(handedOver.first { $0.fileName == "y.png" })
            #expect(handedX.itemIdentifier == x)
            #expect(handedY.itemIdentifier == y)
            #expect(!handedX.downloaded)
            #expect(handedY.downloaded)
        }

        @Test func aFolderReadAtOneMountReportsTheLocalStateOfThatMount() async throws {
            let remoteInterface = server()
            try add("folder", "F", to: add("a", "a", to: remoteInterface.rootItem, directory: true), directory: true)
            try add("folder", "F", to: add("b", "b", to: remoteInterface.rootItem, directory: true), directory: true)
            _ = await read("/a", from: remoteInterface)
            _ = await read("/b", from: remoteInterface)
            let stored = try mounts(of: "folder")
            try set("keepDownloaded", of: #require(stored["/a/F"]))

            let result = await read("/b/F", from: remoteInterface)

            #expect(result.error == nil)
            let listedFolder = try #require(result.metadatas?.first)
            #expect(listedFolder.itemIdentifier == stored["/b/F"])
            #expect(!listedFolder.keepDownloaded, "The pin of the other mount does not apply here.")
        }

        /// `shared.png` stored at both mounts, then unshared from `/b` on the server.
        private func serverUnsharingTheSecondMount(pagination: Bool = false) async throws -> (remoteInterface: MockRemoteInterface, first: String, second: String) {
            let remoteInterface = try serverSharingOneFileIntoTwoFolders(pagination: pagination)
            _ = await read("/a", from: remoteInterface)
            _ = await read("/b", from: remoteInterface)
            let stored = try mounts(of: "shared")
            let first = try #require(stored["/a/shared.png"])
            let second = try #require(stored["/b/shared.png"])
            let b = try #require(remoteInterface.rootItem?.children.first { $0.identifier == "b" })
            b.children.removeAll()
            return (remoteInterface, first, second)
        }

        @Test func anUnsharedMountIsTheOnlyRowTheListingDeletes() async throws {
            let (remoteInterface, first, second) = try await serverUnsharingTheSecondMount()

            let result = await read("/b", from: remoteInterface)

            #expect(result.error == nil)
            #expect(try reported(result, of: "shared") == Reported(deleted: [second]))
            #expect(try rows(of: "shared") == [StoredRow(itemIdentifier: first, path: "/a/shared.png"), StoredRow(itemIdentifier: second, path: "/b/shared.png", deleted: true)])

            let relisted = await read("/a", from: remoteInterface)

            #expect(try reported(relisted, of: "shared") == Reported(), "The other mount is neither moved nor deleted.")
            #expect(try mounts(of: "shared") == ["/a/shared.png": first])
        }

        /// The tombstone of a mount shared again is the row of its location, so the listing does not check the other mount.
        @Test func aListedLocationHoldingATombstoneOfItsItemMakesNoStoredPathRead() async throws {
            let (remoteInterface, first, second) = try await serverUnsharingTheSecondMount()
            _ = await read("/b", from: remoteInterface)
            try add("shared", "shared.png", to: remoteInterface.rootItem?.children.first { $0.identifier == "b" })
            let recorder = EnumeratePathRecorder()
            recorder.record(on: remoteInterface)

            let result = await read("/b", from: remoteInterface)

            #expect(result.error == nil)
            #expect(recorder.paths == [filesUrl + "/b"])
            let stored = try rows(of: "shared")
            #expect(stored.map(\.itemIdentifier) == [first, second], "No row is minted and none moves.")
            #expect(stored.map(\.path) == ["/a/shared.png", "/b/shared.png"])
        }

        @Test func anUnsharedMountIsTheOnlyItemReportedDeletedToTheSystem() async throws {
            let (remoteInterface, first, second) = try await serverUnsharingTheSecondMount()
            let folder = try #require(mounts(of: "b")["/b"])
            let observer = try MockChangeObserver(enumerator: Enumerator(enumeratedItemIdentifier: NSFileProviderItemIdentifier(folder), account: account, remoteInterface: remoteInterface, dbManager: manager, log: log))

            try await observer.enumerateChanges()

            #expect(observer.deletedItemIdentifiers.map(\.rawValue) == [second])
            #expect(!observer.changedItems.contains { $0.itemIdentifier.rawValue == first })
            #expect(try mounts(of: "shared") == ["/a/shared.png": first])
        }

        @Test func aPaginatedListingDeletesOnlyTheUnsharedMount() async throws {
            let (remoteInterface, first, second) = try await serverUnsharingTheSecondMount(pagination: true)
            remoteInterface.capabilities = remoteInterface.capabilities.replacingOccurrences(of: ##""major": 28"##, with: ##""major": 33"##)
            let folder = try #require(mounts(of: "b")["/b"])
            let observer = try MockEnumerationObserver(enumerator: Enumerator(enumeratedItemIdentifier: NSFileProviderItemIdentifier(folder), account: account, remoteInterface: remoteInterface, dbManager: manager, pageSize: 5, log: log))

            try await observer.enumerateItems()

            #expect(observer.items.isEmpty)
            #expect(try rows(of: "shared") == [StoredRow(itemIdentifier: first, path: "/a/shared.png"), StoredRow(itemIdentifier: second, path: "/b/shared.png", deleted: true)])
        }

        /// The folder `F` with `c.txt` and the folder `sub`, shared into both `/a` and `/b`.
        @Test(arguments: Read.allCases)
        func eachMountOfAFolderGetsChildrenOfItsOwn(read: Read) async throws {
            let remoteInterface = server(pagination: read == .paged)
            for parent in ["a", "b"] {
                let mount = try add("folder", "F", to: add(parent, parent, to: remoteInterface.rootItem, directory: true), directory: true)
                try add("file", "c.txt", to: mount)
                try add("subfolder", "sub", to: mount, directory: true)
            }
            _ = await self.read("/a", from: remoteInterface)
            _ = await self.read("/b", from: remoteInterface)
            let folders = try mounts(of: "folder")
            let inA = try #require(folders["/a/F"])
            let inB = try #require(folders["/b/F"])
            #expect(inA != inB)
            _ = await self.read("/a/F", through: read, from: remoteInterface)
            let inBListing = await self.read("/b/F", through: read, from: remoteInterface)

            for (ocId, name) in ["file": "c.txt", "subfolder": "sub"] {
                let children = try rows(of: ocId)
                #expect(children.map(\.path) == ["/a/F/" + name, "/b/F/" + name])
                #expect(children.allSatisfy { !$0.deleted })
                #expect(Set(children.map(\.itemIdentifier)).count == 2)
                #expect(children.allSatisfy { isMinted($0.itemIdentifier) })
                for child in children {
                    let metadata = try #require(manager.itemMetadata(NSFileProviderItemIdentifier(child.itemIdentifier)))
                    #expect(manager.parentItemIdentifierFromMetadata(metadata)?.rawValue == (child.path.hasPrefix("/a/") ? inA : inB), "A child belongs to the mount it is listed in.")
                }
                if read == .depthOne {
                    #expect(try reported(inBListing, of: ocId) == Reported(created: [#require(children.last).itemIdentifier]))
                }
            }

            let all = ["folder", "file", "subfolder"]
            let stable = try all.map { try rows(of: $0) }
            for path in ["/a/F", "/b/F", "/a", "/b"] {
                let result = await self.read(path, through: read, from: remoteInterface)
                #expect(result.error == nil)
                if read == .depthOne {
                    #expect(try all.map { try reported(result, of: $0) } == Array(repeating: Reported(), count: all.count))
                }
            }
            #expect(try all.map { try rows(of: $0) } == stable)
        }

        /// A domain identified by `ocId` keeps a folder listed at a second path at its stored path and leaves it out of the listing.
        @Test(arguments: Read.allCases)
        func aDomainIdentifiedByOcIdKeepsOneRowForAFolderAtASecondPath(read: Read) async throws {
            let manager = DatabaseTestSuites.makeManager(account: account)
            let remoteInterface = server(pagination: read == .paged)
            try add("folder", "F", to: add("a", "a", to: remoteInterface.rootItem, directory: true), directory: true)
            try add("folder", "F", to: add("b", "b", to: remoteInterface.rootItem, directory: true), directory: true)
            _ = await self.read("/a", from: remoteInterface, in: manager)

            let result = await self.read("/b", through: read, from: remoteInterface, in: manager)

            #expect(result.error == nil)
            #expect(try rows(of: "folder", in: manager) == [StoredRow(itemIdentifier: "folder", path: "/a/F")])
            #expect(try rows(of: "b", in: manager).map(\.itemIdentifier) == ["b"])
            #expect(listed(result, of: "folder")?.isEmpty == true, "The second mount is left out of the listing.")
            if read == .depthOne {
                #expect(try reported(result, of: "folder") == Reported())
            }
        }

        /// A domain identified by `ocId` keeps one row per item and checks only folders, as before.
        @Test func aDomainIdentifiedByOcIdDoesNotCheckAFileListedAtASecondPath() async throws {
            let manager = DatabaseTestSuites.makeManager(account: account)
            let remoteInterface = try serverSharingOneFileIntoTwoFolders()
            _ = await read("/a", from: remoteInterface, in: manager)
            let recorder = EnumeratePathRecorder()
            recorder.record(on: remoteInterface)

            _ = await read("/b", from: remoteInterface, in: manager)

            #expect(recorder.paths == [filesUrl + "/b"])
            #expect(try mounts(of: "shared", in: manager).values.allSatisfy { $0 == "shared" })
            #expect(try mounts(of: "shared", in: manager).count == 1)
        }
    }
}
