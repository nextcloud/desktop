//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import TestInterface
import XCTest

/// The system knows a bundle which this client transfers as one unit as one item, so what lies inside it must never reach the system as an item of its own.
final class PackageContentsVisibilityTests: NextcloudFileProviderKitTestCase {
    static let account = Account(user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd")

    var rootItem: MockRemoteItem!
    var dbManager: FilesDatabaseManager!

    override func setUp() {
        super.setUp()
        rootItem = MockRemoteItem.rootItem(account: Self.account)
        dbManager = try! FilesDatabaseManager(
            account: Self.account,
            databaseDirectory: makeDatabaseDirectory(),
            fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"),
            log: FileProviderLogMock()
        )
    }

    private func row(_ ocId: String, _ fileName: String, in relativeFolder: String = "", directory: Bool = false, downloaded: Bool = false) -> SendableItemMetadata {
        var metadata = SendableItemMetadata(ocId: ocId, fileName: fileName, account: Self.account)
        metadata.serverUrl = relativeFolder.isEmpty ? Self.account.davFilesUrl : Self.account.davFilesUrl + "/" + relativeFolder
        metadata.directory = directory
        // The server lists folders with this type, which lets their name declare a package.
        metadata.contentType = directory ? "httpd/unix-directory" : ""
        metadata.downloaded = downloaded
        return metadata
    }

    /// Marks a folder as a bundle this client transfers as one unit, as a creation, change or download of the bundle does.
    private func recordBundle(_ ocId: String) {
        dbManager.setBundleSyncBaseEntry(ocId: ocId, path: "", entry: ("etag", true, FilesDatabaseManager.bundleBaseTrusted, 0))
    }

    func testInsidePackageMeansInsideABundleTransferredAsOneUnit() {
        dbManager.addItemMetadata(row("package", "Report.rtfd", in: "Projects", directory: true))
        dbManager.addItemMetadata(row("folder-synced-item-by-item", "Example.rtfd", directory: true))
        recordBundle("package")
        let isInsidePackage = dbManager.insidePackageTest()

        XCTAssertFalse(isInsidePackage(row("package", "Report.rtfd", in: "Projects", directory: true)), "The package itself is an item")
        XCTAssertTrue(isInsidePackage(row("inner", "TXT.rtf", in: "Projects/Report.rtfd")))
        XCTAssertTrue(isInsidePackage(row("deep", "clip.mov", in: "Projects/Report.rtfd/Media")))
        XCTAssertFalse(isInsidePackage(row("sibling", "Report.rtfd.txt", in: "Projects")), "A name which only starts like the package is outside it")
        XCTAssertFalse(isInsidePackage(row("neighbour", "notes.txt", in: "Projects/Report.rtfdx")))
        XCTAssertFalse(isInsidePackage(row("child", "TXT.rtf", in: "Example.rtfd")), "A folder synchronized item by item keeps its contents as items, whatever its name")
    }

    func testEnumerationReportsThePackageButNotWhatLiesInsideIt() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let package = row("package", "Report.rtfd", directory: true)
        let innerFolder = row("inner-folder", "Media", in: "Report.rtfd", directory: true)
        let innerFile = row("inner-file", "clip.mov", in: "Report.rtfd/Media")
        dbManager.addItemMetadata(package)
        dbManager.addItemMetadata(innerFolder)
        dbManager.addItemMetadata(innerFile)
        recordBundle("package")

        let items = try await [package, innerFolder, innerFile].toFileProviderItems(account: Self.account, remoteInterface: remoteInterface, dbManager: dbManager, log: FileProviderLogMock())

        XCTAssertEqual(items.map(\.itemIdentifier.rawValue), ["package"])
    }

    /// A change inside a package reaches the system as a deletion, so an item the system knew before it moved into the package does not stay at its old place.
    func testChangeBatchReportsChangesInsideAPackageAsDeletions() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let enumerator = try Enumerator(enumeratedItemIdentifier: .workingSet, account: Self.account, remoteInterface: remoteInterface, dbManager: dbManager, log: FileProviderLogMock())
        let observer = MockChangeObserver(enumerator: enumerator)
        let package = row("package", "Report.rtfd", directory: true)
        dbManager.addItemMetadata(package)
        recordBundle("package")
        // A row moved into the package stays live, so it must not go through the check which leaves out deletions of live rows.
        let movedIn = row("moved-in", "notes.txt", in: "Report.rtfd")
        dbManager.addItemMetadata(movedIn)
        var innerFile = row("inner-file", "TXT.rtf", in: "Report.rtfd")
        innerFile.deleted = true
        dbManager.addItemMetadata(innerFile)
        let finished = expectation(description: "The batch is finished.")
        observer.beforeFinishEnumeratingChanges = { finished.fulfill() }

