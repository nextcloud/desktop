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

        func openManager() throws -> FilesDatabaseManager {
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
                realm.add(LegacyRealmItemMetadata(value: live))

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
                    realm.add(LegacyRealmChangeDeliveryItem(sessionId: "session", sequence: sequence, metadataData: Data([UInt8(sequence)]), deleted: sequence == 2))
                }
            }
        }
    }

    /// The Realm schema 35.0.6 wrote at schema version 209, copied from its models: the stored type of every property by stored class and property name. Realm stores `Int` and `Int64` alike as `int`.
    static let schemaOf35_0_6: [String: String] = [
        "RealmItemMetadata.ocId": "string, primary key",
        "RealmItemMetadata.account": "string",
        "RealmItemMetadata.checksums": "string",
        "RealmItemMetadata.chunkUploadId": "string?",
        "RealmItemMetadata.classFile": "string",
        "RealmItemMetadata.commentsUnread": "bool",
        "RealmItemMetadata.contentType": "string",
        "RealmItemMetadata.creationDate": "date",
        "RealmItemMetadata.dataFingerprint": "string",
        "RealmItemMetadata.date": "date",
        "RealmItemMetadata.syncTime": "date",
        "RealmItemMetadata.deleted": "bool",
        "RealmItemMetadata.directory": "bool",
        "RealmItemMetadata.downloadURL": "string",
        "RealmItemMetadata.e2eEncrypted": "bool",
        "RealmItemMetadata.etag": "string",
        "RealmItemMetadata.fileProviderContentVersion": "string?",
        "RealmItemMetadata.favorite": "bool",
        "RealmItemMetadata.fileId": "string",
        "RealmItemMetadata.fileName": "string",
        "RealmItemMetadata.fileNameView": "string",
        "RealmItemMetadata.hasPreview": "bool",
        "RealmItemMetadata.hidden": "bool",
        "RealmItemMetadata.iconName": "string",
        "RealmItemMetadata.iconUrl": "string",
        "RealmItemMetadata.isLockFileOfLocalOrigin": "bool",
        "RealmItemMetadata.livePhotoFile": "string?",
        "RealmItemMetadata.mountType": "string",
        "RealmItemMetadata.name": "string",
        "RealmItemMetadata.note": "string",
        "RealmItemMetadata.ownerId": "string",
        "RealmItemMetadata.ownerDisplayName": "string",
        "RealmItemMetadata.lock": "bool",
        "RealmItemMetadata.lockOwner": "string?",
        "RealmItemMetadata.lockOwnerEditor": "string?",
        "RealmItemMetadata.lockOwnerType": "int?",
        "RealmItemMetadata.lockOwnerDisplayName": "string?",
        "RealmItemMetadata.lockTime": "date?",
        "RealmItemMetadata.lockTimeOut": "date?",
        "RealmItemMetadata.lockToken": "string?",
        "RealmItemMetadata.path": "string",
        "RealmItemMetadata.permissions": "string",
        "RealmItemMetadata.normalizedServerUrl": "string",
        "RealmItemMetadata.normalizedFileName": "string",
        "RealmItemMetadata.quotaUsedBytes": "int",
        "RealmItemMetadata.quotaAvailableBytes": "int",
        "RealmItemMetadata.resourceType": "string",
        "RealmItemMetadata.richWorkspace": "string?",
        "RealmItemMetadata.serverUrl": "string",
        "RealmItemMetadata.session": "string?",
        "RealmItemMetadata.sessionError": "string?",
        "RealmItemMetadata.sessionTaskIdentifier": "int?",
        "RealmItemMetadata.storedShareType": "[int]",
        "RealmItemMetadata.sharePermissionsCollaborationServices": "int",
        "RealmItemMetadata.storedSharePermissionsCloudMesh": "[string]",
        "RealmItemMetadata.size": "int",
        "RealmItemMetadata.status": "int",
        "RealmItemMetadata.storedTags": "[string]",
        "RealmItemMetadata.downloaded": "bool",
        "RealmItemMetadata.uploaded": "bool",
        "RealmItemMetadata.keepDownloaded": "bool",
        "RealmItemMetadata.visitedDirectory": "bool",
        "RealmItemMetadata.trashbinFileName": "string",
        "RealmItemMetadata.trashbinOriginalLocation": "string",
        "RealmItemMetadata.trashbinDeletionTime": "date",
        "RealmItemMetadata.uploadDate": "date",
        "RealmItemMetadata.urlBase": "string",
        "RealmItemMetadata.user": "string",
        "RealmItemMetadata.userId": "string",
        "RealmExcludedFromSyncItem.ocId": "string, primary key",
        "RemoteFileChunk.fileName": "string",
        "RemoteFileChunk.size": "int",
        "RemoteFileChunk.remoteChunkStoreFolderName": "string",
        "RealmPendingChunkUploadCleanup.uploadIdentifier": "string, primary key",
        "RealmChangeDeliverySession.sessionId": "string, primary key",
        "RealmChangeDeliverySession.containerKey": "string",
        "RealmChangeDeliverySession.currentAnchorKey": "string",
        "RealmChangeDeliverySession.nextSequence": "int",
        "RealmChangeDeliverySession.finalAnchorRawValue": "data",
        "RealmChangeDeliverySession.incomplete": "bool",
        "RealmChangeDeliverySession.completed": "bool",
        "RealmChangeDeliverySession.pendingEndSequence": "int",
        "RealmChangeDeliverySession.pendingAnchorKey": "string?",
        "RealmChangeDeliverySession.pendingMoreComing": "bool",
        "RealmChangeDeliverySession.pendingReported": "bool",
        "RealmChangeDeliverySession.hardRemoveDeleted": "bool",
        "RealmChangeDeliveryItem.primaryKey": "string, primary key",
        "RealmChangeDeliveryItem.sessionId": "string",
        "RealmChangeDeliveryItem.sequence": "int",
        "RealmChangeDeliveryItem.metadataData": "data",
        "RealmChangeDeliveryItem.deleted": "bool"
    ]

    /// The stored type of `property` as ``schemaOf35_0_6`` spells it.
    static func storedType(of property: Property, in objectSchema: ObjectSchema) -> String {
        var type = switch property.type {
            case .bool: "bool"
            case .data: "data"
            case .date: "date"
            case .int: "int"
            case .string: "string"
            default: "type \(property.type.rawValue)"
        }

        if property.isOptional {
            type += "?"
        }

        if property.isArray {
            type = "[\(type)]"
        } else if property.isSet {
            type = "Set<\(type)>"
        } else if property.isMap {
            type = "[String: \(type)]"
        }

        if property.name == objectSchema.primaryKeyProperty?.name {
            type += ", primary key"
        }

        return type
    }

    @Test func legacyClassesKeepTheirOnDiskNames() {
        #expect(LegacyRealmItemMetadata.className() == "RealmItemMetadata")
        #expect(LegacyRealmExcludedFromSyncItem.className() == "RealmExcludedFromSyncItem")
        #expect(LegacyRealmRemoteFileChunk.className() == "RemoteFileChunk")
        #expect(LegacyRealmPendingChunkUploadCleanup.className() == "RealmPendingChunkUploadCleanup")
        #expect(LegacyRealmChangeDeliverySession.className() == "RealmChangeDeliverySession")
        #expect(LegacyRealmChangeDeliveryItem.className() == "RealmChangeDeliveryItem")
    }

    @Test func legacyConfigurationMatchesTheSchemaOf35_0_6() throws {
        let configuration = RealmStoreImporter.legacyConfiguration(fileURL: Self.makeFixture().realmURL)
        #expect(configuration.schemaVersion == 209)

        let schema = try autoreleasepool {
            let realm = try Realm(configuration: configuration)
            defer { realm.invalidate() }
            return realm.schema
        }
        let stored = Dictionary(uniqueKeysWithValues: schema.objectSchema.flatMap { objectSchema in
            objectSchema.properties.map { ("\(objectSchema.className).\($0.columnName)", Self.storedType(of: $0, in: objectSchema)) }
        })

        for key in Set(stored.keys).union(Self.schemaOf35_0_6.keys).sorted() {
            #expect(stored[key] == Self.schemaOf35_0_6[key], "\(key)")
        }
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
        #expect(try manager.excludedFromSyncMarkerExists(ocId: "excluded"))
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

        #expect(FileManager.default.fileExists(atPath: fixture.sqliteURL.path))
        #expect(fixture.exists() == false)
        #expect(fixture.exists(".lock") == false)
        #expect(fixture.exists(".management") == false)
        #expect(fixture.exists(".note") == false)
        #expect(FileManager.default.fileExists(atPath: fixture.sqliteURL.path + RealmStoreImporter.stagingSuffix) == false)
    }

    @Test func anImportedStampFromTheFutureIsSetToTheCurrentTime() throws {
        let fixture = Self.makeFixture()
        try autoreleasepool {
            let realm = try Realm(configuration: RealmStoreImporter.legacyConfiguration(fileURL: fixture.realmURL))
            defer { realm.invalidate() }
            var ahead = DatabaseTestSuites.makeFile(ocId: "ahead", fileName: "ahead.txt")
            ahead.syncTime = Date(timeIntervalSinceNow: 7 * 24 * 60 * 60)
            try realm.write {
                realm.add(LegacyRealmItemMetadata(value: ahead))
            }
        }

        let manager = try fixture.openManager()

        #expect(try #require(manager.itemMetadata(ocId: "ahead")).syncTime <= Date())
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
