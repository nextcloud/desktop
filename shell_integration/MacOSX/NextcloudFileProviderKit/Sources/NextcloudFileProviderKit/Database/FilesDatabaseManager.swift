//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
import NextcloudKit
import os

///
/// The file provider domain's metadata database.
///
/// Every method enters the database exactly once, through ``read(_:_:)`` or ``write(_:_:)``, and does its work in a worker which takes the open `Database`. Workers call only other workers, because the database access methods are not reentrant. Results leave the database as value types.
///
public final class FilesDatabaseManager: Sendable {
    public enum ErrorCode: Int {
        case metadataNotFound = -1000
        case parentMetadataNotFound = -1001
    }

    public enum ErrorUserInfoKey: String {
        case missingParentServerUrlAndFileName = "MissingParentServerUrlAndFileName"
    }

    static let errorDomain = "FilesDatabaseManager"
    static let missingParentChildIdentifierKey = "MissingParentChildIdentifier"

    /// Why the database could not be opened. The domain must not be set up until a later attempt succeeds.
    public enum OpenError: Error {
        /// Neither a custom nor the default support directory is available.
        case noDatabaseDirectory
        /// A Realm database exists but could not be imported; it is left in place for the next attempt.
        case importFailed(URL)
        /// The database file could not be opened or migrated.
        case openFailed(URL, underlying: any Error)
    }

    static func error(code: ErrorCode, userInfo: [String: String]) -> NSError {
        NSError(domain: errorDomain, code: code.rawValue, userInfo: userInfo)
    }

    static func parentMetadataNotFoundError(for metadata: SendableItemMetadata) -> NSError {
        error(
            code: .parentMetadataNotFound,
            userInfo: [
                ErrorUserInfoKey.missingParentServerUrlAndFileName.rawValue: metadata.serverUrl,
                missingParentChildIdentifierKey: metadata.ocId
            ]
        )
    }

    /// Longest list bound into one `IN (...)` clause, well below SQLite's variable limit.
    static let inClauseChunkSize = 500

    ///
    /// How far a write is synchronized to disk before it counts as done.
    ///
    /// Local-only state such as pins, exclusion markers and upload bookkeeping cannot be rebuilt from the server, so writes default to ``full``. Bulk writes of server-derived rows opt into ``relaxed``, which only risks the last commits before a power loss, never corruption.
    ///
    public enum WriteDurability: Sendable {
        /// `PRAGMA synchronous = FULL`: the commit is on disk when the write returns.
        case full
        /// `PRAGMA synchronous = NORMAL`: the commit survives a crash of the process, not necessarily a power loss.
        case relaxed

        var pragma: String {
            switch self {
                case .full: "PRAGMA synchronous = FULL"
                case .relaxed: "PRAGMA synchronous = NORMAL"
            }
        }
    }

    /// Records which package members must stay deleted until the folder is published.
    typealias ActiveDownload = (operation: DownloadOperation, etag: String, remotePath: String, wasDeleted: Bool)

    let logger: FileProviderLogger
    let account: Account
    /// Share ownership and the starting ETag and path across managers accessing the same database.
    static let downloadOperations = OSAllocatedUnfairLock(initialState: [String: [String: ActiveDownload]]())

    /// The open database: a pool on the domain's file, or an in-memory queue when no directory is available.
    let writer: any DatabaseWriter

    /// Random identity of the open database file, minted on its first open. It is part of every sync anchor, so the anchors of a replaced file expire.
    let storeIdentity: String

    /// Location of the database file, `nil` when the database lives in memory.
    let databaseURL: URL?

    /// Downloads of this domain which the system has not yet reported as materialized, kept here because one process can host several domains and each has its own manager.
    let pendingMaterializations = PendingMaterializationRegistry()

    /// Set by a working-set pass which stopped at its budget, consumed when its last batch is acknowledged. Kept here, with the domain, because the framework may deliver that batch through another enumerator.
    let workingSetResumeRequest = ResumeRequest()

    /// See ``WorkingSetScanProgress``.
    let workingSetScanProgress = WorkingSetScanProgress()

    ///
    /// Open the domain's database, creating, importing or migrating it as needed.
    ///
    /// A database left behind by a newer build is set up from scratch (see ``StoreVersionGuard``); a Realm database left behind by an older build is imported (see ``RealmStoreImporter``).
    ///
    /// - Parameters:
    ///     - account: The Nextcloud account for which the database is being created.
    ///     - customDatabaseDirectory: Optional custom directory where the database files should be stored. If not provided, the default directory will be used.
    ///     - fileProviderDomainIdentifier: The domain whose data this database holds; also names the file.
    ///     - log: The log to write to.
    ///     - defaults: Where the domain's settings, including the last seen store version, are kept.
    ///
    /// - Throws: ``OpenError`` when no usable database can be opened. The caller must not set the domain up with a substitute, because nothing written to one would survive, and the next attempt may well succeed.
    ///
    public init(account: Account, databaseDirectory customDatabaseDirectory: URL? = nil, fileProviderDomainIdentifier: NSFileProviderDomainIdentifier, log: any FileProviderLogging, defaults: UserDefaults = .standard) throws {
        self.account = account
        logger = FileProviderLogger(category: "FilesDatabaseManager", log: log)

        let defaultDatabaseDirectory = FileManager.default.fileProviderDomainSupportDirectory(for: fileProviderDomainIdentifier)

        guard let databaseDirectory = customDatabaseDirectory ?? defaultDatabaseDirectory else {
            logger.fault("Neither custom nor default database directory defined!")
            throw OpenError.noDatabaseDirectory
        }

        let databaseLocation = databaseDirectory
            .appendingPathComponent(fileProviderDomainIdentifier.rawValue)
            .appendingPathExtension(DatabaseSchema.fileExtension)
        databaseURL = databaseLocation

        var domainDefaults = FileProviderDomainDefaults(identifier: fileProviderDomainIdentifier, log: log, defaults: defaults)
        let seenVersion = max(domainDefaults.latestSeenDatabaseVersion ?? 0, StoreVersionGuard.recordedVersion(at: databaseLocation) ?? 0)

        switch StoreVersionGuard.decide(seen: seenVersion) {
            case let .downgrade(from):
                logger.fault("The metadata database was written by a newer build. Setting it up from scratch.", [.url: databaseLocation.path, .name: "store version \(from), supported \(StoreVersion.current)"])
                StoreVersionGuard.resetStore(at: databaseLocation, logger: logger)
            case let .upgrade(from):
                logger.info("Migrating the metadata database.", [.url: databaseLocation.path, .name: "store version \(from) to \(StoreVersion.current)"])
            case .fresh, .current:
                break
        }

        let realmLocation = databaseDirectory
            .appendingPathComponent(fileProviderDomainIdentifier.rawValue)
            .appendingPathExtension("realm")

        if RealmStoreImporter.importIfNeeded(realmURL: realmLocation, sqliteURL: databaseLocation, logger: logger) == .failed {
            // The next start retries the import; until then nothing may be written which that import would replace.
            throw OpenError.importFailed(realmLocation)
        }

        (writer, storeIdentity) = try Self.openDatabase(at: databaseLocation, label: fileProviderDomainIdentifier.rawValue, logger: logger)
        logger.info("Opened metadata database.", [.url: databaseLocation.path])
        domainDefaults.latestSeenDatabaseVersion = StoreVersion.current

        repairPersistedLogicalAddresses()
    }

    // MARK: - Opening

    static func configuration(label: String) -> Configuration {
        var configuration = Configuration()
        configuration.label = "FilesDatabaseManager.\(label)"
        configuration.busyMode = .timeout(5)
        configuration.maximumReaderCount = 8
        return configuration
    }

    /// Open the file, migrating its schema.
    ///
    /// A file SQLite reports as corrupt is set aside and replaced. Any other failure, such as a busy or full disk, keeps the file untouched and is thrown, so the next start can try again.
    ///
    private static func openDatabase(at url: URL, label: String, logger: FileProviderLogger) throws -> (writer: any DatabaseWriter, storeIdentity: String) {
        do {
            return try openPool(at: url, label: label)
        } catch {
            guard isCorruptionError(error) else {
                logger.fault("Could not open the metadata database.", [.url: url.path, .error: error])
                throw OpenError.openFailed(url, underlying: error)
            }

            logger.fault("The metadata database is corrupt. Setting the file aside and starting with an empty one.", [.url: url.path, .error: error])
        }

        setAsideUnreadableDatabase(at: url, logger: logger)

        do {
            return try openPool(at: url, label: label)
        } catch {
            logger.fault("Could not open a fresh metadata database.", [.url: url.path, .error: error])
            throw OpenError.openFailed(url, underlying: error)
        }
    }

    private static func isCorruptionError(_ error: Error) -> Bool {
        guard let databaseError = error as? DatabaseError else {
            return false
        }

        return [ResultCode.SQLITE_CORRUPT, .SQLITE_NOTADB].contains(databaseError.resultCode.primaryResultCode)
    }

    private static func openPool(at url: URL, label: String) throws -> (writer: any DatabaseWriter, storeIdentity: String) {
        let pool = try DatabasePool(path: url.path, configuration: configuration(label: label))
        try DatabaseSchema.migrator.migrate(pool)
        let storeIdentity = try pool.write { db in
            try db.execute(sql: "PRAGMA user_version = \(StoreVersion.current)")
            return try StoreIdentityRecord.ensure(in: db)
        }
        return (pool, storeIdentity)
    }

    /// Rename the database file and its journal files so the next open starts from scratch and the broken file stays available for support.
    private static func setAsideUnreadableDatabase(at url: URL, logger: FileProviderLogger) {
        let suffix = ".unreadable-" + ISO8601DateFormatter().string(from: Date())

        for path in [url.path, url.path + "-wal", url.path + "-shm"] where FileManager.default.fileExists(atPath: path) {
            do {
                try FileManager.default.moveItem(atPath: path, toPath: path + suffix)
            } catch {
                logger.error("Could not set aside an unreadable database file.", [.url: path, .error: error])
            }
        }
    }

