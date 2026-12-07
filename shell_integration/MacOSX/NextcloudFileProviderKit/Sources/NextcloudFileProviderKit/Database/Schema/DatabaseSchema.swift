//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB

///
/// Tables and indexes of the metadata database, applied through a `DatabaseMigrator`.
///
/// Every table mirrors one record type under `Database/Records`, with exceptions on `itemMetadata`: `revision` and `reportedRevision`, and `scannedRemoteState`, written only by the working-set scan. They stay outside ``ItemMetadataRecord``, so the record's upsert never touches them. A trigger raises `revision` on every write of a record column; only `FilesDatabaseManager.markReported(_:unless:)` and the carry of the mark across an unchanged rewrite write `reportedRevision`. Dates are `REAL` seconds since the reference date, booleans `INTEGER`, arrays JSON `TEXT`.
///
enum DatabaseSchema {
    /// File extension of the database next to the domain's logs.
    static let fileExtension = "sqlite"

    /// Names of every table, for tests which empty the store.
    static let tableNames = [
        ItemMetadataRecord.databaseTableName,
        ExcludedFromSyncItemRecord.databaseTableName,
        RemoteFileChunkRecord.databaseTableName,
        PendingChunkUploadCleanupRecord.databaseTableName,
        ChangeDeliverySessionRecord.databaseTableName,
        ChangeDeliveryItemRecord.databaseTableName,
        StoreIdentityRecord.databaseTableName,
        PendingCreateUploadRecord.databaseTableName,
        BundleSyncBaseRecord.databaseTableName
    ]

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1_initial") { db in
            try db.create(table: ItemMetadataRecord.databaseTableName) { table in
                table.primaryKey("ocId", .text)

                for name in [
                    "account",
                    "checksums",
                    "classFile",
                    "contentType",
                    "dataFingerprint",
                    "downloadURL",
                    "etag",
                    "fileId",
                    "fileName",
                    "fileNameView",
                    "iconName",
                    "iconUrl",
                    "mountType",
                    "name",
                    "normalizedFileName",
                    "normalizedServerUrl",
                    "note",
                    "ownerDisplayName",
                    "ownerId",
                    "path",
                    "permissions",
                    "resourceType",
                    "serverUrl",
                    "trashbinFileName",
                    "trashbinOriginalLocation",
                    "urlBase",
                    "user",
                    "userId"
                ] {
                    table.column(name, .text).notNull().defaults(to: "")
                }

                for name in [
                    "chunkUploadId",
                    "fileProviderContentVersion",
                    "livePhotoFile",
                    "lockOwner",
                    "lockOwnerDisplayName",
                    "lockOwnerEditor",
                    "lockToken",
                    "richWorkspace",
                    "session",
                    "sessionError"
                ] {
                    table.column(name, .text)
                }

                for name in [
                    "commentsUnread",
                    "deleted",
                    "directory",
                    "downloaded",
                    "e2eEncrypted",
                    "favorite",
                    "hasPreview",
                    "hidden",
                    "isLockFileOfLocalOrigin",
                    "keepDownloaded",
                    "lock",
                    "uploaded",
                    "visitedDirectory"
                ] {
                    table.column(name, .boolean).notNull().defaults(to: false)
                }

                for name in [
                    "creationDate",
                    "date",
                    "syncTime",
                    "trashbinDeletionTime",
                    "uploadDate"
                ] {
                    table.column(name, .real).notNull()
                }

                table.column("lockTime", .real)
                table.column("lockTimeOut", .real)

                for name in [
                    "quotaAvailableBytes",
                    "quotaUsedBytes",
                    "sharePermissionsCollaborationServices",
                    "size",
                    "status"
                ] {
                    table.column(name, .integer).notNull().defaults(to: 0)
                }

                table.column("lockOwnerType", .integer)
                table.column("sessionTaskIdentifier", .integer)

                for name in [
                    "sharePermissionsCloudMesh",
                    "shareType",
                    "tags"
                ] {
                    table.column(name, .text).notNull().defaults(to: "[]")
                }

                // Outside ``ItemMetadataRecord``: the revision of the row's current state, and the revision of the state last handed to the system; `NULL` means none.
                table.column("revision", .integer).notNull().defaults(to: 1)
                table.column("reportedRevision", .integer)

                // Outside ``ItemMetadataRecord``: the remote state (etag and permissions) at which the working-set scan last reconciled everything materialized below a directory; `NULL` means never.
                table.column("scannedRemoteState", .text)
            }

