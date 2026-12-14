//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import Testing
@testable import TestInterface

///
/// Coverage for items the system offers again with `.mayAlreadyExist` after a reimport, matched to the item at their path.
///
@Suite("Reimport matching")
struct ItemReimportMatchingTests {
    static let serverDate = Date(timeIntervalSince1970: 1_700_000_000)
    static let serverContents = Data("server contents".utf8)

    let account = DatabaseTestSuites.isolatedAccount()
    let manager: FilesDatabaseManager
    let remoteInterface: MockRemoteInterface

    init() {
        manager = DatabaseTestSuites.makeManager(account: account, identifierScheme: .uuid)
        remoteInterface = MockRemoteInterface(account: account, rootItem: MockRemoteItem.rootItem(account: account))
    }

    @discardableResult
    private func addToServer(_ ocId: String, _ name: String, to parent: MockRemoteItem? = nil, directory: Bool = false) throws -> MockRemoteItem {
        let parent = try #require(parent ?? remoteInterface.rootItem)
        let item = MockRemoteItem(
            identifier: ocId,
            name: name,
            remotePath: parent.remotePath + "/" + name,
            directory: directory,
            creationDate: Self.serverDate,
            modificationDate: Self.serverDate,
            data: directory ? nil : Self.serverContents,
            account: account.ncKitAccount,
            username: account.username,
            userId: account.id,
            serverUrl: account.serverUrl
        )
        item.parent = parent
        parent.children.append(item)
        return item
    }

    /// An item as the system offers it during a reimport, under an identifier of its own.
    private func template(_ name: String, directory: Bool = false, parent: NSFileProviderItemIdentifier = .rootContainer, modified: Date = serverDate, in manager: FilesDatabaseManager? = nil) -> Item {
        var metadata = SendableItemMetadata(ocId: "system-\(UUID().uuidString)", fileName: name, account: account)
        metadata.directory = directory
        metadata.classFile = directory ? NKTypeClassFile.directory.rawValue : NKTypeClassFile.document.rawValue
        metadata.date = modified
        metadata.size = directory ? 0 : Int64(Self.serverContents.count)
        return Item(metadata: metadata, parentItemIdentifier: parent, account: account, remoteInterface: remoteInterface, dbManager: manager ?? self.manager)
    }