    // MARK: - Access

    /// Run a read; a failure is logged with `failure` and yields `nil`.
    func read<T>(_ failure: String, _ details: [FileProviderLogDetailKey: (any Sendable)?] = [:], _ body: (Database) throws -> T) -> T? {
        do {
            return try writer.read(body)
        } catch {
            var details = details
            details[.error] = error
            logger.error(failure, details)
            return nil
        }
    }

    /// Run a write in one transaction with the given durability; a failure is logged with `failure` and yields `nil`.
    func write<T>(_ failure: String, _ details: [FileProviderLogDetailKey: (any Sendable)?] = [:], durability: WriteDurability = .full, _ body: (Database) throws -> T) -> T? {
        do {
            return try write(durability: durability, body)
        } catch {
            var details = details
            details[.error] = error
            logger.error(failure, details)
            return nil
        }
    }

    /// Run a write in one transaction with the given durability, rethrowing a failure.
    ///
    /// The synchronization level is a property of the connection and cannot change inside a transaction, so it is set on the writer right before the transaction opens.
    ///
    func write<T>(durability: WriteDurability, _ body: (Database) throws -> T) throws -> T {
        try writer.writeWithoutTransaction { db in
            try writeTransaction(in: db, durability: durability, body)
        }
    }

    private func writeTransaction<T>(in db: Database, durability: WriteDurability, _ body: (Database) throws -> T) throws -> T {
        try db.execute(sql: durability.pragma)

        var result: T?
        try db.inTransaction {
            result = try body(db)
            return .commit
        }

        return result!
    }

    /// Checkpoint the write-ahead log so the file is complete on disk before the process goes away.
    public func checkpointForShutdown() {
        do {
            try writer.writeWithoutTransaction { db in
                try db.checkpoint(.passive)
            }
        } catch {
            logger.error("Could not checkpoint the metadata database.", [.error: error])
        }
    }

    ///
    /// Concurrent queue for synchronous database calls made from an `async` context, concurrent
    /// because the pool already serialises writes and runs reads in parallel.
    ///
    private let blockingCallQueue: DispatchQueue = {
        let queue = DispatchQueue(
            label: "com.nextcloud.desktopclient.fileprovider.database", qos: .userInitiated, attributes: .concurrent
        )
        queue.setSpecific(key: blockingCallQueueKey, value: ())
        return queue
    }()

    private static let blockingCallQueueKey = DispatchSpecificKey<Void>()

    /// Whether the caller is running on ``blockingCallQueue``.
    var isOnBlockingCallQueue: Bool {
        DispatchQueue.getSpecific(key: Self.blockingCallQueueKey) != nil
    }

