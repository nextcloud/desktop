//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import RealmSwift
import Testing

///
/// Coverage for the one-time import of a Realm database written before the switch to SQLite.
///
/// Serialized because Realm keeps process-wide caches per file.
///
@Suite("Realm store import", .serialized)
struct RealmStoreImporterTests {
    static let account = DatabaseTestSuites.account

    struct Fixture {
        let directory: URL
        let domain: NSFileProviderDomainIdentifier
        var realmURL: URL {
            directory.appendingPathComponent(domain.rawValue).appendingPathExtension("realm")
        }

        var sqliteURL: URL {
            directory.appendingPathComponent(domain.rawValue).appendingPathExtension(DatabaseSchema.fileExtension)
        }

        func openManager(account: Account = RealmStoreImporterTests.account) throws -> FilesDatabaseManager {
            try FilesDatabaseManager(account: account, databaseDirectory: directory, fileProviderDomainIdentifier: domain, log: FileProviderLogMock())
        }

        func exists(_ suffix: String = "") -> Bool {
            FileManager.default.fileExists(atPath: realmURL.path + suffix)
        }
    }

    static func makeFixture() -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RealmStoreImporterTests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return Fixture(directory: directory, domain: NSFileProviderDomainIdentifier("legacy-\(UUID().uuidString)"))
    }

    static let preciseSyncTime = Date(timeIntervalSinceReferenceDate: 790_000_000.123_456)

    /// Write a Realm file at the last Realm schema with one row in every table.
    static func writeLegacyStore(at fixture: Fixture, includeRows: Bool = true) throws {
        try autoreleasepool {
            let realm = try Realm(configuration: RealmStoreImporter.legacyConfiguration(fileURL: fixture.realmURL))
            defer { realm.invalidate() }

            guard includeRows else {
                return
            }

            try realm.write {
                var live = DatabaseTestSuites.makeFile(ocId: "live", fileName: "re\u{0301}sume\u{0301}.pdf", serverUrl: account.davFilesUrl + "/Docs")
                live.syncTime = preciseSyncTime
                live.tags = ["a", "b"]
                live.shareType = [0, 3]
                live.chunkUploadId = "upload-1"
                live.lockTime = Date(timeIntervalSinceReferenceDate: 790_000_001.5)
                live.downloaded = true
                live.keepDownloaded = true
                realm.add(LegacyRealmItemMetadata(value: live))

                var lock = DatabaseTestSuites.makeFile(
                    ocId: "lock",
                    fileName: ".~lock.document.odt#",
                    serverUrl: account.davFilesUrl + "/Docs"
                )
                lock.isLockFileOfLocalOrigin = true
                lock.path = lock.serverUrl + "/document.odt"
                realm.add(LegacyRealmItemMetadata(value: lock))

                var gone = DatabaseTestSuites.makeFile(ocId: "gone", fileName: "gone.txt")
                gone.deleted = true
                realm.add(LegacyRealmItemMetadata(value: gone))

                realm.add(LegacyRealmExcludedFromSyncItem(ocId: "excluded"))
                realm.add(LegacyRealmRemoteFileChunk(RemoteFileChunk(fileName: "2", size: 20, remoteChunkStoreFolderName: "upload-1")))
                realm.add(LegacyRealmRemoteFileChunk(RemoteFileChunk(fileName: "1", size: 10, remoteChunkStoreFolderName: "upload-1")))
                // Realm never had a key for chunks, so a duplicate pair can exist on disk.
                realm.add(LegacyRealmRemoteFileChunk(RemoteFileChunk(fileName: "1", size: 10, remoteChunkStoreFolderName: "upload-1")))
                realm.add(LegacyRealmPendingChunkUploadCleanup(uploadIdentifier: "cleanup-1"))
                realm.add(LegacyRealmChangeDeliverySession(sessionId: "session", containerKey: "container", currentAnchorKey: "anchor", finalAnchorRawValue: Data([7]), incomplete: true, hardRemoveDeleted: true))
                for sequence in [2, 0, 1] {
                    let data = sequence == 1 ? try JSONEncoder().encode(lock) : Data([UInt8(sequence)])
                    realm.add(LegacyRealmChangeDeliveryItem(sessionId: "session", sequence: sequence, metadataData: data, deleted: sequence == 2))
                }
            }
        }
    }

    @Test func legacyClassesKeepTheirOnDiskNames() {
        #expect(LegacyRealmItemMetadata.className() == "RealmItemMetadata")
        #expect(LegacyRealmExcludedFromSyncItem.className() == "RealmExcludedFromSyncItem")
        #expect(LegacyRealmRemoteFileChunk.className() == "RemoteFileChunk")
        #expect(LegacyRealmPendingChunkUploadCleanup.className() == "RealmPendingChunkUploadCleanup")
        #expect(LegacyRealmChangeDeliverySession.className() == "RealmChangeDeliverySession")
        #expect(LegacyRealmChangeDeliveryItem.className() == "RealmChangeDeliveryItem")
    }

    @Test func aFullDiskAndAHeldFileAreRecoverableOpenFailures() {
        #expect(RealmStoreImporter.isRecoverable(Realm.Error(.outOfDiskSpace)))
        #expect(RealmStoreImporter.isRecoverable(Realm.Error(.incompatibleSession)))
        #expect(RealmStoreImporter.isRecoverable(Realm.Error(.unsupportedFileFormatVersion)) == false)
        #expect(RealmStoreImporter.isRecoverable(NSError(domain: "test", code: 1)) == false)
    }

    @Test func everyTableIsImportedAndTheRealmFilesAreRemoved() throws {
        let fixture = Self.makeFixture()
        try Self.writeLegacyStore(at: fixture)
        #expect(fixture.exists(".lock"))

        let manager = try fixture.openManager()

        let live = try #require(manager.itemMetadata(ocId: "live"))
        #expect(live.fileName == "re\u{0301}sume\u{0301}.pdf")
        #expect(live.syncTime == Self.preciseSyncTime)
        #expect(live.lockTime == Date(timeIntervalSinceReferenceDate: 790_000_001.5))
        #expect(live.tags == ["a", "b"])
        #expect(live.shareType == [0, 3])
        #expect(manager.normalizedLocationForTesting(ocId: "live")?.fileName == "résumé.pdf".precomposedStringWithCanonicalMapping)
        #expect(manager.itemMetadata(ocId: "gone")?.deleted == true)
        #expect(manager.isItemExcludedFromSync(ocId: "excluded"))
        #expect(manager.remoteFileChunks(uploadId: "upload-1")?.map(\.fileName) == ["1", "2"])
        #expect(manager.pendingChunkUploadCleanupIdentifiers() == ["cleanup-1"])
        #expect(try manager.writer.read { db in try PendingCreateUploadRecord.fetchCount(db) } == 0)
        let session = try #require(try manager.changeDeliverySession(sessionId: "session"))
        #expect(session.containerKey == "container")
        #expect(session.incomplete)
        #expect(session.hardRemoveDeleted)
        #expect(session.finalAnchorRawValue == Data([7]))
        #expect(manager.changeDeliveryItems(sessionId: "session", fromSequence: 0, limit: 10)?.map(\.sequence) == [0, 1, 2])
        #expect(manager.changeDeliveryItems(sessionId: "session", fromSequence: 2, limit: 10)?.first?.deleted == true)
        let queuedLock = try #require(manager.changeDeliveryItems(sessionId: "session", fromSequence: 1, limit: 1)?.first)
        let queuedMetadata = try JSONDecoder().decode(SendableItemMetadata.self, from: queuedLock.metadataData)
        #expect(queuedMetadata.path == "files:/Docs/")

        #expect(FileManager.default.fileExists(atPath: fixture.sqliteURL.path))
        #expect(fixture.exists() == false)
        #expect(fixture.exists(".lock") == false)
        #expect(fixture.exists(".management") == false)
        #expect(fixture.exists(".note") == false)
        #expect(FileManager.default.fileExists(atPath: fixture.sqliteURL.path + RealmStoreImporter.stagingSuffix) == false)
    }

    @Test func importedItemsUseTheCurrentDAVBase() throws {
        let fixture = Self.makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try Self.writeLegacyStore(at: fixture)
        let currentAccount = Account(
            user: "new-login",
            id: "new-id",
            serverUrl: "https://new.example.com/cloud",
            password: "password"
        )

        let manager = try fixture.openManager(account: currentAccount)

        let live = try #require(manager.itemMetadata(ocId: "live"))
        let stored = try #require(try manager.storedDAVPathsForTesting(ocId: "live"))
        #expect(stored.serverUrl == "files:/Docs")
        #expect(live.serverUrl == currentAccount.davFilesUrl + "/Docs")
        #expect(live.account == currentAccount.ncKitAccount)
        #expect(live.downloaded)
        #expect(live.keepDownloaded)
        #expect(live.syncTime == Self.preciseSyncTime)

        let lock = try #require(manager.itemMetadata(ocId: "lock"))
        #expect(lock.path == "/cloud/remote.php/dav/files/new-id/Docs/")
        #expect(try manager.storedDAVPathsForTesting(ocId: lock.ocId)?.path == "files:/Docs/")
    }

    @Test(arguments: [true, false])
    func importedFileWithAnOlderParentPathNeedsAMatchingLegacyDirectory(sameLogin: Bool) throws {
        let fixture = Self.makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let previous = Self.account
        let current = Account(
            user: sameLogin ? previous.username : "another-login",
            id: "new-id",
            serverUrl: "https://new.example.com/cloud",
            password: "password"
        )
        var directory = DatabaseTestSuites.makeFile(ocId: "docs", fileName: "Docs", account: previous)
        directory.directory = true
        var edit = DatabaseTestSuites.makeFile(
            ocId: "edit",
            fileName: "revision.txt",
            serverUrl: directory.remotePath(),
            account: current
        )
        edit.status = Status.uploadError.rawValue
        edit.uploaded = false
        edit.downloaded = true
        edit.keepDownloaded = true

        try autoreleasepool {
            let realm = try Realm(configuration: RealmStoreImporter.legacyConfiguration(fileURL: fixture.realmURL))
            defer { realm.invalidate() }
            try realm.write {
                realm.add(LegacyRealmItemMetadata(value: directory))
                realm.add(LegacyRealmItemMetadata(value: edit))
            }
        }

        let manager = try fixture.openManager(account: current)
        let restoredDirectory = try #require(manager.directoryMetadata(ocId: directory.ocId))
        let restoredEdit = try #require(manager.itemMetadata(ocId: edit.ocId))
        #expect(restoredDirectory.remotePath() == current.davFilesUrl + "/Docs")
        #expect(restoredEdit.hasPendingUpload)
        #expect(restoredEdit.downloaded)
        #expect(restoredEdit.keepDownloaded)
        if sameLogin {
            #expect(restoredEdit.serverUrl == restoredDirectory.remotePath())
            #expect(try manager.storedDAVPathsForTesting(ocId: edit.ocId)?.serverUrl == "files:/Docs")
            #expect(manager.parentItemIdentifierFromMetadata(restoredEdit)?.rawValue == directory.ocId)
            #expect(manager.childItems(directoryMetadata: restoredDirectory).map(\.ocId) == [edit.ocId])
        } else {
            #expect(restoredEdit.serverUrl == edit.serverUrl)
            #expect(try manager.storedDAVPathsForTesting(ocId: edit.ocId)?.serverUrl == edit.serverUrl)
            #expect(manager.childItems(directoryMetadata: restoredDirectory).isEmpty)
        }
    }

    @Test func anOlderSchemaIsUpgradedByRealmBeforeTheCopy() throws {
        let fixture = Self.makeFixture()
        let nfdServerUrl = "https://example.com/pre\u{0302}t"
        let nfdFileName = "pre\u{0302}t.pdf"

        try autoreleasepool {
            let oldConfiguration = Realm.Configuration(
                fileURL: fixture.realmURL,
                schemaVersion: LegacyRealmSchemaVersion.addedIsLockFileOfLocalOriginToRealmItemMetadata.rawValue,
                objectTypes: [LegacyRealmItemMetadata.self, LegacyRealmRemoteFileChunk.self]
            )
            let oldRealm = try Realm(configuration: oldConfiguration)
            defer { oldRealm.invalidate() }
            try oldRealm.write {
                let metadata = LegacyRealmItemMetadata()
                metadata.ocId = "migration-item"
                metadata.account = Self.account.ncKitAccount
                metadata.serverUrl = nfdServerUrl
                metadata.fileName = nfdFileName
                oldRealm.add(metadata)
            }
        }

        let manager = try fixture.openManager()

        let migrated = try #require(manager.itemMetadata(ocId: "migration-item"))
        #expect(migrated.serverUrl == nfdServerUrl)
        let keys = try #require(manager.normalizedLocationForTesting(ocId: "migration-item"))
        #expect(keys.serverUrl == nfdServerUrl.precomposedStringWithCanonicalMapping)
        #expect(keys.fileName == nfdFileName.precomposedStringWithCanonicalMapping)
    }

    @Test func aRealmFileReplacesAnExistingDatabase() throws {
        let fixture = Self.makeFixture()
        let earlier = try fixture.openManager()
        earlier.addItemMetadata(DatabaseTestSuites.makeFile(ocId: "stale", fileName: "stale.txt"))
        #expect(earlier.itemMetadata(ocId: "stale") != nil)

        // An older build ran afterwards and left a Realm database behind: its content is the newer truth.
        try Self.writeLegacyStore(at: fixture)
        let manager = try fixture.openManager()

        #expect(manager.itemMetadata(ocId: "stale") == nil)
        #expect(manager.itemMetadata(ocId: "live") != nil)
        #expect(manager.storeIdentity != earlier.storeIdentity)
        #expect(fixture.exists() == false)
    }

    @Test func anUnreadableRealmFileIsSetAsideAndTheDatabaseStartsEmpty() throws {
        let fixture = Self.makeFixture()
        try Data((0 ..< 4096).map { _ in UInt8.random(in: 0 ... 255) }).write(to: fixture.realmURL)

        let manager = try fixture.openManager()

        #expect(fixture.exists() == false)
        #expect(fixture.exists(RealmStoreImporter.failedSuffix))
        #expect(FileManager.default.fileExists(atPath: fixture.sqliteURL.path + RealmStoreImporter.stagingSuffix) == false)
        #expect(manager.allItemMetadatasForTesting().isEmpty)
        manager.addItemMetadata(DatabaseTestSuites.makeFile(ocId: "fresh", fileName: "fresh.txt"))
        #expect(manager.itemMetadata(ocId: "fresh") != nil)
    }

    @Test func withoutARealmFileNothingIsImported() throws {
        let fixture = Self.makeFixture()

        #expect(RealmStoreImporter.importIfNeeded(realmURL: fixture.realmURL, sqliteURL: fixture.sqliteURL, logger: FileProviderLogger(category: "test", log: FileProviderLogMock())) == .notNeeded)

        let manager = try fixture.openManager()
        #expect(manager.allItemMetadatasForTesting().isEmpty)
        #expect(FileManager.default.fileExists(atPath: fixture.sqliteURL.path))
    }

    @Test func aRecoverableFailureKeepsTheRealmFileAndFailsTheOpen() throws {
        let fixture = Self.makeFixture()
        try Self.writeLegacyStore(at: fixture)
        // A directory nothing can be created in: whichever step fails first, the file must survive for the next start.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: fixture.directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.directory.path) }

        #expect(throws: FilesDatabaseManager.OpenError.self) {
            try fixture.openManager()
        }

        #expect(fixture.exists())
        #expect(fixture.exists(RealmStoreImporter.failedSuffix) == false)
        #expect(FileManager.default.fileExists(atPath: fixture.sqliteURL.path) == false)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.directory.path)
        #expect(try fixture.openManager().itemMetadata(ocId: "live") != nil, "The next start imports the untouched file.")
    }

    @Test func aSecondOpenDoesNotImportAgain() throws {
        let fixture = Self.makeFixture()
        try Self.writeLegacyStore(at: fixture)
        _ = try fixture.openManager()

        let manager = try fixture.openManager()
        manager.addItemMetadata(DatabaseTestSuites.makeFile(ocId: "added-later", fileName: "later.txt"))

        #expect(try fixture.openManager().itemMetadata(ocId: "added-later") != nil)
        #expect(try fixture.openManager().itemMetadata(ocId: "live") != nil)
    }
}