    /// A file on disk with the given contents, removed when the test ends.
    private func contents(_ data: Data = serverContents) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ItemReimportMatchingTests-\(UUID().uuidString)")
        try data.write(to: url)
        return url
    }

    private func reimport(_ template: NSFileProviderItem, contents url: URL? = nil, in manager: FilesDatabaseManager? = nil) async -> (item: Item?, error: Error?) {
        await Item.create(
            basedOn: template,
            contents: url,
            options: .mayAlreadyExist,
            account: account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: manager ?? self.manager,
            log: FileProviderLogMock()
        )
    }

    private func isMinted(_ identifier: NSFileProviderItemIdentifier?) -> Bool {
        identifier.flatMap { UUID(uuidString: $0.rawValue) } != nil
    }

    /// The item a collision error names, or `nil` when the error is no collision.
    private func collidingItem(_ error: Error?) -> Item? {
        guard let error = error as NSError?, error.domain == NSFileProviderErrorDomain, error.code == NSFileProviderError.filenameCollision.rawValue else {
            return nil
        }

        return error.userInfo[NSFileProviderErrorItemKey] as? Item
    }

    @Test func aFolderOnTheServerIsAdoptedWithoutCreatingIt() async throws {
        try addToServer("folder", "folder", directory: true)

        let (item, error) = await reimport(template("folder", directory: true))

        #expect(error == nil)
        #expect(item?.metadata.ocId == "folder")
        #expect(isMinted(item?.itemIdentifier))
        #expect(remoteInterface.rootItem?.children.count == 1, "The folder must not be created again.")
        #expect(try manager.itemMetadata(#require(item?.itemIdentifier))?.ocId == "folder")
    }

    @Test func aDatalessFileOnTheServerIsAdopted() async throws {
        try addToServer("file", "file.txt")

        let (item, error) = await reimport(template("file.txt"))

        #expect(error == nil)
        #expect(item?.metadata.ocId == "file")
        #expect(isMinted(item?.itemIdentifier))
        #expect(item?.isDownloaded == false)
        #expect(remoteInterface.uploadOperationCount == 0)
    }

    @Test func aStoredRowIsAdoptedWithoutReadingTheServer() async throws {
        var stored = DatabaseTestSuites.makeFile(ocId: "file", fileName: "file.txt", account: account)
        stored.itemIdentifier = "stored"
        try manager.insertForTesting(stored)

        let (item, error) = await reimport(template("file.txt"))

        #expect(error == nil)
        #expect(item?.itemIdentifier.rawValue == "stored")
        #expect(remoteInterface.readOperationCount == 0)
    }

    @Test func aDeletedRowIsNotAdopted() async throws {
        var stored = DatabaseTestSuites.makeFile(ocId: "file", fileName: "file.txt", account: account)
        stored.itemIdentifier = "tombstone"
        stored.deleted = true
        try manager.insertForTesting(stored)

        let (item, error) = await reimport(template("file.txt"))

        #expect(item == nil)
        #expect(error == nil, "The server does not have the file, so the dataless file is refused.")
        #expect(remoteInterface.readOperationCount == 1)
    }

    @Test func aMaterializedFileMatchingTheServerIsAdoptedWithoutUpload() async throws {
        try addToServer("file", "file.txt")
        let url = try contents()
        defer { try? FileManager.default.removeItem(at: url) }

        let (item, error) = await reimport(template("file.txt"), contents: url)

        #expect(error == nil)
        #expect(item?.metadata.ocId == "file")
        #expect(remoteInterface.uploadOperationCount == 0)
    }

    @Test func anAdoptedFileWithContentsIsStoredAsDownloaded() async throws {
        try addToServer("file", "file.txt")
        let url = try contents()
        defer { try? FileManager.default.removeItem(at: url) }

        let (item, error) = await reimport(template("file.txt"), contents: url)

        #expect(error == nil)
        let adopted = try #require(item)
        #expect(adopted.isDownloaded)
        #expect(manager.itemMetadata(adopted.itemIdentifier)?.downloaded == true)
    }

    @Test(arguments: [(0.0, true), (5.0, false)])
    func aTemplateWithoutAModificationDateIsMatchedByTheDateOnDisk(offset: TimeInterval, adopted: Bool) async throws {
        try addToServer("file", "file.txt")
        let url = try contents()
        defer { try? FileManager.default.removeItem(at: url) }
        try FileManager.default.setAttributes([.modificationDate: Self.serverDate.addingTimeInterval(offset)], ofItemAtPath: url.path)
        let template = MockFileProviderItem(identifier: NSFileProviderItemIdentifier("system-\(UUID().uuidString)"), filename: "file.txt", isUploaded: false)

        let (item, error) = await reimport(template, contents: url)

        #expect((item?.metadata.ocId == "file") == adopted)
        #expect((collidingItem(error)?.metadata.ocId == "file") == !adopted)
    }

    @Test(arguments: [(0.9, true), (-0.9, true), (1.0, false), (-1.0, false)])
    func aModificationDateIsMatchedWithinTheTolerance(offset: TimeInterval, adopted: Bool) async throws {
        try addToServer("file", "file.txt")
        let url = try contents()
        defer { try? FileManager.default.removeItem(at: url) }

        let (item, error) = await reimport(template("file.txt", modified: Self.serverDate.addingTimeInterval(offset)), contents: url)

        #expect((item?.metadata.ocId == "file") == adopted)
        #expect((collidingItem(error)?.metadata.ocId == "file") == !adopted)
        #expect(remoteInterface.uploadOperationCount == 0)
    }

    @Test func aMaterializedFileDifferingFromTheServerCollides() async throws {
        try addToServer("file", "file.txt")
        let url = try contents(Data("edited while the database was gone".utf8))
        defer { try? FileManager.default.removeItem(at: url) }

        let (item, error) = await reimport(template("file.txt"), contents: url)

        #expect(item == nil)
        let colliding = try #require(collidingItem(error))
        #expect(colliding.metadata.ocId == "file")
        #expect(isMinted(colliding.itemIdentifier))
        #expect(manager.itemMetadata(colliding.itemIdentifier)?.downloaded == false)
        #expect(remoteInterface.uploadOperationCount == 0)
    }

    @Test func aFileWhereTheServerHasAFolderCollides() async throws {
        try addToServer("folder", "thing", directory: true)

        let (item, error) = await reimport(template("thing"))

        #expect(item == nil)
        #expect(collidingItem(error)?.metadata.ocId == "folder")
    }

    @Test func aFolderWhereTheServerHasAFileCollides() async throws {
        try addToServer("file", "thing")

        let (item, error) = await reimport(template("thing", directory: true))

        #expect(item == nil)
        #expect(collidingItem(error)?.metadata.ocId == "file")
        #expect(remoteInterface.rootItem?.children.count == 1)
    }

    @Test func aDatalessFileMissingOnTheServerIsRefused() async {
        let (item, error) = await reimport(template("gone.txt"))

        #expect(item == nil)
        #expect(error == nil)
        #expect(remoteInterface.uploadOperationCount == 0)
    }

    @Test func aMaterializedFileMissingOnTheServerIsUploaded() async throws {
        let url = try contents()
        defer { try? FileManager.default.removeItem(at: url) }

        let (item, error) = await reimport(template("new.txt"), contents: url)

        #expect(error == nil)
        #expect(remoteInterface.uploadOperationCount == 1)
        #expect(isMinted(item?.itemIdentifier))
        #expect(remoteInterface.rootItem?.children.map(\.name) == ["new.txt"])
    }

    @Test func aFolderMissingOnTheServerIsCreated() async {
        let (item, error) = await reimport(template("new", directory: true))

        #expect(error == nil)
        #expect(isMinted(item?.itemIdentifier))
        #expect(remoteInterface.rootItem?.children.map(\.name) == ["new"])
    }

    @Test(arguments: [503, 500, 403])
    func aFailedLookupYieldsAnErrorNotARefusal(statusCode: Int) async {
        remoteInterface.enumerateErrorBySuffix["file.txt"] = NKError(statusCode: statusCode, fallbackDescription: "Failed")

        let (item, error) = await reimport(template("file.txt"))

        #expect(item == nil)
        #expect(error != nil)
        #expect(remoteInterface.uploadOperationCount == 0)
    }

    @Test func twoMountsOfOneFolderAreAdoptedAsTwoItems() async throws {
        let a = try addToServer("a", "a", directory: true)
        let b = try addToServer("b", "b", directory: true)
        try addToServer("shared", "shared", to: a, directory: true)
        try addToServer("shared", "shared", to: b, directory: true)
        let adoptedA = try #require(await reimport(template("a", directory: true)).item)
        let adoptedB = try #require(await reimport(template("b", directory: true)).item)

        let inA = await reimport(template("shared", directory: true, parent: adoptedA.itemIdentifier))
        let inB = await reimport(template("shared", directory: true, parent: adoptedB.itemIdentifier))

        #expect(inA.error == nil)
        #expect(inB.error == nil)
        let first = try #require(inA.item)
        let second = try #require(inB.item)
        #expect(first.metadata.ocId == "shared")
        #expect(second.metadata.ocId == "shared")
        #expect(first.itemIdentifier != second.itemIdentifier)
        #expect(isMinted(first.itemIdentifier) && isMinted(second.itemIdentifier))
        #expect(manager.itemMetadata(first.itemIdentifier)?.serverUrl == account.davFilesUrl + "/a")
        #expect(manager.itemMetadata(second.itemIdentifier)?.serverUrl == account.davFilesUrl + "/b")
    }

    @Test func anOcIdDomainCreatesAReimportedItemLikeAnyOther() async throws {
        let manager = DatabaseTestSuites.makeManager(account: account, identifierScheme: .ocId)
        try addToServer("folder", "folder", directory: true)

        let (item, error) = await reimport(template("folder", directory: true, in: manager), in: manager)

        #expect(error == nil)
        #expect(remoteInterface.rootItem?.children.count == 2, "The folder must be created rather than matched.")
        let created = try #require(item)
        #expect(created.itemIdentifier.rawValue == created.metadata.ocId)
    }

    @Test func anOcIdDomainDoesNotRefuseADatalessFileMissingOnTheServer() async {
        let manager = DatabaseTestSuites.makeManager(account: account, identifierScheme: .ocId)

        let (item, error) = await reimport(template("gone.txt", in: manager), in: manager)

        #expect(item != nil || error != nil, "Only a domain which mints its own identifiers refuses a reimported item.")
    }
}