            // Every write of a record column is a new revision, whether it goes through the upsert or a partial update.
            try db.execute(sql: """
            CREATE TRIGGER itemMetadata_revision
            AFTER UPDATE OF \(ItemMetadataRecord.Columns.allCases.map(\.rawValue).joined(separator: ", ")) ON \(ItemMetadataRecord.databaseTableName)
            BEGIN
                UPDATE \(ItemMetadataRecord.databaseTableName) SET revision = OLD.revision + 1 WHERE ocId = NEW.ocId;
            END
            """)

            // Serves the location lookup (both columns) and the directory lookups (leading column, equality and range).
            try db.create(
                index: "itemMetadata_on_location",
                on: ItemMetadataRecord.databaseTableName,
                columns: ["normalizedServerUrl", "normalizedFileName"]
            )

            // Serves the push-notification lookup by server file identifier, which arrives in batches of thousands.
            try db.create(
                index: "itemMetadata_on_fileId",
                on: ItemMetadataRecord.databaseTableName,
                columns: ["fileId"]
            )

            try db.create(table: ExcludedFromSyncItemRecord.databaseTableName) { table in
                table.primaryKey("ocId", .text)
            }

            try db.create(table: RemoteFileChunkRecord.databaseTableName) { table in
                table.column("remoteChunkStoreFolderName", .text).notNull()
                table.column("fileName", .text).notNull()
                table.column("size", .integer).notNull()
                table.primaryKey(["remoteChunkStoreFolderName", "fileName"])
            }

            try db.create(table: PendingChunkUploadCleanupRecord.databaseTableName) { table in
                table.primaryKey("uploadIdentifier", .text)
            }

            try db.create(table: ChangeDeliverySessionRecord.databaseTableName) { table in
                table.primaryKey("sessionId", .text)
                table.column("containerKey", .text).notNull()
                table.column("currentAnchorKey", .text).notNull()
                table.column("nextSequence", .integer).notNull().defaults(to: 0)
                table.column("finalAnchorRawValue", .blob).notNull()
                table.column("incomplete", .boolean).notNull().defaults(to: false)
                table.column("completed", .boolean).notNull().defaults(to: false)
                table.column("pendingEndSequence", .integer).notNull().defaults(to: 0)
                table.column("pendingAnchorKey", .text)
                table.column("pendingMoreComing", .boolean).notNull().defaults(to: false)
                table.column("pendingReported", .boolean).notNull().defaults(to: false)
                table.column("hardRemoveDeleted", .boolean).notNull().defaults(to: false)
            }

            try db.create(
                index: "changeDeliverySession_on_containerKey",
                on: ChangeDeliverySessionRecord.databaseTableName,
                columns: ["containerKey"]
            )

            try db.create(table: ChangeDeliveryItemRecord.databaseTableName, options: [.withoutRowID]) { table in
                table.column("sessionId", .text).notNull()
                table.column("sequence", .integer).notNull()
                table.column("metadataData", .blob).notNull()
                table.column("deleted", .boolean).notNull().defaults(to: false)
                table.column("revision", .integer)
                table.primaryKey(["sessionId", "sequence"])
            }

            try db.create(table: StoreIdentityRecord.databaseTableName) { table in
                table.primaryKey("id", .integer).check(sql: "id = 1")
                table.column("identity", .text).notNull()
            }
        }

        migrator.registerMigration("v2_pendingCreateUpload") { db in
            // Builds that already journaled creates in v1 keep their records.
            try db.create(table: PendingCreateUploadRecord.databaseTableName, options: [.ifNotExists]) { table in
                table.column("account", .text).notNull()
                table.column("itemIdentifier", .text).notNull()
                table.column("remotePath", .text).notNull()
                table.column("checksum", .text).notNull()
                table.column("attemptIdentifier", .text).notNull().unique()
                table.column("startedAt", .double).notNull().indexed()
                table.primaryKey(["account", "itemIdentifier"])
            }
            try db.alter(table: PendingCreateUploadRecord.databaseTableName) { table in
                table.add(column: "baseOcId", .text)
                table.add(column: "baseEtag", .text)
            }
        }

        migrator.registerMigration("v3_bundleSyncBase") { db in
            try db.create(table: BundleSyncBaseRecord.databaseTableName, options: [.withoutRowID]) { table in
                table.column("ocId", .text).notNull()
                table.column("path", .text).notNull()
                table.column("etag", .text).notNull()
                table.column("directory", .boolean).notNull()
                table.column("size", .integer).notNull()
                table.column("modificationDate", .real).notNull()
                table.primaryKey(["ocId", "path"])
            }
        }

        return migrator
    }
}
