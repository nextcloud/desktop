//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
import RealmSwift

///
/// One-time import of a domain's Realm database into the SQLite database which replaced it.
///
/// A Realm file next to the database means the last build which ran was still Realm-based, so its content wins: the import replaces any SQLite file. The import is written to a staging file and moved into place in one step, so a crash leaves either the untouched Realm file or a complete SQLite file behind, never a partial one. The Realm files are removed only after the move succeeded.
///
/// This type and the `LegacyRealm` models leave together with the Realm dependency one release after the switch.
///
enum RealmStoreImporter {
    enum Outcome: Equatable {
        /// No Realm file exists.
        case notNeeded
        /// The Realm file was imported and removed.
        case imported(rows: Int)
        /// The Realm file is unusable: corrupt or in a format this build cannot read. It was set aside under ``failedSuffix`` and the database starts empty.
        case unreadable
        /// The import could not be done this time, because the Realm file could not be opened for a recoverable reason or the import could not be written. The Realm file is untouched and the import is retried on the next start.
        case failed
    }

    /// Appended to the database path while the import is being written.
    static let stagingSuffix = ".importing"

    /// Appended to a Realm file which could not be read.
    static let failedSuffix = ".import-failed"

    /// Appended to an imported Realm file which could not be removed.
    static let importedSuffix = ".imported"

    /// The configuration the last Realm-based build used, so Realm upgrades older files on open before anything is read.
    static func legacyConfiguration(fileURL: URL) -> Realm.Configuration {
        Realm.Configuration(
            fileURL: fileURL,
            schemaVersion: LegacyRealmSchemaVersion.addedChangeDeliveryAcknowledgementState.rawValue,
            migrationBlock: { migration, oldSchemaVersion in
                if oldSchemaVersion == LegacyRealmSchemaVersion.initial.rawValue {
                    var localFileMetadataOcIds = Set<String>()

                    migration.enumerateObjects(ofType: "LocalFileMetadata") { oldObject, _ in
                        guard let oldObject, let lfmOcId = oldObject["ocId"] as? String else {
                            return
                        }

                        localFileMetadataOcIds.insert(lfmOcId)
                    }

                    migration.enumerateObjects(ofType: LegacyRealmItemMetadata.className()) { _, newObject in
                        guard let newObject,
                              let imOcId = newObject["ocId"] as? String,
                              localFileMetadataOcIds.contains(imOcId)
                        else { return }

                        newObject["downloaded"] = true
                        newObject["uploaded"] = true
                    }
                }

                if oldSchemaVersion < LegacyRealmSchemaVersion.addedCanonicalPathKeysToRealmItemMetadata.rawValue {
                    migration.enumerateObjects(ofType: LegacyRealmItemMetadata.className()) { _, newObject in
                        guard let newObject,
                              let serverUrl = newObject["serverUrl"] as? String,
                              let fileName = newObject["fileName"] as? String
                        else { return }

                        newObject["normalizedServerUrl"] = serverUrl.precomposedStringWithCanonicalMapping
                        newObject["normalizedFileName"] = fileName.precomposedStringWithCanonicalMapping
                    }
                }
            },
            objectTypes: [
                LegacyRealmItemMetadata.self,
                LegacyRealmExcludedFromSyncItem.self,
                LegacyRealmRemoteFileChunk.self,
                LegacyRealmPendingChunkUploadCleanup.self,
                LegacyRealmChangeDeliverySession.self,
                LegacyRealmChangeDeliveryItem.self
            ]
        )
    }