        enumerator.completeChangesBatch(
            observer,
            updated: [package, movedIn],
            deleted: [innerFile],
            anchor: NSFileProviderSyncAnchor(Data("1".utf8)),
            moreComing: false,
            acknowledgement: nil,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: dbManager
        )

        await fulfillment(of: [finished], timeout: 5)
        XCTAssertEqual(Set(observer.deletedItemIdentifiers.map(\.rawValue)), ["inner-file", "moved-in"])
    }

    /// A change buffered before its item moved into a package is reported where the item is now: inside the package, so as a deletion.
    func testChangeBatchReportsAnItemMovedIntoAPackageSinceItsChangeAsDeletion() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let enumerator = try Enumerator(enumeratedItemIdentifier: .workingSet, account: Self.account, remoteInterface: remoteInterface, dbManager: dbManager, log: FileProviderLogMock())
        let observer = MockChangeObserver(enumerator: enumerator)
        let package = row("package", "Report.rtfd", directory: true)
        dbManager.addItemMetadata(package)
        recordBundle("package")
        let bufferedBeforeMove = row("moved-in", "notes.txt")
        dbManager.addItemMetadata(row("moved-in", "notes.txt", in: "Report.rtfd"))
        let finished = expectation(description: "The batch is finished.")
        observer.beforeFinishEnumeratingChanges = { finished.fulfill() }

        enumerator.completeChangesBatch(
            observer,
            updated: [bufferedBeforeMove],
            deleted: [],
            anchor: NSFileProviderSyncAnchor(Data("1".utf8)),
            moreComing: false,
            acknowledgement: nil,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: dbManager
        )

        await fulfillment(of: [finished], timeout: 5)
        XCTAssertEqual(observer.deletedItemIdentifiers.map(\.rawValue), ["moved-in"])
        XCTAssertTrue(observer.changedItems.isEmpty)
    }

    /// A file downloaded as part of a package refreshes the folders above the package, not the folders inside it, which the system does not know.
    func testAncestorsOfAFileInsideAPackageSkipTheFoldersInsideIt() {
        dbManager.addItemMetadata(row("projects", "Projects", directory: true))
        dbManager.addItemMetadata(row("package", "Report.rtfd", in: "Projects", directory: true))
        dbManager.addItemMetadata(row("inner-folder", "Media", in: "Projects/Report.rtfd", directory: true))
        dbManager.addItemMetadata(row("inner-file", "clip.mov", in: "Projects/Report.rtfd/Media", downloaded: true))
        recordBundle("package")

        XCTAssertEqual(
            dbManager.ancestorContainerIdentifiers(ofFileItemsWithOcIds: ["inner-file"]),
            [NSFileProviderItemIdentifier("package"), NSFileProviderItemIdentifier("projects"), .rootContainer]
        )
    }

    /// Removing the downloads of a folder evicts the files and packages the system knows, never what lies inside a package.
    func testEvictableDescendantsAreFilesAndPackages() throws {
        dbManager.addItemMetadata(row("projects", "Projects", directory: true))
        dbManager.addItemMetadata(row("notes", "notes.txt", in: "Projects", downloaded: true))
        dbManager.addItemMetadata(row("package", "Report.rtfd", in: "Projects", directory: true, downloaded: true))
        dbManager.addItemMetadata(row("inner-file", "TXT.rtf", in: "Projects/Report.rtfd", downloaded: true))
        var pinned = row("pinned-package", "Pinned.rtfd", in: "Projects", directory: true, downloaded: true)
        pinned.keepDownloaded = true
        dbManager.addItemMetadata(pinned)
        dbManager.addItemMetadata(row("dataless-package", "Dataless.rtfd", in: "Projects", directory: true))
        dbManager.addItemMetadata(row("plain-folder", "Plain", in: "Projects", directory: true, downloaded: true))
        for package in ["package", "pinned-package", "dataless-package"] {
            recordBundle(package)
        }
        let folder = try XCTUnwrap(dbManager.directoryMetadata(ocId: "projects"))

        XCTAssertEqual(Set(dbManager.evictableDescendantFileIdentifiers(directoryMetadata: folder).map(\.rawValue)), ["notes", "package"])
        XCTAssertTrue(dbManager.hasEvictableDescendantFile(directoryMetadata: folder))
    }

    /// A folder whose only downloaded rows lie inside a package offers no removal of downloads, because the system holds nothing there to evict.
    func testDownloadsInsideAPackageDoNotOfferRemoval() throws {
        dbManager.addItemMetadata(row("projects", "Projects", directory: true))
        dbManager.addItemMetadata(row("package", "Report.rtfd", in: "Projects", directory: true))
        dbManager.addItemMetadata(row("inner-file", "TXT.rtf", in: "Projects/Report.rtfd", downloaded: true))
        recordBundle("package")
        let folder = try XCTUnwrap(dbManager.directoryMetadata(ocId: "projects"))

        XCTAssertFalse(dbManager.hasEvictableDescendantFile(directoryMetadata: folder))
    }

    /// A downloaded package offers "Remove download" like a file, not the folder action for its contents.
    func testDownloadedPackageOffersRemovalLikeAFile() {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let package = row("package", "Report.rtfd", directory: true, downloaded: true)
        dbManager.addItemMetadata(package)
        dbManager.addItemMetadata(row("inner-file", "TXT.rtf", in: "Report.rtfd", downloaded: true))
        recordBundle("package")

        let item = Item(metadata: package, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: dbManager)

        XCTAssertEqual(item.userInfo?["displayEvict"] as? Bool, true)
        XCTAssertEqual(item.userInfo?["displayEvictDescendants"] as? Bool, false)
    }

    /// An evicted package refreshes the folders above it like an evicted file, so their removal of downloads disappears with its last download.
    func testAncestorsOfAPackageAreRefreshed() {
        dbManager.addItemMetadata(row("projects", "Projects", directory: true))
        dbManager.addItemMetadata(row("package", "Report.rtfd", in: "Projects", directory: true))
        recordBundle("package")

        XCTAssertEqual(dbManager.ancestorContainerIdentifiers(ofFileItemsWithOcIds: ["package"]), [NSFileProviderItemIdentifier("projects"), .rootContainer])
    }

    /// A bundle renamed to a name which declares no package is a folder of items for the system again, so its contents count as items despite its recorded entries.
    func testRenamedBundleIsAFolderAgain() {
        let renamed = row("renamed", "Report", directory: true)
        dbManager.addItemMetadata(renamed)
        recordBundle("renamed")

        XCTAssertFalse(dbManager.insidePackageTest()(row("child", "TXT.rtf", in: "Report")))
        XCTAssertFalse(dbManager.isPackage(renamed))
    }

    /// A package the system lists as materialized counts as downloaded, also after a failed download cleared the flag, so it is offered for removal.
    func testMaterializedPackageCountsAsDownloaded() {
        var package = row("package", "Report.rtfd", directory: true)
        package.visitedDirectory = true
        dbManager.addItemMetadata(package)
        recordBundle("package")
        let observer = MaterializedEnumerationObserver(account: Self.account, dbManager: dbManager, log: FileProviderLogMock()) { _, _ in }

        observer.didEnumerate([MockFileProviderItem(identifier: .init("package"), filename: "Report.rtfd", isUploaded: true)])
        observer.finishEnumerating(upTo: nil)

        XCTAssertEqual(dbManager.itemMetadata(ocId: "package")?.downloaded, true)
    }

    /// Rows inside a package which come first in the lookup are passed over, so a folder still offers removal for a file listed after them.
    func testEvictableLookupPassesOverPackageContentsListedFirst() throws {
        dbManager.addItemMetadata(row("projects", "Projects", directory: true))
        dbManager.addItemMetadata(row("package", "A.rtfd", in: "Projects", directory: true))
        dbManager.addItemMetadata(row("inner-file", "TXT.rtf", in: "Projects/A.rtfd", downloaded: true))
        dbManager.addItemMetadata(row("zeta", "Zeta", in: "Projects", directory: true))
        dbManager.addItemMetadata(row("notes", "notes.txt", in: "Projects/Zeta", downloaded: true))
        recordBundle("package")
        let folder = try XCTUnwrap(dbManager.directoryMetadata(ocId: "projects"))

        XCTAssertEqual(dbManager.evictableDescendantFileIdentifiers(directoryMetadata: folder, limit: 1).map(\.rawValue), ["notes"])
    }
}