    ///
    /// Run `work` on ``blockingCallQueue``, suspending the caller rather than blocking a thread of the
    /// cooperative pool while SQLite waits for the writer or for a free reader.
    ///
    /// `work` calls the synchronous methods of this type, each of which enters the database on its own, so it must not run inside another database access.
    ///
    public func perform<T: Sendable>(
        _ work: @escaping @Sendable (FilesDatabaseManager) -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            blockingCallQueue.async { continuation.resume(returning: work(self)) }
        }
    }

    // MARK: - Lookups

    public func anyItemMetadatasForAccount(_ account: String) -> Bool {
        read("Could not look up whether the account has any item metadata.", [.account: account]) { db in
            try !ItemMetadataRecord.filter(ItemMetadataRecord.Columns.account == account).isEmpty(db)
        } ?? false
    }

    public func itemMetadata(ocId: String) -> SendableItemMetadata? {
        read("Could not look up item metadata.", [.item: ocId]) { db in
            try self.itemMetadata(ocId: ocId, in: db)?.metadata
        } ?? nil
    }

    /// The stored rows for the given identifiers, keyed by identifier, with identifiers without a row absent, or `nil` when the read failed.
    func itemMetadatas(ocIds: [String]) -> [String: SendableItemMetadata]? {
        read("Could not look up item metadata by identifiers.") { db in
            try itemMetadatas(ocIds: ocIds, in: db).mapValues(\.metadata)
        }
    }

    public func itemMetadata(_ identifier: NSFileProviderItemIdentifier) -> SendableItemMetadata? {
        itemMetadata(ocId: identifier.rawValue)
    }

    /// Return whether metadata exists for any numeric WebDAV file ID received from notify-push.
    public func containsAnyItemMetadata(fileIds: Set<String>) -> Bool {
        guard !fileIds.isEmpty else {
            return false
        }

        return read("Could not look up item metadata by file identifiers.") { db in
            for chunk in Array(fileIds).chunked(into: Self.inClauseChunkSize) {
                if try !ItemMetadataRecord.filter(chunk.contains(ItemMetadataRecord.Columns.fileId)).isEmpty(db) {
                    return true
                }
            }

            return false
        } ?? false
    }

    ///
    /// Look up the item metadata by its account identifier and remote address.
    ///
    /// - Parameters:
    ///     - account: The account this item is scoped by.
    ///     - remoteURL: The full remote URL of the item as a `String`.
    ///
    /// - Returns: Metadata related to the item found by the parameters.
    ///
    public func itemMetadata(account: String, locatedAtRemoteUrl rawRemoteURL: String) -> SendableItemMetadata? {
        read("Could not look up item metadata by remote URL.", [.account: account, .url: rawRemoteURL]) { db in
            try self.itemMetadata(account: account, locatedAtRemoteUrl: rawRemoteURL, in: db)?.metadata
        } ?? nil
    }

    ///
    /// Fetch the metadata object for the root container of the given account.
    ///
    /// This is useful for when you have only the `NSFileProviderItemIdentifier.rootContainer` but no `ocId` to look up metadata by.
    ///
    public func rootItemMetadata(account: Account) -> SendableItemMetadata? {
        read("Could not look up the root item metadata.", [.account: account.ncKitAccount]) { db in
            try ItemMetadataRecord
                .filter(
                    ItemMetadataRecord.Columns.account == account.ncKitAccount
                        && ItemMetadataRecord.Columns.directory == true
                        && ItemMetadataRecord.Columns.path == Account.webDavFilesUrlSuffix
                )
                .order(ItemMetadataRecord.Columns.ocId)
                .fetchRecord(db, logger: logger)?
                .metadata
        } ?? nil
    }

    public func itemMetadatas(account: String) -> [SendableItemMetadata] {
        read("Could not fetch the account's item metadata.", [.account: account]) { db in
            try ItemMetadataRecord
                .filter(ItemMetadataRecord.Columns.account == account)
                .fetchRecords(db, logger: logger)
                .map(\.metadata)
        } ?? []
    }

    public func itemMetadatas(
        account: String, underServerUrl serverUrl: String
    ) -> [SendableItemMetadata] {
        read("Could not fetch the item metadata under a server URL.", [.account: account, .url: serverUrl]) { db in
            try ItemMetadataRecord
                .filter(
                    ItemMetadataRecord.Columns.account == account
                        && ItemMetadataRecord.hasServerUrl(equalTo: serverUrl, includingDescendants: true)
                )
                .fetchRecords(db, logger: logger)
                .map(\.metadata)
        } ?? []
    }

    // MARK: - Lookup workers

    func itemMetadata(ocId: String, in db: Database) throws -> ItemMetadataRecord? {
        try ItemMetadataRecord.filter(key: ocId).fetchRecord(db, logger: logger)
    }

    func itemMetadatas(ocIds: [String], in db: Database) throws -> [String: ItemMetadataRecord] {
        var recordsByOcId: [String: ItemMetadataRecord] = [:]

        for chunk in ocIds.chunked(into: Self.inClauseChunkSize) {
            for record in try ItemMetadataRecord.filter(chunk.contains(ItemMetadataRecord.Columns.ocId)).fetchRecords(db, logger: logger) {
                recordsByOcId[record.ocId] = record
            }
        }

        return recordsByOcId
    }

    /// The row at a logical address derived from a full remote URL. A live row wins over a deleted one at the same address.
    func itemMetadata(account: String, locatedAtRemoteUrl rawRemoteURL: String, in db: Database) throws -> ItemMetadataRecord? {
        guard var urlComponents = URLComponents(string: rawRemoteURL) else {
            logger.error("Failed to create URL components from raw remote URL.", [.account: account, .url: rawRemoteURL])
            return nil
        }

        // Clear everything which is not part of the path to be able to derive a prefix which is then removed from the original raw remote URL.
        urlComponents.fragment = nil
        urlComponents.query = nil
        urlComponents.path = ""

        guard let baseURL = urlComponents.url else {
            logger.error("Failed to derive base URL from components.", [.account: account, .url: rawRemoteURL])
            return nil
        }

        guard let basePrefix = baseURL.absoluteString.removingPercentEncoding else {
            logger.error("Failed to derive absolute string from base URL.", [.account: account, .url: rawRemoteURL])
            return nil
        }

        let index = rawRemoteURL.index(rawRemoteURL.startIndex, offsetBy: basePrefix.count)
        let rawRemotePath = rawRemoteURL.suffix(from: index)
        let pathComponents = rawRemotePath.split(separator: "/")

        // Get the file name but also take the possible fragment into consideration which is not part of a URL path but a file name.
        // Hence a .lastPathComponent does not work and the path must be split by its slashes.
        guard let fileNameSubstring = pathComponents.last else {
            return nil
        }

        let fileName = String(fileNameSubstring)

        // Derive the parent address by removing the last path component and discarding the fragment which may actually be part of the file name and not a URL fragment.
        let parentPathComponents = pathComponents.dropLast()
        let parentPath = "/\(parentPathComponents.joined(separator: "/"))"
        let rawParentURL = baseURL.absoluteString + parentPath

        return try ItemMetadataRecord
            .filter(ItemMetadataRecord.hasLocation(serverUrl: rawParentURL, fileName: fileName))
            .order(ItemMetadataRecord.Columns.deleted, ItemMetadataRecord.Columns.ocId)
            .fetchRecord(db, logger: logger)
    }

    func parentDirectoryMetadataForItem(_ itemMetadata: any ItemMetadata, in db: Database) throws -> ItemMetadataRecord? {
        try self.itemMetadata(account: itemMetadata.account, locatedAtRemoteUrl: itemMetadata.serverUrl, in: db)
    }

    ///
    /// Resolve the parent's "Always keep downloaded" flag for a metadata
    /// that is about to be persisted as a fresh row.
    ///
    /// Mirrors the inheritance applied to locally-created items in
    /// `Item+Create.swift` so a sibling appearing via remote enumeration
    /// acquires the same `contentPolicy` and Finder overlay without the user
    /// having to re-toggle the parent (#10054).
    ///
    /// Checking only the immediate parent is sufficient: the recursive
    /// enable in `Item.set(keepDownloaded:domain:)` sets the flag on every
    /// then-known descendant of the pinned ancestor, so every intermediate
    /// directory between the pin root and this new item is itself pinned.
    ///
    /// Falls back to the root container when no parent row exists at the
    /// item's `serverUrl` — items directly under the user's home are stored
    /// against a synthesised root keyed by ocId, not by serverUrl/fileName.
    ///
    func inheritedKeepDownloaded(for metadata: SendableItemMetadata) -> Bool {
        read("Could not look up the inherited keep-downloaded flag.", [.item: metadata.ocId]) { db in
            try inheritedKeepDownloaded(for: metadata, in: db)
        } ?? false
    }

    func inheritedKeepDownloaded(for metadata: SendableItemMetadata, in db: Database) throws -> Bool {
        if let parent = try parentDirectoryMetadataForItem(metadata, in: db) {
            return parent.keepDownloaded
        }

        if let root = try itemMetadata(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue, in: db) {
            return root.keepDownloaded
        }

        return false
    }

    // MARK: - Writing

    enum UploadCompletionError: Error {
        case attemptNoLongerApplies
        case metadataNotStored(SendableItemMetadata)
    }

    /// Commit the accepted content version and transfer state for the attempt that sent the edit.
    func recordSuccessfulUpload(
        _ attempted: SendableItemMetadata,
        remotePath: String? = nil,
        uploadedOcId: String?,
        etag: String?,
        modificationDate: Date,
        size: Int64
    ) throws -> SendableItemMetadata {
        var prepared: SendableItemMetadata?
        do {
            return try write(durability: .full) { db in
                guard let attemptID = attempted.session,
                      !attemptID.isEmpty,
                      var current = try itemMetadata(ocId: attempted.ocId, in: db),
                      !current.deleted,
                      current.status == Status.uploading.rawValue,
                      current.session == attemptID,
                      current.account == attempted.account,
                      current.hasSameRemotePath(as: remotePath ?? attempted.remotePath()) || uploadedOcId == current.ocId
                else { throw UploadCompletionError.attemptNoLongerApplies }
                if let uploadedOcId, !uploadedOcId.isEmpty, uploadedOcId != current.ocId {
                    throw UploadCompletionError.attemptNoLongerApplies
                }

                try current.updateChanges(db) {
                    $0.status = Status.normal.rawValue
                    $0.date = modificationDate
                    if let etag {
                        $0.etag = etag
                        $0.fileProviderContentVersion = etag
                    }
                    $0.size = size
                    $0.session = ""
                    $0.sessionError = ""
                    $0.sessionTaskIdentifier = 0
                    $0.downloaded = true
                    $0.uploaded = true
                    $0.syncTime = Date()
                    prepared = $0.metadata
                }
                return current.metadata
            }
        } catch {
            guard let prepared else { throw error }
            logger.error("Could not store accepted upload metadata.", [.item: attempted.ocId, .error: error])
            write("Could not settle the accepted upload attempt.", [.item: attempted.ocId]) { db in
                guard var current = try itemMetadata(ocId: attempted.ocId, in: db),
                      !current.deleted,
                      current.status == Status.uploading.rawValue,
                      current.session == attempted.session
                else { return }

                try current.updateChanges(db) {
                    $0.status = Status.normal.rawValue
                    $0.uploaded = true
                    $0.session = ""
                    $0.sessionError = ""
                    $0.sessionTaskIdentifier = 0
                    $0.syncTime = Date()
                }
            }
            throw UploadCompletionError.metadataNotStored(prepared)
        }
    }

    /// Persist `metadata`, evicting any other live row at its logical address first.
    func insertItemMetadata(_ metadata: SendableItemMetadata, in db: Database) throws {
        guard !metadata.ocId.isEmpty else {
            logger.error("Refusing to persist item metadata with empty ocId.", [.name: metadata.fileName, .url: metadata.serverUrl])
            return
        }
        try evictLogicalDuplicates(of: metadata, in: db)
        try ItemMetadataRecord(metadata).upsertRow(db)
        logger.debug("Added item metadata.", [.item: metadata.ocId, .name: metadata.fileName, .url: metadata.serverUrl])
    }

    private func isStaleFileListing(
        _ stored: ItemMetadataRecord,
        incoming: SendableItemMetadata,
        readStartedAt: Date?
    ) -> Bool {
        guard !stored.directory, let readStartedAt, stored.syncTime > readStartedAt else { return false }

        return stored.deleted
            || (stored.status == Status.uploadError.rawValue && stored.uploaded)
            || stored.etag != incoming.etag
            || !stored.hasSameLocation(as: incoming)
    }

    /// Rows of the listed directory which the listing no longer contains. A row already marked deleted is returned again, because its deletion stays to be reported until a delivered batch acknowledges it and removes the row.
    private func processItemMetadatasToDelete(
        existingMetadatas: [ItemMetadataRecord],
        updatedMetadatas: [SendableItemMetadata]
    ) -> [ItemMetadataRecord] {
        let updatedOcIds = Set(updatedMetadatas.map(\.ocId))
        var deletedMetadatas: [ItemMetadataRecord] = []

        for existingMetadata in existingMetadatas where !updatedOcIds.contains(existingMetadata.ocId) {
            // A rejected edit can be refreshed at another path without reporting it as deleted.
            guard !existingMetadata.hasPendingUpload,
                  existingMetadata.status != Status.uploadError.rawValue || !existingMetadata.uploaded
            else { continue }
            deletedMetadatas.append(existingMetadata)

            logger.debug("Deleting item metadata during update.", [.item: existingMetadata.ocId])
        }

        return deletedMetadatas
    }

    /// Follow a server rename so a failed upload can retry at the new address.
    private func relocatedFailedUpload(
        _ existing: ItemMetadataRecord,
        to incoming: SendableItemMetadata,
        readStartedAt: Date? = nil
    ) -> SendableItemMetadata? {
        if let readStartedAt, existing.syncTime > readStartedAt {
            return nil
        }

        guard existing.status == Status.uploadError.rawValue,
              existing.hasPendingUpload,
              existing.account == incoming.account,
              !existing.directory,
              !incoming.directory,
              !existing.hasSameLocation(as: incoming)
        else { return nil }

        var relocated = existing
        relocated.updateLocation(serverUrl: incoming.serverUrl, fileName: incoming.fileName)
        relocated.fileNameView = incoming.fileNameView
        relocated.name = incoming.name
        relocated.path = incoming.path
        relocated.syncTime = Date()
        return relocated.metadata
    }

    private func processItemMetadatasToUpdate(
        existingMetadatas: [ItemMetadataRecord],
        updatedMetadatas: [SendableItemMetadata],
        keepExistingDownloadState: Bool,
        listedWithoutStoredRow: Set<String>,
        readStartedAt: Date?,
        in db: Database
    ) throws -> (
        newMetadatas: [SendableItemMetadata],
        updatedMetadatas: [SendableItemMetadata],
        directoriesNeedingRename: [SendableItemMetadata],
        hasDeferredRemoteChanges: Bool
    ) {
        var returningNewMetadatas: [SendableItemMetadata] = []
        var returningUpdatedMetadatas: [SendableItemMetadata] = []
        var directoriesNeedingRename: [SendableItemMetadata] = []
        var hasDeferredRemoteChanges = false

        // Keyed once up front; the first occurrence of an identifier wins.
        var existingByOcId: [String: ItemMetadataRecord] = [:]
        existingByOcId.reserveCapacity(existingMetadatas.count)
        for existingMetadata in existingMetadatas where existingByOcId[existingMetadata.ocId] == nil {
            existingByOcId[existingMetadata.ocId] = existingMetadata
        }

        // `inheritedKeepDownloaded` depends on the item only through (account, parent serverUrl); every
        // child of a folder shares one serverUrl, so cache per serverUrl to collapse N parent lookups
        // (each a DB query) to one per distinct parent.
        var inheritedKeepDownloadedByServerUrl: [String: Bool] = [:]

        // Rows of listed items stored outside the listed folder, fetched in one pass instead of once per item.
        let storedElsewhereByOcId = try itemMetadatas(ocIds: updatedMetadatas.map(\.ocId).filter { existingByOcId[$0] == nil }, in: db)

        for var updatedMetadata in updatedMetadatas {
            let listedHere = existingByOcId[updatedMetadata.ocId]
            let stored = listedHere ?? storedElsewhereByOcId[updatedMetadata.ocId]
            if let stored, stored.hasPendingUpload {
                let relocated = relocatedFailedUpload(stored, to: updatedMetadata, readStartedAt: readStartedAt)
                if let relocated {
                    returningUpdatedMetadatas.append(relocated)
                }
                let retained = relocated ?? stored.metadata
                hasDeferredRemoteChanges = hasDeferredRemoteChanges
                    || !retained.hasSameLocation(as: updatedMetadata)
                    || !retained.isInSameDatabaseStoreableRemoteState(updatedMetadata)
                continue
            }
            if let stored, isStaleFileListing(stored, incoming: updatedMetadata, readStartedAt: readStartedAt) {
                throw NKError.staleRemoteRead
            }

            // Another listing stored this folder after this one checked for a second mount; the next listing decides where it belongs.
            if listedHere == nil, listedWithoutStoredRow.contains(updatedMetadata.ocId), storedElsewhereByOcId[updatedMetadata.ocId].map({ !$0.deleted }) == true {
                logger.debug("Leaving a folder another listing stored since the second-mount check.", [.item: updatedMetadata.ocId])
                continue
            }

            // A listed item stored at another path was moved here by the server: it keeps downloaded, visited and the pin, and like a new item it takes the server's transfer status.
            if let existingMetadata = stored,
               listedHere != nil || !existingMetadata.hasSameLocation(as: updatedMetadata)
            {
                let canRefreshFromServer = existingMetadata.status == Status.normal.rawValue
                    || (existingMetadata.status == Status.uploadError.rawValue && existingMetadata.uploaded)
                if listedHere == nil || (canRefreshFromServer && !existingMetadata.isInSameDatabaseStoreableRemoteState(updatedMetadata)) {
                    let pathChanged = !updatedMetadata.hasSameLocation(as: existingMetadata)

                    if updatedMetadata.directory, pathChanged {
                        directoriesNeedingRename.append(updatedMetadata)
                    }

                    updatedMetadata = existingMetadata.mergingRemoteMetadata(
                        updatedMetadata,
                        preserveVisitedDirectory: true,
                        preserveDownloadState: keepExistingDownloadState,
                        lock: pathChanged ? .clear : .preserveLocal
                    )

                    returningUpdatedMetadatas.append(updatedMetadata)

                    logger.debug("Updated existing item metadata.", [
                        .item: updatedMetadata.ocId,
                        .eTag: updatedMetadata.etag,
                        .name: updatedMetadata.fileName,
                        .syncTime: updatedMetadata.syncTime.description
                    ])
                } else {
                    logger.debug("Skipping item metadata update; same as existing, or still in transit.", [
                        .item: updatedMetadata.ocId,
                        .eTag: updatedMetadata.etag,
                        .name: updatedMetadata.fileName,
                        .syncTime: updatedMetadata.syncTime.description
                    ])
                }
            } else { // This is a new metadata
                // Inherit the parent's "Always keep downloaded" flag so a file surfacing here via remote enumeration acquires the same pin as its already-pinned siblings (#10054).
                if let cached = inheritedKeepDownloadedByServerUrl[updatedMetadata.serverUrl] {
                    updatedMetadata.keepDownloaded = cached
                } else {
                    let inherited = try inheritedKeepDownloaded(for: updatedMetadata, in: db)
                    inheritedKeepDownloadedByServerUrl[updatedMetadata.serverUrl] = inherited
                    updatedMetadata.keepDownloaded = inherited
                }

                returningNewMetadatas.append(updatedMetadata)

                logger.debug("Created new item metadata during update.", [.item: updatedMetadata.ocId])
            }
        }

        return (
            returningNewMetadatas,
            returningUpdatedMetadatas,
            directoriesNeedingRename,
            hasDeferredRemoteChanges
        )
    }

    /// ONLY HANDLES UPDATES FOR IMMEDIATE CHILDREN
    /// (in case of directory renames/moves, the changes are recursed down)
    ///
    /// Everything, including the renames of moved directories, happens in one transaction. The rows are server-derived, so the write is relaxed.
    ///
    /// - Parameter storedAtListingStart: When the listing was requested, and the remote path of every row then stored at the path read or directly below it, keyed by identifier. A listing which would move such a row that another write moved away since then writes nothing and returns `nil`, because it may be older than that write.
    public func depth1ReadUpdateItemMetadatas(
        account: String,
        serverUrl: String,
        updatedMetadatas: [SendableItemMetadata],
        keepExistingDownloadState: Bool,
        preserveDeletedTarget: Bool = false,
        recordVisit: Bool = true,
        listedWithoutStoredRow: Set<String> = [],
        storedAtListingStart: (time: Date, paths: [String: String])? = nil
    ) -> ChangeSet? {
        do {
            return try reconcileDepth1Read(
                account: account,
                serverUrl: serverUrl,
                updatedMetadatas: updatedMetadatas,
                keepExistingDownloadState: keepExistingDownloadState,
                preserveDeletedTarget: preserveDeletedTarget,
                recordVisit: recordVisit,
                listedWithoutStoredRow: listedWithoutStoredRow,
                storedAtListingStart: storedAtListingStart,
                readStartedAt: nil
            )
        } catch {
            logger.error("Could not update any item metadatas.", [.account: account, .url: serverUrl, .error: error])
            return nil
        }
    }

    func reconcileDepth1Read(
        account: String,
        serverUrl: String,
        updatedMetadatas: [SendableItemMetadata],
        keepExistingDownloadState: Bool,
        preserveDeletedTarget: Bool,
        recordVisit: Bool,
        listedWithoutStoredRow: Set<String>,
        storedAtListingStart: (time: Date, paths: [String: String])?,
        readStartedAt: Date?
    ) throws -> ChangeSet {
        try write(durability: .relaxed) { db in
            if let storedAtListingStart {
                let listedByOcId = Dictionary(
                    updatedMetadatas.filter { storedAtListingStart.paths[$0.ocId] != nil }.map { ($0.ocId, $0) },
                    uniquingKeysWith: { first, _ in first }
                )

                for chunk in Array(listedByOcId.keys).chunked(into: Self.inClauseChunkSize) {
                    let writtenSince = try ItemMetadataRecord
                        .filter(keys: chunk)
                        .filter(
                            ItemMetadataRecord.Columns.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue
                                && ItemMetadataRecord.Columns.deleted == false
                                && !ItemMetadataRecord.syncedBefore(storedAtListingStart.time)
                        )
                        .fetchRecords(db, logger: logger)

                    let movedAway = writtenSince.first { stored in
                        guard let listed = listedByOcId[stored.ocId], let pathAtListingStart = storedAtListingStart.paths[stored.ocId] else {
                            return false
                        }

                        return !stored.hasSameRemotePath(as: pathAtListingStart) && !stored.hasSameLocation(as: listed)
                    }

                    if let movedAway {
                        logger.info("Deferring a listing that would undo a newer move.", [.item: movedAway.ocId, .url: serverUrl])
                        throw NKError.staleRemoteRead
                    }
                }
            }

            // Find the metadatas that we previously knew to be on the server for this account
            // (we need to check if they were uploaded to prevent deleting ignored/lock files)
            //
            // - the ones that do exist remotely still are either the same or have been updated
            // - the ones that don't have been deleted
            var cleanServerUrl = serverUrl
            if cleanServerUrl.last == "/" {
                cleanServerUrl.removeLast()
            }

            var updatedChildMetadatas = updatedMetadatas

            let readTargetMetadata: SendableItemMetadata? = if let targetMetadata = updatedMetadatas.first {
                if targetMetadata.directory {
                    updatedChildMetadatas.removeFirst()
                } else {
                    targetMetadata
                }
            } else {
                nil
            }

            let placesReadTarget = try readTargetMetadata.map { target in
                try target.directory && (!preserveDeletedTarget || itemMetadata(ocId: target.ocId, in: db)?.deleted != true)
            } ?? false

            // Another folder stored at the path read is parked before the stored children are collected, so its children are not taken for those of the folder read.
            if placesReadTarget, let readTargetMetadata {
                try parkDirectories(at: readTargetMetadata.serverUrl, fileName: readTargetMetadata.fileName, otherThan: readTargetMetadata.ocId, in: db)
            }

            let existingMetadatas = try ItemMetadataRecord
                .filter(
                    // Don't worry — root will be updated at the end of this method if is the target
                    ItemMetadataRecord.Columns.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue
                        && ItemMetadataRecord.hasServerUrl(equalTo: cleanServerUrl, includingDescendants: false)
                        && ItemMetadataRecord.Columns.account == account
                        && ItemMetadataRecord.Columns.uploaded == true
                )
                .fetchRecords(db, logger: logger)

            // Stamped so the working-set derivation finds the deletion by date should the batch carrying it be lost.
            let deletionTime = Date()
            let rowsNoLongerListed = processItemMetadatasToDelete(
                existingMetadatas: existingMetadatas,
                updatedMetadatas: updatedChildMetadatas
            )
            if let readStartedAt,
               rowsNoLongerListed.contains(where: { !$0.directory && !$0.deleted && $0.syncTime > readStartedAt })
            {
                throw NKError.staleRemoteRead
            }
            let metadatasToDelete = rowsNoLongerListed.map {
                var metadata = $0.metadata
                metadata.deleted = true
                metadata.syncTime = deletionTime
                return metadata
            }

            let metadatasToChange = try processItemMetadatasToUpdate(
                existingMetadatas: existingMetadatas,
                updatedMetadatas: updatedChildMetadatas,
                keepExistingDownloadState: keepExistingDownloadState,
                listedWithoutStoredRow: listedWithoutStoredRow,
                readStartedAt: readStartedAt,
                in: db
            )

            var metadatasToUpdate = metadatasToChange.updatedMetadatas
            var metadatasToCreate = metadatasToChange.newMetadatas
            let directoriesNeedingRename = metadatasToChange.directoriesNeedingRename

            var movedDescendants: [SendableItemMetadata] = []

            // Its placement moves the stored row of the folder read, so whether that row moves is taken first to report the move.
            let readTargetMoved = try placesReadTarget && readTargetMetadata.map { target in
                try target.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue && directoryMetadata(ocId: target.ocId, in: db).map { !$0.hasSameLocation(as: target) } == true
            } == true

            // The folder read is placed first, so its own descendants are below it before its listed subfolders are placed.
            if placesReadTarget, let readTargetMetadata {
                movedDescendants += try placeDirectory(readTargetMetadata, in: db)
            }

            // A moved folder takes its own descendants along, and a folder moved or created here first parks any other folder stored at its path.
            for metadata in directoriesNeedingRename + metadatasToCreate where metadata.directory {
                movedDescendants += try placeDirectory(metadata, in: db)
            }

            // A moved descendant is reported as stored once every folder is placed, unless it is written as listed, deleted, or moved on by a later placement.
            var reportedOcIds = Set((updatedChildMetadatas + metadatasToDelete).map(\.ocId))
            let storedDescendants = try itemMetadatas(ocIds: movedDescendants.map(\.ocId), in: db)
            metadatasToUpdate += movedDescendants.compactMap { moved in
                storedDescendants[moved.ocId].flatMap { stored in
                    !stored.deleted && stored.hasSameLocation(as: moved) && reportedOcIds.insert(moved.ocId).inserted ? stored.metadata : nil
                }
            }

            var visitToRecord: String?

            if var readTargetMetadata {
                if readTargetMetadata.directory, recordVisit {
                    readTargetMetadata.visitedDirectory = true
                }

                if let existing = try itemMetadata(ocId: readTargetMetadata.ocId, in: db) {
                    // A folder fetch publishes a deleted directory only after its downloads succeed.
                    let canUpdateTarget = !preserveDeletedTarget || !existing.deleted

                    if readTargetMetadata.directory, !recordVisit {
                        readTargetMetadata.visitedDirectory = existing.visitedDirectory
                    }

                    // `visitedDirectory` is local-only, so it takes no part in the remote-state
                    // comparison and is recorded separately from `metadatasToUpdate`, which is also
                    // the change set handed to the framework.
                    if canUpdateTarget, readTargetMetadata.directory, recordVisit, !existing.visitedDirectory {
                        visitToRecord = readTargetMetadata.ocId
                    }

                    readTargetMetadata.keepPermissionsListedByParent(from: existing)

                    if canUpdateTarget,
                       existing.status == Status.normal.rawValue,
                       readTargetMoved || !existing.isInSameDatabaseStoreableRemoteState(readTargetMetadata)
                    {
                        logger.info("Depth 1 read target changed: \(readTargetMetadata.ocId)")
                        readTargetMetadata = existing.mergingRemoteMetadata(
                            readTargetMetadata,
                            preserveVisitedDirectory: false,
                            preserveDownloadState: keepExistingDownloadState,
                            lock: .useIncoming
                        )
                        metadatasToUpdate.insert(readTargetMetadata, at: 0)
                    }
                } else {
                    logger.info("Depth 1 read target is new: \(readTargetMetadata.ocId)")
                    // Inherit from the parent so a directory appearing here via remote enumeration (e.g. created on the server while the user already pinned its parent) picks up the same pin as siblings (#10054).
                    readTargetMetadata.keepDownloaded = try inheritedKeepDownloaded(for: readTargetMetadata, in: db)
                    metadatasToCreate.insert(readTargetMetadata, at: 0)
                }
            }

            // Evict any logical-address duplicates before persisting fresh
            // payloads, so an ocId rotation (or rename whose target collides
            // with a third row) does not leave two non-deleted siblings at
            // the same `(account, serverUrl, fileName)`.
            for metadata in metadatasToCreate {
                try evictLogicalDuplicates(of: metadata, in: db)
            }
            for metadata in metadatasToUpdate {
                try evictLogicalDuplicates(of: metadata, in: db)
            }

            // Mark deletions by key, so a row parked above keeps the location it was parked at.
            for chunk in metadatasToDelete.map(\.ocId).chunked(into: Self.inClauseChunkSize) {
                try ItemMetadataRecord
                    .filter(keys: chunk)
                    .updateAll(
                        db,
                        ItemMetadataRecord.Columns.deleted.set(to: true),
                        ItemMetadataRecord.Columns.syncTime.set(to: deletionTime.timeIntervalSinceReferenceDate)
                    )
            }

            for metadata in metadatasToUpdate + metadatasToCreate {
                try ItemMetadataRecord(metadata).upsertRow(db)
            }

            if let visitToRecord {
                try ItemMetadataRecord
                    .filter(key: visitToRecord)
                    .updateAll(db, ItemMetadataRecord.Columns.visitedDirectory.set(to: true))
            }

            // Deletions are returned as stored, so a caller that writes them back keeps a parked folder at its holding name.
            let storedDeletions = try itemMetadatas(ocIds: metadatasToDelete.map(\.ocId), in: db)

            var changes = ChangeSet(
                created: metadatasToCreate,
                updated: metadatasToUpdate,
                deleted: metadatasToDelete.map { storedDeletions[$0.ocId]?.metadata ?? $0 },
                alreadyDeletedOcIds: Set(rowsNoLongerListed.filter(\.deleted).map(\.ocId))
            )
            changes.hasDeferredRemoteChanges = metadatasToChange.hasDeferredRemoteChanges
            return changes
        }
    }

    /// Update the transfer status. Starting an edited upload assigns a fresh attempt ID.
    public func setStatusForItemMetadata(
        _ metadata: SendableItemMetadata,
        status: Status
    ) -> SendableItemMetadata? {
        write("Could not update status for item metadata.", [.item: metadata.ocId, .eTag: metadata.etag, .name: metadata.fileName]) { db in
            guard var record = try itemMetadata(ocId: metadata.ocId, in: db) else {
                logger.debug("Cannot update the status of a missing item.", [.item: metadata.ocId])
                return nil
            }

            record.status = status.rawValue
            if record.isDownload {
                record.downloaded = false
            } else if record.isUpload {
                record.uploaded = false
            }
            if status == .uploading {
                record.session = UUID().uuidString
            }

            try record.upsertRow(db)

            logger.debug("Updated status for item metadata.", [
                .item: metadata.ocId,
                .eTag: metadata.etag,
                .name: metadata.fileName,
                .syncTime: metadata.syncTime
            ])

            return record.metadata
        } ?? nil
    }

    /// Mark the attempt that sent the edit as failed while preserving other local state.
    func recordUploadFailure(
        _ attempted: SendableItemMetadata,
        errorDescription: String,
        staleLockToken: String?,
        serverVersionConflict: Bool
    ) {
        write("Could not record upload failure.", [.item: attempted.ocId]) { db in
            guard let attemptID = attempted.session,
                  !attemptID.isEmpty,
                  var record = try itemMetadata(ocId: attempted.ocId, in: db),
                  !record.deleted,
                  record.status == Status.uploading.rawValue,
                  record.session == attemptID
            else { return }

            try record.updateChanges(db) {
                $0.status = Status.uploadError.rawValue
                $0.session = ""
                $0.sessionError = errorDescription
                if serverVersionConflict {
                    // File Provider keeps the rejected edit. Enumeration can refresh the server copy.
                    $0.uploaded = true
                    $0.syncTime = Date()
                }
                if let staleLockToken, $0.lockToken == staleLockToken {
                    $0.lockToken = nil
                }
            }
        }
    }

    /// Persist `metadata`, evicting any other live row at its logical address first.
    ///
    /// - Parameter durability: ``WriteDurability/full`` unless the row only mirrors the server.
    ///
    public func addItemMetadata(_ metadata: SendableItemMetadata, durability: WriteDurability = .full) {
        write("Failed to add item metadata.", [.item: metadata.ocId, .name: metadata.fileName, .url: metadata.serverUrl], durability: durability) { db in
            try insertItemMetadata(metadata, in: db)
        }
    }

    /// Reconcile a single server item against the current row in the same transaction as the write.
    func reconcileItemMetadataFromRemoteRead(
        _ received: SendableItemMetadata,
        readStartedAt: Date,
        isCancelled: @Sendable @escaping () -> Bool
    ) async throws -> (metadata: SendableItemMetadata, changes: ChangeSet) {
        // GRDB's async writer handles Swift task cancellation while waiting for the writer.
        try await writer.writeWithoutTransaction { db in
            var prepared: (metadata: SendableItemMetadata, changes: ChangeSet)?
            do {
                return try self.writeTransaction(in: db, durability: .full) { db in
                    guard !isCancelled() else { throw CancellationError() }

                    let metadata: SendableItemMetadata
                    let changes: ChangeSet
                    if let existing = try self.itemMetadata(ocId: received.ocId, in: db) {
                        let relocated = self.relocatedFailedUpload(existing, to: received)
                        if existing.hasPendingUpload, relocated == nil {
                            return (existing.metadata, ChangeSet())
                        }
                        // An upload or lock change can finish while PROPFIND is in flight.
                        guard existing.syncTime <= readStartedAt else {
                            throw NKError.staleRemoteRead
                        }
                        metadata = relocated ?? existing.mergingRemoteMetadata(
                            received,
                            preserveVisitedDirectory: true,
                            preserveDownloadState: true,
                            lock: .preserveLocal
                        )
                        changes = ChangeSet(updated: [metadata])
                    } else {
                        var newMetadata = received
                        newMetadata.keepDownloaded = try self.inheritedKeepDownloaded(for: received, in: db)
                        metadata = newMetadata
                        changes = ChangeSet(created: [metadata])
                    }

                    // File Provider can retry a failed upload at the reported address once it is persisted.
                    if !metadata.hasPendingUpload {
                        prepared = (metadata, changes)
                    }
                    _ = try self.placeDirectory(metadata, in: db)
                    try self.insertItemMetadata(metadata, in: db)
                    // Progress can be cancelled before its handler cancels the Swift task.
                    guard !isCancelled() else { throw CancellationError() }
                    return (metadata, changes)
                }
            } catch {
                if error is CancellationError || isCancelled() {
                    throw CancellationError()
                }
                guard let prepared else { throw error }
                // A single-item lookup can still return the reconciled result if caching fails.
                self.logger.error("Could not persist remote item metadata.", [.item: received.ocId, .error: error])
                return prepared
            }
        }
    }

    /// Set the given `downloaded` and `visitedDirectory` values of several rows in one write transaction, leaving every other column and every missing row untouched; a failure discards the whole batch.
    ///
    /// - Parameter durability: ``WriteDurability/full`` unless the flags only mirror the system's materialized set, which the next reconciliation pass rebuilds.
    ///
    func setMaterializationStates(_ states: [(ocId: String, downloaded: Bool?, visitedDirectory: Bool?)], durability: WriteDurability = .full) {
        guard !states.isEmpty else { return }

        write("Failed to update the materialization state of item metadata records.", durability: durability) { db in
            for state in states {
                var assignments = [ColumnAssignment]()

                if let downloaded = state.downloaded {
                    assignments.append(ItemMetadataRecord.Columns.downloaded.set(to: downloaded))
                }

                if let visitedDirectory = state.visitedDirectory {
                    assignments.append(ItemMetadataRecord.Columns.visitedDirectory.set(to: visitedDirectory))
                }

                guard !assignments.isEmpty else { continue }

                try ItemMetadataRecord
                    .filter(key: state.ocId)
                    .updateAll(db, assignments)
            }
        }
    }

    /// Records that the provider returned `.excludedFromSync` for an item.
    ///
    /// The marker is stored separately from item metadata so remote enumeration and
    /// materialization updates cannot overwrite it before the system calls `deleteItem`.
    ///
    /// - Parameter ocId: The file provider item identifier to mark.
    /// - Returns: `true` when the marker was stored successfully.
    @discardableResult
    func markItemAsExcludedFromSync(ocId: String) -> Bool {
        write("Could not mark item as excluded from sync.", [.item: ocId]) { db in
            try ExcludedFromSyncItemRecord(ocId: ocId).upsert(db)
            return true
        } ?? false
    }

    /// Returns whether an item is awaiting the deletion callback caused by `.excludedFromSync`, or `false` when the database cannot be read.
    /// - Parameter ocId: The file provider item identifier to look up.
    func isItemExcludedFromSync(ocId: String) -> Bool {
        (try? excludedFromSyncMarkerExists(ocId: ocId)) ?? false
    }

    /// Returns whether an item is awaiting the deletion callback caused by `.excludedFromSync`.
    ///
    /// Throws when the database cannot be read, so a caller about to delete on the server can refuse instead of treating an excluded item as an ordinary deletion.
    ///
    func excludedFromSyncMarkerExists(ocId: String) throws -> Bool {
        try writer.read { db in
            try ExcludedFromSyncItemRecord.exists(db, key: ocId)
        }
    }

    /// Removes the durable exclusion marker after local metadata deletion succeeds.
    /// - Parameter ocId: The file provider item identifier whose marker should be removed.
    /// - Returns: `true` when the marker was removed successfully or was already absent.
    @discardableResult
    func removeExcludedFromSyncMarker(ocId: String) -> Bool {
        write("Could not remove excluded-from-sync marker.", [.item: ocId]) { db in
            _ = try ExcludedFromSyncItemRecord.deleteOne(db, key: ocId)
            return true
        } ?? false
    }

    /// One entry of a bundle as this client last wrote or downloaded it: the server etag, and the local size and modification date the file had then.
    typealias BundleSyncBaseEntry = (etag: String, directory: Bool, size: Int64, modificationDate: Double)

    /// The `size` of a bundle's own base row when its entries are trusted.
    static let bundleBaseTrusted: Int64 = 0

    /// The `size` of a bundle's own base row while its entries come from a download which the local bundle has not yet shown to hold.
    static let bundleBaseUnconfirmedDownload: Int64 = 1

    /// The `size` of a bundle's own base row while the download requested after a conflict has not arrived.
    static let bundleBaseAwaitingDownloadAfterConflict: Int64 = 2

    /// The `size` of a bundle's own base row while the download requested after a second conflict on an unconfirmed download has not arrived. That download is trusted, so that saves which rewrite every file end the conflicts.
    static let bundleBaseAwaitingDownloadAfterRepeatedConflict: Int64 = 3

    /// A local size or date which is unknown, so that the entry is uploaded again.
    static let bundleBaseUnknownLocalValue: Int64 = -1

    /// Returns the entries of a bundle as this client last wrote or downloaded them, keyed by NFC path relative to the bundle, or `nil` when the database cannot be read.
    ///
    /// An empty result means this client never transferred the bundle. The bundle itself is the entry with the empty path.
    func bundleSyncBase(ocId: String) -> [String: BundleSyncBaseEntry]? {
        read("Could not read the synchronized entries of a bundle.", [.item: ocId]) { db in
            try BundleSyncBaseRecord
                .filter(Column("ocId") == ocId)
                .fetchAll(db)
                .reduce(into: [:]) { $0[$1.path] = ($1.etag, $1.directory, $1.size, $1.modificationDate) }
        }
    }

    /// Whether a folder with synchronized entries is still named as a bundle or package, as its type reported to the system says. Renamed to anything else, it is a folder of items for the system.
    private static func keepsPackageName(_ metadata: SendableItemMetadata) -> Bool {
        Item.isBundleOrPackage(contentType: Item.contentType(for: metadata), filename: Item.filename(for: metadata))
    }

    /// A test whether a row lies inside a bundle or package which this client transfers as one unit.
    ///
    /// The system knows such a bundle as one item, so what lies inside it is no item of the system. A bundle counts once it has synchronized entries, which this client records when it creates, changes or downloads the bundle as one unit, and while its name still declares a bundle or package. A folder the system synchronizes item by item has none, even when an app declaring its type as a package is installed later, so its contents stay items of the system.
    ///
    /// - Parameter includingPackages: Whether the test also holds for the bundle or package itself.
    func insidePackageTest(includingPackages: Bool = false) -> @Sendable (SendableItemMetadata) -> Bool {
        let rootPaths: [String] = read("Could not read the bundles transferred as one unit.") { db in
            let ocIds = try BundleSyncBaseRecord.select(Column("ocId"), as: String.self).distinct().fetchAll(db)

            return try ItemMetadataRecord
                .filter(ocIds.contains(ItemMetadataRecord.Columns.ocId) && ItemMetadataRecord.Columns.deleted == false)
                .fetchRecords(db, logger: logger)
                .map(\.metadata)
                .filter(Self.keepsPackageName)
                .map { $0.remotePath() + "/" }
        } ?? []

        return { metadata in
            let path = (includingPackages ? metadata.remotePath() : metadata.serverUrl) + "/"
            return rootPaths.contains { path.hasPrefix($0) }
        }
    }

    /// Whether the folder is a bundle or package which this client transfers as one unit, so the system knows it as one item, like ``insidePackageTest()``.
    func isPackage(_ metadata: SendableItemMetadata) -> Bool {
        metadata.directory && Self.keepsPackageName(metadata) && read("Could not look up a bundle transferred as one unit.", [.item: metadata.ocId]) { db in
            try !BundleSyncBaseRecord.filter(Column("ocId") == metadata.ocId).isEmpty(db)
        } ?? false
    }

    /// Records one entry of a bundle after this client wrote it to the server.
    ///
    /// - Parameter durability: ``WriteDurability/relaxed`` for entries inside the bundle, because a lost row only makes the next modification of the bundle a conflict.
    @discardableResult
    func setBundleSyncBaseEntry(ocId: String, path: String, entry: BundleSyncBaseEntry, durability: WriteDurability = .relaxed) -> Bool {
        write("Could not record a synchronized bundle entry.", [.item: ocId, .name: path], durability: durability) { db in
            try BundleSyncBaseRecord(ocId: ocId, path: path, etag: entry.etag, directory: entry.directory, size: entry.size, modificationDate: entry.modificationDate).upsert(db)
            return true
        } ?? false
    }

    /// Removes the entry at `path` of a bundle and every entry below it, after this client deleted them on the server.
    @discardableResult
    func removeBundleSyncBaseEntries(ocId: String, path: String) -> Bool {
        write("Could not remove synchronized bundle entries.", [.item: ocId, .name: path], durability: .relaxed) { db in
            // "0" follows "/" in byte order, so the range holds exactly the paths below `path`.
            try BundleSyncBaseRecord
                .filter(Column("ocId") == ocId && (Column("path") == path || (Column("path") > path + "/" && Column("path") < path + "0")))
                .deleteAll(db)
            return true
        } ?? false
    }

    /// Replaces all entries of a bundle, after this client downloaded the whole bundle.
    @discardableResult
    func replaceBundleSyncBase(ocId: String, entries: [String: BundleSyncBaseEntry]) -> Bool {
        write("Could not record a downloaded bundle.", [.item: ocId]) { db in
            try BundleSyncBaseRecord.filter(Column("ocId") == ocId).deleteAll(db)

            for (path, entry) in entries {
                try BundleSyncBaseRecord(ocId: ocId, path: path, etag: entry.etag, directory: entry.directory, size: entry.size, modificationDate: entry.modificationDate).insert(db)
            }

            return true
        } ?? false
    }

    /// Stores a page and its optional target in one transaction, preserving local metadata.
    /// Returns the metadata for the children after commit, or `nil` if the transaction fails.
    ///
    /// `cachedSince` is when the server listed the result set the page is cut from. A child whose row was stored after it is newer than the page: the row stays as it is and is returned as stored, unless it is a tombstone, which is left out.
    func persistPaginatedMetadata(
        target: SendableItemMetadata?,
        children: [SendableItemMetadata],
        cachedSince: Date? = nil,
        readStartedAt: Date? = nil
    ) -> [SendableItemMetadata]? {
        var currentItem: SendableItemMetadata?
        do {
            return try write(durability: .relaxed) { db in
                if let target {
                    currentItem = target
                    _ = try addItemMetadataPreservingLocalState(
                        target,
                        isTargetDirectory: target.directory,
                        readStartedAt: readStartedAt,
                        in: db
                    )
                }

                let savedChildren = try children.compactMap { child -> SendableItemMetadata? in
                    currentItem = child
                    return try addItemMetadataPreservingLocalState(
                        child,
                        cachedSince: cachedSince,
                        readStartedAt: readStartedAt,
                        in: db
                    )
                }
                currentItem = nil
                return savedChildren
            }
        } catch {
            logger.error("Failed to persist paginated item metadata.", [
                .item: currentItem?.ocId,
                .name: currentItem?.fileName,
                .url: currentItem?.serverUrl ?? target?.remotePath() ?? children.first?.serverUrl,
                .error: error
            ])
            return nil
        }
    }

    /// Preserves local pin, download and lock state, and visit state for child directories only.
    private func addItemMetadataPreservingLocalState(
        _ metadata: SendableItemMetadata,
        isTargetDirectory: Bool = false,
        cachedSince: Date? = nil,
        readStartedAt: Date?,
        in db: Database
    ) throws -> SendableItemMetadata? {
        var toWrite = metadata
        var unchangedSince: Int64?

        if let existing = try itemMetadata(ocId: metadata.ocId, in: db) {
            let newerThanCachedPage = cachedSince.map { existing.syncTime > $0 } ?? false
            if newerThanCachedPage || isStaleFileListing(existing, incoming: metadata, readStartedAt: readStartedAt) {
                guard !existing.deleted else { return nil }
                if !existing.directory,
                   existing.serverUrl.precomposedStringWithCanonicalMapping != metadata.serverUrl.precomposedStringWithCanonicalMapping
                {
                    return nil
                }
                return existing.metadata
            }

            // A listing describes the server copy while the local edit is still pending.
            if existing.hasPendingUpload {
                guard let relocated = relocatedFailedUpload(existing, to: metadata, readStartedAt: readStartedAt) else {
                    return existing.metadata
                }
                try insertItemMetadata(relocated, in: db)
                return relocated
            }

            toWrite = existing.mergingRemoteMetadata(
                metadata,
                preserveVisitedDirectory: !isTargetDirectory,
                preserveDownloadState: true,
                lock: .preserveLocal
            )
            if isTargetDirectory {
                toWrite.keepPermissionsListedByParent(from: existing)
            }

            // The remote state the system already received is unchanged. A write which
            // happens anyway, to record a visit, must carry the reported mark past its
            // new stamp, or the row comes back as a working-set change.
            let remoteStateUnchanged = !existing.deleted
                && existing.status == Status.normal.rawValue
                && existing.hasSameLocation(as: toWrite)
                && existing.isInSameDatabaseStoreableRemoteState(toWrite)

            if remoteStateUnchanged {
                // An ocId lookup can find a moved or deleted row, so check location and deletion state.
                // Compare visitedDirectory separately because it is local-only.
                // Writing other non-normal rows resets their state.
                if existing.visitedDirectory == toWrite.visitedDirectory {
                    logger.debug("Skipping item metadata write; database already holds this remote state.", [.item: toWrite.ocId, .name: toWrite.fileName])

                    // The row is not rewritten, but it was listed: a listing concludes about the
                    // children it did not return by the stamp of the ones it did, so the stamp moves
                    // on its own, and the reported mark moves with it.
                    let unchangedRevision = try revision(ocId: toWrite.ocId, in: db)
                    try ItemMetadataRecord
                        .filter(key: toWrite.ocId)
                        .updateAll(db, ItemMetadataRecord.Columns.syncTime.set(to: max(toWrite.syncTime, existing.syncTime).timeIntervalSinceReferenceDate))
                    toWrite.syncTime = max(toWrite.syncTime, existing.syncTime)
                    if let unchangedRevision {
                        try carryReportedMark(ocId: toWrite.ocId, unchangedSince: unchangedRevision, in: db)
                    }
                    return toWrite
                }

                unchangedSince = try revision(ocId: existing.ocId, in: db)
            }
        } else {
            // The ocId lookup missed. Before falling back to defaults from the
            // server payload, look for a single non-deleted, non-local-lock row
            // at the same logical address — an ocId rotation (restore-from-
            // trash, recreate during reconnect, upload finalizer assigning a
            // new server-side ocId) leaves the local-only state on the previous
            // row, and #9923's preservation contract would otherwise silently
            // drop `keepDownloaded`, `downloaded`, `visitedDirectory`, and
            // `lockToken`. Only carry over when exactly one candidate exists:
            // multiple candidates mean the DB is already in the duplicated
            // state and choosing one would risk merging from the row about to
            // be evicted. Eviction in `insertItemMetadata` will then prune the
            // prior row in the same write that persists the fresh one.
            let logicalCandidates = try ItemMetadataRecord
                .filter(
                    ItemMetadataRecord.hasLocation(serverUrl: metadata.serverUrl, fileName: metadata.fileName)
                        && ItemMetadataRecord.Columns.deleted == false
                        && ItemMetadataRecord.Columns.isLockFileOfLocalOrigin == false
                )
                .fetchRecords(db, logger: logger)

            if logicalCandidates.count == 1, let existing = logicalCandidates.first {
                toWrite = existing.mergingRemoteMetadata(
                    metadata,
                    preserveVisitedDirectory: !isTargetDirectory,
                    preserveDownloadState: true,
                    lock: .preserveLocal
                )
            } else {
                // No prior row at this ocId or logical address: this is a
                // genuinely new item. Inherit the parent's "Always keep
                // downloaded" flag so a file surfacing here via remote
                // enumeration acquires the same pin as its already-pinned
                // siblings (#10054).
                toWrite.keepDownloaded = try inheritedKeepDownloaded(for: metadata, in: db)
            }
        }

        _ = try placeDirectory(toWrite, in: db)
        try insertItemMetadata(toWrite, in: db)

        // The rewrite raises the revision although nothing the system sees changed: the remote state is the same and the local flags were carried over. A row the system already had therefore stays reported. The container of a paginated listing depends on this, it is rewritten on every visit but never handed over.
        if let unchangedSince {
            try carryReportedMark(ocId: toWrite.ocId, unchangedSince: unchangedSince, in: db)
        }

        return toWrite
    }

    ///
    /// Mark an item as deleted.
    ///
    /// This is a soft delete and does not actually delete data for which there is ``removeItemMetadata(ocId:)``.
    ///
    /// - Parameters:
    ///     - ocId: The unique identifier of the item.
    ///
    @discardableResult public func deleteItemMetadata(ocId: String) -> Bool {
        write("Could not mark item as deleted.", [.item: ocId]) { db in
            try ItemMetadataRecord
                .filter(key: ocId)
                .updateAll(db, ItemMetadataRecord.Columns.deleted.set(to: true))
            try BundleSyncBaseRecord.filter(Column("ocId") == ocId).deleteAll(db)
            logger.debug("Marked item as deleted.", [.item: ocId])
            return true
        } ?? false
    }

    ///
    /// Hard delete an item.
    ///
    /// Unlike ``deleteItemMetadata(ocId:)``, this actually deletes a data record.
    ///
    /// - Parameters:
    ///     - ocId: The unique identifier of the item.
    ///
    public func removeItemMetadata(ocId: String) {
        write("Could not remove item metadata.", [.item: ocId]) { db in
            _ = try ItemMetadataRecord.deleteOne(db, key: ocId)
            logger.debug("Removed item metadata from database.", [.item: ocId])
        }
    }

    public func renameItemMetadata(ocId: String, newServerUrl: String, newFileName: String) {
        write("Could not rename filename of item metadata with ocID: \(ocId) to proposed name \(newFileName) at proposed serverUrl \(newServerUrl).") { db in
            try renameItemMetadata(ocId: ocId, newServerUrl: newServerUrl, newFileName: newFileName, in: db)
        }
    }

    func renameItemMetadata(ocId: String, newServerUrl: String, newFileName: String, in db: Database) throws {
        guard var itemMetadata = try itemMetadata(ocId: ocId, in: db) else {
            logger.error("Could not find an item with ocID \(ocId) to rename to \(newFileName)")
            return
        }

        let oldFileName = itemMetadata.fileName
        let oldServerUrl = itemMetadata.serverUrl

        itemMetadata.updateLocation(serverUrl: newServerUrl, fileName: newFileName)
        itemMetadata.fileNameView = newFileName
        itemMetadata.lockToken = nil
        // Stamped, so a listing of the new parent started before the move does not take the row for one it never returned.
        itemMetadata.syncTime = Date()

        try itemMetadata.upsertRow(db)

        logger.debug("Renamed item \(oldFileName) to \(newFileName), moved from serverUrl: \(oldServerUrl) to serverUrl: \(newServerUrl)")
    }

    func reconcileCompletedMove(
        ocId: String,
        sourcePath: String,
        newServerUrl: String,
        newFileName: String,
        isCancelled: @Sendable @escaping () -> Bool
    ) async throws -> SendableItemMetadata {
        try await writer.writeWithoutTransaction { db in
            try self.writeTransaction(in: db, durability: .full) { db in
                guard !isCancelled() else { throw CancellationError() }
                guard var metadata = try self.itemMetadata(ocId: ocId, in: db)?.metadata, !metadata.deleted else {
                    throw NSFileProviderError(.cannotSynchronize)
                }
                if metadata.hasSameRemotePath(as: newServerUrl + "/" + newFileName) {
                    return metadata
                }
                guard metadata.hasSameRemotePath(as: sourcePath) else {
                    throw NSFileProviderError(.cannotSynchronize)
                }

                metadata.serverUrl = newServerUrl
                metadata.fileName = newFileName
                metadata.fileNameView = newFileName
                metadata.lockToken = nil
                // Stamped, so a listing of the new parent started before the move does not take the row for one it never returned.
                metadata.syncTime = Date()
                _ = try self.placeDirectory(metadata, in: db)
                try self.insertItemMetadata(metadata, in: db)
                guard !isCancelled() else { throw CancellationError() }
                return metadata
            }
        }
    }

    public func parentItemIdentifierFromMetadata(
        _ metadata: SendableItemMetadata
    ) -> NSFileProviderItemIdentifier? {
        let homeServerFilesUrl = metadata.urlBase + Account.webDavFilesUrlSuffix + metadata.userId
        let trashServerFilesUrl = metadata.urlBase + Account.webDavTrashUrlSuffix + metadata.userId + "/trash"
        // Children of the files root can carry the path the DAV response parser normalized, and only a path ending like the files root can be that.
        let isInFilesRoot = metadata.serverUrl == homeServerFilesUrl
            || metadata.serverUrl.hasSuffix(Account.webDavFilesUrlSuffix + metadata.userId)
            && Account.davResponseForms(of: homeServerFilesUrl, below: metadata.urlBase).contains(metadata.serverUrl)

        if isInFilesRoot {
            return .rootContainer
        } else if metadata.serverUrl == trashServerFilesUrl {
            return .trashContainer
        }

        guard let parentDirectoryMetadata = parentDirectoryMetadataForItem(metadata) else {
            logger.error("Could not get item parent directory item metadata for metadata.", [.item: metadata.ocId])

            return nil
        }

        return NSFileProviderItemIdentifier(parentDirectoryMetadata.ocId)
    }

    public func parentItemIdentifierWithRemoteFallback(
        fromMetadata metadata: SendableItemMetadata,
        remoteInterface: RemoteInterface,
        account: Account,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void = { _ in },
        isCancelled: @Sendable @escaping () -> Bool = { Task.isCancelled }
    ) async -> NSFileProviderItemIdentifier? {
        guard !isCancelled() else { return nil }
        if let parentItemIdentifier = parentItemIdentifierFromMetadata(metadata) {
            return parentItemIdentifier
        }

        let readResult = await Enumerator.readServerUrl(
            metadata.serverUrl,
            account: account,
            sourceMetadata: metadata,
            remoteInterface: remoteInterface,
            dbManager: self,
            depth: .target,
            taskHandler: taskHandler,
            isCancelled: isCancelled,
            log: logger.log
        )

        guard !isCancelled() else { return nil }

        guard readResult.error == nil, let parentMetadata = readResult.metadatas?.first else {
            logger.error("Could not retrieve parent item identifier remotely.", [
                .error: readResult.error,
                .item: metadata.ocId,
                .name: metadata.fileName
            ])

            return nil
        }
        return NSFileProviderItemIdentifier(parentMetadata.ocId)
    }

    ///
    /// Return metadata for materialized file provider items.
    ///
    /// - Parameters:
    ///     - account: The account identifier to filter by.
    ///
    /// - Returns: An array of sendable metadata objects, or `nil` when the database could not be read. An empty array means nothing is materialized; `nil` must not be taken for that.
    ///
    public func materialisedItemMetadatas(account _: String) -> [SendableItemMetadata]? {
        read("Could not fetch the materialized item metadata.") { db in
            try ItemMetadataRecord
                .filter(ItemMetadataRecord.isMaterialised)
                .fetchRecords(db, logger: logger)
                .map(\.metadata)
        }
    }

    ///
    /// Look up the not yet synchronized changes and deletions in the materialized items since the last given synchronization time.
    ///
    /// A materialized row changed after `date` is reported as updated only while the system has not received its current state, that is while its `revision` is newer than the mark `markReported(_:unless:)` keeps; the direct children of every such directory are reported under the same rule. A row changed after `date` which the system holds an older state of is reported too, also outside the materialized set. Deletions are reported regardless of the mark. A write which changes state the system must learn about through enumeration therefore stamps a `syncTime` after `date`, or is followed by a hand-over which marks the row.
    ///
    /// - Parameters:
    ///     - date: All items with a synchronization time later than this are considered.
    ///
    /// - Returns: Locally changed items in the working set grouped by "updated" and "deleted", or `nil` when the database could not be read.
    ///
    public func pendingWorkingSetChanges(since date: Date) -> (updated: [SendableItemMetadata], deleted: [SendableItemMetadata])? {
        logger.debug("Gathering pending working set changes...")

        return read("Could not gather pending working set changes.") { db in
            // Every materialized row changed after the anchor: the directories among them are expanded whether the system has their own state or not, because a child may be pending while its directory is not.
            // Rows the system holds an outdated state of are reported wherever they are, as nothing else reaches a row outside the materialized set once its parent's stamp is behind the anchor. They are not expanded.
            let unreportedKey = "unreported"
            let materialisedKey = "materialised"
            let pendingRows = try Row.fetchCursor(
                db,
                ItemMetadataRecord
                    .filter(ItemMetadataRecord.syncedAfter(date) && (ItemMetadataRecord.isMaterialised || ItemMetadataRecord.hasOutdatedReportedState))
                    .select(AllColumns(), ItemMetadataRecord.hasUnreportedState.forKey(unreportedKey), ItemMetadataRecord.isMaterialised.forKey(materialisedKey))
            )
            var updatedItems: [SendableItemMetadata] = []
            var deletedItems: [SendableItemMetadata] = []
            var directoriesToExpand: [SendableItemMetadata] = []

            while let row = try pendingRows.next() {
                guard let record = ItemMetadataRecord.decode(row, logger: logger) else {
                    continue
                }

                let metadata = record.metadata

                if record.deleted {
                    deletedItems.append(metadata)
                    logger.debug("Found deleted item.", [.item: metadata.ocId, .name: metadata.fileName])
                    continue
                }

                if record.directory, row[materialisedKey] as Bool {
                    directoriesToExpand.append(metadata)
                }

                // The system synthesises the root container and never receives its row, so the row is expanded but not reported.
                guard record.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue else {
                    continue
                }

                if row[unreportedKey] as Bool {
                    updatedItems.append(metadata)
                    logger.debug("Found updated item.", [.item: metadata.ocId, .name: metadata.fileName])
                }
            }

            var updatedItemIdentifiers = Set(updatedItems.map(\.ocId))
            var deletedItemIdentifiers = Set(deletedItems.map(\.ocId))

            // Look for changed children
            for serverUrl in directoriesToExpand.map({ $0.remotePath() }) {
                let children = try ItemMetadataRecord
                    .filter(
                        ItemMetadataRecord.hasServerUrl(equalTo: serverUrl, includingDescendants: false)
                            && ItemMetadataRecord.syncedAfter(date)
                            && (ItemMetadataRecord.Columns.deleted == true || ItemMetadataRecord.hasUnreportedState)
                    )
                    .fetchRecords(db, logger: logger)

                for child in children where child.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue {
                    let sendableMetadata = child.metadata

                    if child.deleted {
                        guard deletedItemIdentifiers.contains(child.ocId) == false else {
                            continue
                        }

                        deletedItemIdentifiers.insert(child.ocId)
                        deletedItems.append(sendableMetadata)
                        logger.debug("Appended deleted item to working set changes.", [.item: child.ocId, .url: serverUrl])
                    } else {
                        guard updatedItemIdentifiers.contains(child.ocId) == false else {
                            continue
                        }

                        updatedItemIdentifiers.insert(child.ocId)
                        updatedItems.append(sendableMetadata)
                        logger.debug("Appended updated item to working set changes.", [.item: child.ocId, .url: serverUrl])
                    }
                }
            }

            // Look for deleted children recursively. Only rows marked deleted themselves are reported, as a deletion keeps a pending upload live. A folder parked at a holding path keeps its children for the placement to come, so it is reported alone. A deleted directory whose name a live directory took was recreated: what is below the name now belongs to the new directory.
            for deletedDirectory in deletedItems.filter(\.directory) where !deletedDirectory.isAtHoldingPath {
                guard try !isRecreated(deletedDirectory, in: db) else {
                    continue
                }

                let serverUrl = deletedDirectory.remotePath()
                let children = try ItemMetadataRecord
                    .filter(
                        ItemMetadataRecord.hasServerUrl(equalTo: serverUrl, includingDescendants: true)
                            && ItemMetadataRecord.syncedAfter(date)
                            && ItemMetadataRecord.Columns.deleted == true
                    )
                    .fetchRecords(db, logger: logger)

                for child in children {
                    guard child.isLockFileOfLocalOrigin == false else {
                        logger.info("Excluding item from deletion because it is a lock file from local origin.", [.item: child.ocId, .name: child.fileName])
                        continue
                    }

                    guard !deletedItemIdentifiers.contains(child.ocId) else {
                        continue
                    }

                    deletedItemIdentifiers.insert(child.ocId)
                    deletedItems.append(child.metadata)
                    logger.debug("Appended deleted item to working set changes.", [.item: child.ocId, .url: serverUrl])
                }
            }

            return (updatedItems, deletedItems)
        }
    }

    public func itemsMetadataByFileNameSuffix(suffix: String) -> [SendableItemMetadata] {
        logger.debug("Trying to find files matching pattern \"\(suffix)\".")

        let filesMetadata: [SendableItemMetadata] = read("Could not look up files by name suffix.", [.name: suffix]) { db -> [SendableItemMetadata] in
            var request = ItemMetadataRecord.filter(ItemMetadataRecord.Columns.directory == false)

            // An empty suffix matches every file name.
            if !suffix.isEmpty {
                request = request.filter(literal: ItemMetadataRecord.fileNameEnds(with: suffix))
            }

            return try request.order(ItemMetadataRecord.Columns.ocId).fetchRecords(db, logger: logger).map(\.metadata)
        } ?? []

        guard !filesMetadata.isEmpty else {
            logger.debug("Could not find files matching pattern \"\(suffix)\".")
            return []
        }

        logger.debug("Found \(filesMetadata.count) file(s) that match \"\(suffix)\" metadata: \(filesMetadata)")

        return filesMetadata
    }
}