    ///
    /// Import the Realm file at `realmURL` into a new SQLite database at `sqliteURL`, if the Realm file exists.
    /// Strip the DAV root from each eligible item's parent before moving the SQLite file into place.
    ///
    @discardableResult
    static func importIfNeeded(
        realmURL: URL,
        sqliteURL: URL,
        account: Account,
        previouslyConfiguredAccount: DAVAccountIdentity?,
        logger: FileProviderLogger
    ) -> Outcome {
        let fileManager = FileManager.default

        guard fileManager.fileExists(atPath: realmURL.path) else {
            return .notNeeded
        }

        let stagingURL = URL(fileURLWithPath: sqliteURL.path + stagingSuffix)
        removeIfPresent(stagingURL.path)
        removeIfPresent(stagingURL.path + "-journal")

        let configuration = legacyConfiguration(fileURL: realmURL)
        logger.info("Importing the Realm database into the metadata database.", [.url: realmURL.path])

        let outcome: Outcome = autoreleasepool {
            let realm: Realm

            do {
                realm = try Realm(configuration: configuration)
            } catch {
                guard !isRecoverable(error) else {
                    logger.fault("Could not open the Realm database for import. The import is retried on the next start.", [.url: realmURL.path, .error: error])
                    return .failed
                }

                logger.fault("The Realm database cannot be read. Setting it aside; the metadata database starts empty.", [.url: realmURL.path, .error: error])
                return .unreadable
            }

            defer {
                realm.invalidate()
            }

            do {
                let rows = try copy(
                    realm,
                    to: stagingURL,
                    account: account,
                    previouslyConfiguredAccount: previouslyConfiguredAccount,
                    logger: logger
                )
                return .imported(rows: rows)
            } catch {
                logger.fault("Could not write the imported metadata database. The import is retried on the next start.", [.url: stagingURL.path, .error: error])
                return .failed
            }
        }

        switch outcome {
            case .unreadable:
                removeIfPresent(stagingURL.path)
                setAside(realmURL: realmURL, configuration: configuration, logger: logger)
                return outcome
            case .failed:
                removeIfPresent(stagingURL.path)
                return outcome
            case .notNeeded, .imported:
                break
        }

        do {
            for path in [sqliteURL.path, sqliteURL.path + "-wal", sqliteURL.path + "-shm"] {
                removeIfPresent(path)
            }

            try fileManager.moveItem(at: stagingURL, to: sqliteURL)
        } catch {
            logger.fault("Could not move the imported metadata database into place. The import is retried on the next start.", [.url: sqliteURL.path, .error: error])
            removeIfPresent(stagingURL.path)
            return .failed
        }

        deleteRealmFiles(configuration: configuration, logger: logger)
        logger.info("Imported the Realm database into the metadata database.", [.url: sqliteURL.path])

        return outcome
    }

    /// Copy durable rows and strip eligible items' DAV roots in one transaction.
    private static func copy(
        _ realm: Realm,
        to stagingURL: URL,
        account: Account,
        previouslyConfiguredAccount: DAVAccountIdentity?,
        logger: FileProviderLogger
    ) throws -> Int {
        var configuration = Configuration()
        configuration.label = "RealmStoreImporter"

        let queue = try DatabaseQueue(path: stagingURL.path, configuration: configuration)
        try DatabaseSchema.migrator.migrate(queue)

        let counts = try queue.write { db in
            var rows = 0
            var skippedItems = 0
            let currentAccount = account.davAccountIdentity
            let previousAccount = previouslyConfiguredAccount.flatMap {
                $0.matchesByteForByte(currentAccount) ? nil : $0
            }

            for row in realm.objects(LegacyRealmItemMetadata.self) {
                let imported = try autoreleasepool {
                    guard let source = sourceForImportedItem(
                              row,
                              currentAccount: currentAccount,
                              previousAccount: previousAccount
                          ),
                          !source.account.serverBaseURL.isEmpty
                          || recoverServerBaseAndUserIDForLegacyContainer(
                              ocId: row.ocId,
                              account: source.account.accountKey,
                              parentURL: row.serverUrl
                          ) != nil
                    else {
                        logSkippedItem(
                            row,
                            message: "Skipping a Realm item whose DAV root could not be associated with the domain account.",
                            logger: logger
                        )
                        return false
                    }

                    let usesPreviousRoot = !source.account.matchesByteForByte(currentAccount)
                    guard let record = recordForImportedItem(
                        row,
                        domainAccount: account,
                        resolvedDAVParent: source.location,
                        usesPreviousRoot: usesPreviousRoot,
                        preserveLockToken: source.account.matchesUser(currentAccount),
                        logger: logger
                    ) else { return false }
                    try record.upsertRow(db)
                    return true
                }
                if imported {
                    rows += 1
                } else {
                    skippedItems += 1
                }
            }

            for row in realm.objects(LegacyRealmExcludedFromSyncItem.self) {
                try ExcludedFromSyncItemRecord(ocId: row.ocId).insert(db)
                rows += 1
            }

            for row in realm.objects(LegacyRealmRemoteFileChunk.self) {
                try RemoteFileChunkRecord(row.chunk).insert(db, onConflict: .ignore)
                rows += 1
            }

            for row in realm.objects(LegacyRealmPendingChunkUploadCleanup.self) {
                try PendingChunkUploadCleanupRecord(uploadIdentifier: row.uploadIdentifier).insert(db)
                rows += 1
            }

            // A new store identity expires Realm anchors so Finder enumerates the imported items afresh.
            _ = try StoreIdentityRecord.updateDatabaseForCurrentDAVAccount(account, in: db)
            try db.execute(sql: "PRAGMA user_version = \(StoreVersion.current)")

            return (imported: rows, skipped: skippedItems)
        }

        if counts.skipped > 0 {
            logger.info("Skipped item metadata rows while importing the Realm database.", [.skippedCount: counts.skipped])
        }
        return counts.imported
    }

    /// Validate the resolved parent and normalize transfer state before saving an imported row.
    private static func recordForImportedItem(
        _ row: LegacyRealmItemMetadata,
        domainAccount: Account,
        resolvedDAVParent: (parent: DAVPath, isFilesRoot: Bool),
        usesPreviousRoot: Bool,
        preserveLockToken: Bool,
        logger: FileProviderLogger
    ) -> ItemMetadataRecord? {
        var record = ItemMetadataRecord(row, domainAccount: domainAccount, resolvedDAVParent: resolvedDAVParent)

        let parent = record.storedDAVParent
        guard !parent.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            logSkippedItem(row, message: "Skipping a Realm item with an invalid DAV parent path.", logger: logger)
            return nil
        }

        let isFilesRoot = record.directory
            && record.fileName == SendableItemMetadata.filesRootPlaceholderName
            && parent.isFilesRoot
        let isValidFileName = !["", ".", ".."].contains(record.fileName) && !record.fileName.contains("/")
        guard isFilesRoot || isValidFileName else {
            logSkippedItem(row, message: "Skipping a Realm item with an invalid file name.", logger: logger)
            return nil
        }

        if usesPreviousRoot {
            if !preserveLockToken {
                record.lockToken = nil
            }
            if record.isDownload {
                record.status = Status.normal.rawValue
            } else if record.status == Status.uploading.rawValue {
                record.status = Status.uploadError.rawValue
                record.session = ""
            }
        }
        return record
    }

    private static func logSkippedItem(
        _ row: LegacyRealmItemMetadata,
        message: String,
        logger: FileProviderLogger
    ) {
        let details: [FileProviderLogDetailKey: (any Sendable)?] = [.item: row.ocId]
        if row.hasUnfinishedUpload {
            logger.fault(message, details)
        } else {
            logger.error(message, details)
        }
    }

    /// Use the current or previous domain settings to fill in missing Realm fields.
    /// Rows with the current login can also identify an earlier DAV root from their own fields.
    private static func sourceForImportedItem(
        _ row: LegacyRealmItemMetadata,
        currentAccount: DAVAccountIdentity,
        previousAccount: DAVAccountIdentity?
    ) -> (account: DAVAccountIdentity, location: (parent: DAVPath, isFilesRoot: Bool))? {
        func matchingLocation(_ account: DAVAccountIdentity) -> (parent: DAVPath, isFilesRoot: Bool)? {
            let matchesAccount = row.account.isEmpty || row.account.utf8.elementsEqual(account.accountKey.utf8)
            let matchesLogin = row.user.isEmpty || row.user.utf8.elementsEqual(account.username.utf8)
            let matchesServer = row.urlBase.isEmpty || row.urlBase.utf8.elementsEqual(account.serverBaseURL.utf8)
            let matchesBackendID = row.userId.isEmpty || row.userId.utf8.elementsEqual(account.backendUserID.utf8)
            guard matchesAccount, matchesLogin, matchesServer, matchesBackendID else { return nil }
            return Account.normalizedDAVParent(
                parentURL: row.serverUrl,
                fileName: row.fileName,
                accountBaseURL: account.serverBaseURL,
                backendUserID: account.backendUserID
            )
        }

        if let location = matchingLocation(currentAccount) {
            return (currentAccount, location)
        }
        if let previousAccount, let location = matchingLocation(previousAccount) {
            return (previousAccount, location)
        }

        let recordedRoot = if row.urlBase.isEmpty || row.userId.isEmpty {
            recoverServerBaseAndUserIDForLegacyContainer(ocId: row.ocId, account: row.account, parentURL: row.serverUrl)
        } else {
            (serverBaseURL: row.urlBase, backendUserID: row.userId)
        }
        guard let root = recordedRoot,
              let server = URLComponents(string: root.serverBaseURL),
              let scheme = server.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              server.host?.isEmpty == false,
              server.query == nil,
              server.fragment == nil,
              !["", ".", ".."].contains(root.backendUserID),
              !root.backendUserID.contains("/")
        else { return nil }

        let recordedAccount = DAVAccountIdentity(
            username: currentAccount.username,
            serverBaseURL: root.serverBaseURL,
            backendUserID: root.backendUserID
        )
        // A row with no recorded login can still identify it in its NextcloudKit account key.
        guard !row.user.isEmpty || !row.account.isEmpty,
              let location = matchingLocation(recordedAccount)
        else { return nil }
        return (recordedAccount, location)
    }

    /// Older synthetic root and trash rows omitted these fields. Read the base from the account string and the user ID from the DAV URL.
    private static func recoverServerBaseAndUserIDForLegacyContainer(
        ocId: String,
        account: String,
        parentURL: String
    ) -> (serverBaseURL: String, backendUserID: String)? {
        let isRoot = ocId == NSFileProviderItemIdentifier.rootContainer.rawValue
        guard isRoot || ocId == NSFileProviderItemIdentifier.trashContainer.rawValue else { return nil }
        let schemeStart = account.range(of: "://")?.lowerBound ?? account.endIndex
        guard let accountSeparator = account[..<schemeStart].lastIndex(of: " ") else { return nil }

        let serverBaseURL = String(account[account.index(after: accountSeparator)...])
        let suffix = isRoot ? Account.webDavFilesUrlSuffix : Account.webDavTrashUrlSuffix
        guard let davPrefixRange = parentURL.range(of: suffix, options: .backwards) else { return nil }

        var backendUserID = parentURL[davPrefixRange.upperBound...]
        if !isRoot {
            guard backendUserID.hasSuffix("/trash") else { return nil }
            backendUserID = backendUserID.dropLast("/trash".count)
        }
        guard !backendUserID.isEmpty, !backendUserID.contains("/") else { return nil }

        let parent = Account.davPath(
            forURL: parentURL,
            accountBaseURL: serverBaseURL,
            backendUserID: String(backendUserID)
        )
        guard parent?.root == (isRoot ? .files : .trash), parent?.path == "" else { return nil }
        return (serverBaseURL, String(backendUserID))
    }

    /// Whether a Realm open error names a condition which can pass, such as file access, permissions, a held file or a full disk, rather than an unusable file. The open can write, because the legacy configuration upgrades an older file in place.
    static func isRecoverable(_ error: Error) -> Bool {
        guard let code = (error as? Realm.Error)?.code else {
            return false
        }

        switch code {
            case .fileAccess, .filePermissionDenied, .fileExists, .fileNotFound, .incompatibleLockFile, .incompatibleSession, .addressSpaceExhausted, .alreadyOpen, .outOfDiskSpace:
                return true
            default:
                return false
        }
    }

    /// Rename an unreadable Realm file so it stays available for support and remove its auxiliary files.
    private static func setAside(realmURL: URL, configuration: Realm.Configuration, logger: FileProviderLogger) {
        do {
            try FileManager.default.moveItem(atPath: realmURL.path, toPath: realmURL.path + failedSuffix)
        } catch {
            logger.error("Could not set aside the unreadable Realm database.", [.url: realmURL.path, .error: error])
            return
        }

        deleteRealmFiles(configuration: configuration, logger: logger)
    }

    /// Remove the Realm file and its note, management and lock files.
    private static func deleteRealmFiles(configuration: Realm.Configuration, logger: FileProviderLogger) {
        do {
            _ = try Realm.deleteFiles(for: configuration)
        } catch {
            logger.error("Could not remove the imported Realm database files. They are removed on the next start.", [.url: configuration.fileURL?.path, .error: error])
        }

        // Realm leaves the lock file in place because another process could hold it; nothing else opens this domain's database.
        if let lockPath = configuration.fileURL.map({ $0.path + ".lock" }) {
            removeIfPresent(lockPath)
        }

        // A Realm file which survives here would be imported again on the next start and replace everything written until then.
        if let realmPath = configuration.fileURL?.path, FileManager.default.fileExists(atPath: realmPath) {
            do {
                try FileManager.default.moveItem(atPath: realmPath, toPath: realmPath + importedSuffix)
            } catch {
                logger.fault("Could not rename the imported Realm database. It will be imported again on the next start.", [.url: realmPath, .error: error])
            }
        }
    }

    private static func removeIfPresent(_ path: String) {
        guard FileManager.default.fileExists(atPath: path) else {
            return
        }

        try? FileManager.default.removeItem(atPath: path)
    }
}
