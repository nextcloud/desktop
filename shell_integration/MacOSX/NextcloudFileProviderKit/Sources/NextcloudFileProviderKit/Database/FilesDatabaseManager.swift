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
    private typealias ListingMergePlan = (
        movingItemIdentifiers: Set<String>,
        predecessors: [String: Set<String>],
        hasPendingUploads: Bool,
        withheldIncomingItemIdentifiers: Set<String>,
        discardedOriginalIds: Set<String>,
        localCopyIdsByServerId: [String: (ocId: String, itemIdentifier: String)],
        conflictCopies: [SendableItemMetadata]
    )

    enum UploadReconciliationError: Error {
        case awaitingListing
        case versionConflict
    }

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
    typealias ActiveDownload = (
        operation: DownloadOperation,
        etag: String,
        remotePath: String,
        wasDeleted: Bool,
        abandonedUpload: SendableItemMetadata?
    )

    let logger: FileProviderLogger
    let account: Account
    /// Share ownership and the starting ETag and path across managers accessing the same database.
    static let downloadOperations = OSAllocatedUnfairLock(initialState: [String: [String: ActiveDownload]]())

    /// The open database: a pool on the domain's file, or an in-memory queue when no directory is available.
    let writer: any DatabaseWriter

    /// Random identity of the open database file, minted on its first open. It is part of every sync anchor, so the anchors of a replaced file expire.
    let storeIdentity: String

    /// The identity of the file this domain was served from before, when the open file replaced it: set aside as corrupt, reset after a downgrade, replaced by an import or deleted by hand. `nil` when the domain has no record of an earlier file.
    let replacedStoreIdentity: String?

    /// The settings of the domain; a setter rewrites its whole dictionary, which after the open happens only when a replacement must be reported again.
    private nonisolated(unsafe) let domainDefaults: FileProviderDomainDefaults

    /// How this domain identifies its items to the system.
    public let identifierScheme: ItemIdentifierScheme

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
    ///     - identifierSchemeForNewDomain: How to identify items when the domain has no history: no recorded scheme, no database or Realm files and no recorded versions.
    ///
    /// - Throws: ``OpenError`` when no usable database can be opened. The caller must not set the domain up with a substitute, because nothing written to one would survive, and the next attempt may well succeed.
    ///
    public init(account: Account, databaseDirectory customDatabaseDirectory: URL? = nil, fileProviderDomainIdentifier: NSFileProviderDomainIdentifier, log: any FileProviderLogging, defaults: UserDefaults = .standard, identifierSchemeForNewDomain: ItemIdentifierScheme = .ocId) throws {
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

        // Decided before anything below can remove the files which show the domain existed before.
        var recordedScheme = domainDefaults.itemIdentifierScheme
        let domainHasHistory = domainDefaults.latestSeenDatabaseVersion != nil
            || domainDefaults.lastSeenExtensionVersion != nil
            || Self.hasStoreFiles(in: databaseDirectory, named: fileProviderDomainIdentifier.rawValue)

        if recordedScheme == nil, !domainHasHistory {
            recordedScheme = identifierSchemeForNewDomain
            domainDefaults.itemIdentifierScheme = identifierSchemeForNewDomain
        }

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

        let (openedWriter, openedStoreIdentity) = try Self.openDatabase(at: databaseLocation, label: fileProviderDomainIdentifier.rawValue, logger: logger)
        (writer, storeIdentity) = (openedWriter, openedStoreIdentity)

        // Recorded on every open, so a replacement is reported by the first open of the new file only.
        let lastSeenStoreIdentity = domainDefaults.lastSeenStoreIdentity
        replacedStoreIdentity = lastSeenStoreIdentity == openedStoreIdentity ? nil : lastSeenStoreIdentity
        domainDefaults.lastSeenStoreIdentity = openedStoreIdentity

        if let recordedScheme {
            identifierScheme = recordedScheme
        } else {
            // A domain from before the scheme was recorded. Rows identified otherwise than by their ocId show it mints its own identifiers.
            let mintsIdentifiers = (try? openedWriter.read { db in
                try !ItemMetadataRecord.filter(ItemMetadataRecord.Columns.itemIdentifier != ItemMetadataRecord.Columns.ocId).isEmpty(db)
            }) ?? false
            identifierScheme = mintsIdentifiers ? .uuid : .ocId
            domainDefaults.itemIdentifierScheme = identifierScheme
        }

        logger.info("Opened metadata database.", [.url: databaseLocation.path, .name: "item identifiers: \(identifierScheme.rawValue)"])
        domainDefaults.latestSeenDatabaseVersion = StoreVersion.current
        self.domainDefaults = domainDefaults

        repairPersistedLogicalAddresses()
    }

    /// Whether the open file replaced the one this domain was served from before.
    var storeWasReplaced: Bool {
        replacedStoreIdentity != nil
    }

    /// Record the replaced file as the one this domain was last served from, so the next open reports the replacement again.
    func reportReplacementAgainOnNextOpen() {
        guard let replacedStoreIdentity else {
            return
        }

        var domainDefaults = domainDefaults
        domainDefaults.lastSeenStoreIdentity = replacedStoreIdentity
    }

    // MARK: - Opening

    /// Whether any file of the domain's metadata database, or of the Realm database before it, exists, including files set aside or left by an import.
    private static func hasStoreFiles(in directory: URL, named name: String) -> Bool {
        let prefix = name + "."
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return entries.contains { $0.hasPrefix(prefix) }
    }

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

    /// Every stored row of the given server items, the live rows of an item before its deleted ones, or `nil` when the read failed. An item mounted at several paths has a row for each.
    func itemMetadatas(ocIds: [String]) -> [SendableItemMetadata]? {
        read("Could not look up item metadata by server identifiers.") { db in
            try Array(Set(ocIds)).chunked(into: Self.inClauseChunkSize).flatMap { chunk in
                try ItemMetadataRecord
                    .filter(chunk.contains(ItemMetadataRecord.Columns.ocId))
                    .order(ItemMetadataRecord.Columns.deleted)
                    .fetchRecords(db, logger: logger)
                    .map(\.metadata)
            }
        }
    }

    /// The stored rows for the given item identifiers, keyed by item identifier, with identifiers without a row absent, or `nil` when the read failed.
    func itemMetadatas(itemIdentifiers: [String]) -> [String: SendableItemMetadata]? {
        read("Could not look up item metadata by item identifiers.") { db in
            try itemMetadatas(itemIdentifiers: itemIdentifiers, in: db).mapValues(\.metadata)
        }
    }

    public func itemMetadata(_ identifier: NSFileProviderItemIdentifier) -> SendableItemMetadata? {
        read("Could not look up item metadata.", [.item: identifier.rawValue]) { db in
            try self.itemMetadata(itemIdentifier: identifier.rawValue, in: db)?.metadata
        } ?? nil
    }

    /// Look up metadata for a server operation, skipping deleted items and pending conflict copies.
    func itemMetadataForRemoteAction(_ identifier: NSFileProviderItemIdentifier) -> SendableItemMetadata? {
        guard let metadata = itemMetadata(identifier), metadata.allowsRemoteActions else { return nil }
        return metadata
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

    func itemMetadata(itemIdentifier: String, in db: Database) throws -> ItemMetadataRecord? {
        try ItemMetadataRecord.filter(key: itemIdentifier).fetchRecord(db, logger: logger)
    }

    /// A row of the server item `ocId`, a live one before a deleted one. Several rows share an `ocId` when the item is mounted at more than one path.
    func itemMetadata(ocId: String, in db: Database) throws -> ItemMetadataRecord? {
        try ItemMetadataRecord
            .filter(ItemMetadataRecord.Columns.ocId == ocId)
            .order(ItemMetadataRecord.Columns.deleted)
            .fetchRecord(db, logger: logger)
    }

    func itemMetadatas(itemIdentifiers: [String], in db: Database) throws -> [String: ItemMetadataRecord] {
        var records: [String: ItemMetadataRecord] = [:]

        for chunk in itemIdentifiers.chunked(into: Self.inClauseChunkSize) {
            for record in try ItemMetadataRecord.filter(keys: chunk).fetchRecords(db, logger: logger) {
                records[record.itemIdentifier] = record
            }
        }

        return records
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

        if let root = try itemMetadata(itemIdentifier: NSFileProviderItemIdentifier.rootContainer.rawValue, in: db) {
            return root.keepDownloaded
        }

        return false
    }

    // MARK: - Writing

    enum UploadCompletionError: Error {
        case metadataNotStored(SendableItemMetadata)
    }

    /// Commit the accepted content version and transfer state for the attempt that sent the edit.
    ///
    /// - Parameter verifiedRemotePath: If supplied, the current row must still match the path verified on the server.
    func recordSuccessfulUpload(
        _ attempted: SendableItemMetadata,
        remotePath: String? = nil,
        uploadedOcId: String?,
        verifiedRemotePath: String? = nil,
        etag: String,
        modificationDate: Date,
        size: Int64
    ) throws -> SendableItemMetadata {
        var preparedLocalVersion: SendableItemMetadata?
        do {
            return try write(durability: .full) { db in
                guard let attemptID = attempted.session,
                      !attemptID.isEmpty,
                      var current = try itemMetadata(itemIdentifier: attempted.itemIdentifier, in: db),
                      !current.deleted,
                      current.isUpload || current.awaitsUploadVerification,
                      current.session == attemptID,
                      current.account == attempted.account
                else { throw NSFileProviderError(.cannotSynchronize) }
                if current.isPendingConflictCopy {
                    guard let uploadedOcId,
                          !uploadedOcId.isEmpty,
                          uploadedOcId != current.ocId
                    else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    if let receipt = current.uploadRecovery?.conflictCopyReceipt, receipt.ocId != uploadedOcId {
                        throw CocoaError(.fileWriteUnknown)
                    }
                } else if let uploadedOcId, !uploadedOcId.isEmpty, uploadedOcId != current.ocId {
                    throw UploadReconciliationError.awaitingListing
                }
                if let verifiedRemotePath {
                    guard matchesUploadPath(verifiedRemotePath, item: current) else { throw NSFileProviderError(.cannotSynchronize) }
                } else if !matchesUploadPath(remotePath ?? attempted.remotePath(), item: current), uploadedOcId != current.ocId {
                    throw NSFileProviderError(.cannotSynchronize)
                }

                let finishUpload: (inout ItemMetadataRecord) -> Void = {
                    $0.status = Status.normal.rawValue
                    $0.date = modificationDate
                    $0.etag = etag
                    $0.fileProviderContentVersion = etag
                    $0.size = size
                    $0.session = ""
                    $0.sessionError = ""
                    $0.sessionTaskIdentifier = 0
                    $0.downloaded = true
                    $0.uploaded = true
                    $0.syncTime = Date()
                }
                if current.isPendingConflictCopy, let uploadedOcId {
                    if let existing = try itemMetadata(ocId: uploadedOcId, in: db), !existing.deleted {
                        guard existing.hasSameLocation(as: current),
                              !existing.hasPendingUpload,
                              !hasActiveItemModification(itemIdentifier: existing.itemIdentifier)
                        else { throw CocoaError(.fileWriteUnknown) }
                    }
                    var recovered = current
                    recovered.ocId = uploadedOcId
                    recovered.fileId = ""
                    recovered.chunkUploadId = nil
                    finishUpload(&recovered)
                    try current.updateChanges(db) {
                        Self.retirePendingUpload(&$0, at: recovered.syncTime)
                    }
                    try insertItemMetadata(recovered.metadata, in: db)
                    return recovered.metadata
                }
                try current.updateChanges(db) {
                    finishUpload(&$0)
                    preparedLocalVersion = $0.metadata
                }
                return current.metadata
            }
        } catch {
            guard let preparedLocalVersion else { throw error }
            logger.error("Could not store accepted upload metadata.", [.item: attempted.ocId, .error: error])
            write("Could not settle the accepted upload attempt.", [.item: attempted.ocId]) { db in
                guard var current = try itemMetadata(itemIdentifier: attempted.itemIdentifier, in: db),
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
            throw UploadCompletionError.metadataNotStored(preparedLocalVersion)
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
            || !stored.etag.utf8.elementsEqual(incoming.etag.utf8)
            || !stored.hasSameLocation(as: incoming)
    }

    private func isStaleConflictListing(for existing: ItemMetadataRecord, readStartedAt: Date?) -> Bool {
        guard let readStartedAt, readStartedAt < existing.syncTime else { return false }
        return existing.uploadRecovery?.conflictNeedsRefresh != nil
    }

    /// A different server item cannot take a name still held by a pending local upload.
    ///
    /// - Parameter includeDownloads: Also check for downloads and failed downloads when applying a partial listing.
    private func localTransferOccupyingLocation(
        of metadata: SendableItemMetadata,
        includeDownloads: Bool = false,
        in db: Database
    ) throws -> ItemMetadataRecord? {
        let columns = ItemMetadataRecord.Columns.self
        let downloadStatuses = [Status.inDownload, .downloading, .downloadError].map(\.rawValue)
        let download = columns.deleted == false
            && columns.isLockFileOfLocalOrigin == false
            && downloadStatuses.contains(columns.status)
        let upload = ItemMetadataRecord.hasPendingUpload
            || (columns.deleted == false && columns.status == Status.uploadError.rawValue)
        let occupiesLocation = includeDownloads ? upload || download : upload
        return try ItemMetadataRecord
            .filter(
                ItemMetadataRecord.hasLocation(serverUrl: metadata.serverUrl, fileName: metadata.fileName)
                    && columns.account == metadata.account
                    && columns.ocId != metadata.ocId
                    && occupiesLocation
            )
            .fetchRecord(db, logger: logger)
    }

    func containsPendingUpload(below path: String, account: String, in db: Database) throws -> Bool {
        try !ItemMetadataRecord
            .filter(
                ItemMetadataRecord.Columns.account == account
                    && ItemMetadataRecord.hasServerUrl(equalTo: path, includingDescendants: true)
                    && ItemMetadataRecord.hasPendingUpload
            )
            .isEmpty(db)
    }

    /// Rows of the listed directory which the listing no longer contains. A row already marked deleted is returned again, because its deletion stays to be reported until a delivered batch acknowledges it and removes the row.
    ///
    /// - Parameters:
    ///   - readStartedAt: When the server read began. Keep conflict records saved after that time.
    ///   - storedListingItemIds: Receives the IDs of those records so the listing can return their stored metadata.
    private func processItemMetadatasToDelete(
        existingMetadatas: [ItemMetadataRecord],
        updatedMetadatas: [SendableItemMetadata],
        readStartedAt: Date?,
        storedListingItemIds: inout Set<String>
    ) -> [ItemMetadataRecord] {
        let updatedItemIdentifiers = Set(updatedMetadatas.map(\.itemIdentifier))
        var deletedMetadatas: [ItemMetadataRecord] = []

        for existingMetadata in existingMetadatas where !updatedItemIdentifiers.contains(existingMetadata.itemIdentifier) {
            if isStaleConflictListing(for: existingMetadata, readStartedAt: readStartedAt) {
                storedListingItemIds.insert(existingMetadata.itemIdentifier)
                continue
            }
            // A conflict can be refreshed at another path without discarding the local edit.
            guard !existingMetadata.hasPendingUpload,
                  existingMetadata.status != Status.uploadError.rawValue || !existingMetadata.uploaded,
                  existingMetadata.uploadRecovery?.conflictNeedsRefresh != true
            else { continue }
            deletedMetadatas.append(existingMetadata)

            logger.debug("Deleting item metadata during update.", [.item: existingMetadata.ocId])
        }

        return deletedMetadatas
    }

    /// Follow a server rename so a failed upload can retry at the new address.
    ///
    /// - Parameters:
    ///   - movingAcceptedConflictCopy: Follow the server file identified by the copy's receipt and keep that receipt for verification.
    ///   - allowsAbandonedUpload: Treat an unfinished upload as failed after the listing has confirmed that the item moved.
    private func relocatedFailedUpload(
        _ existing: ItemMetadataRecord,
        to incoming: SendableItemMetadata,
        readStartedAt: Date? = nil,
        movingAcceptedConflictCopy: Bool = false,
        allowsAbandonedUpload: Bool = false
    ) -> SendableItemMetadata? {
        if let readStartedAt, existing.syncTime > readStartedAt {
            return nil
        }

        guard existing.hasPendingUpload,
              existing.account == incoming.account,
              !existing.directory,
              !incoming.directory,
              !existing.hasSameLocation(as: incoming)
        else { return nil }

        var relocated = existing
        if movingAcceptedConflictCopy {
            guard readStartedAt != nil,
                  !isLockFileName(incoming.fileName),
                  let recovery = existing.uploadRecovery,
                  !hasActiveItemModification(itemIdentifier: existing.itemIdentifier)
            else { return nil }
            relocated.session = recovery.makeSessionIdentifier()
        } else {
            let abandonedUpload = allowsAbandonedUpload && existing.isUpload && !existing.isPendingConflictCopy
            guard existing.status == Status.uploadError.rawValue || abandonedUpload else { return nil }
            relocated.status = Status.uploadError.rawValue
            relocated.uploaded = false
        }
        relocated.updateLocation(serverUrl: incoming.serverUrl, fileName: incoming.fileName)
        relocated.fileNameView = incoming.fileNameView
        relocated.name = incoming.name
        relocated.path = incoming.path
        relocated.lockToken = nil
        relocated.syncTime = Date()
        return relocated.metadata
    }

    /// Reconcile a rejected upload after a fresh read identifies the same server file.
    /// Follow its new path when it moved. A read at its old path can refresh the server version while preserving the rejected edit.
    ///
    /// - Parameters:
    ///   - existing: The record awaiting reconciliation.
    ///   - incoming: The metadata returned for the same file ID.
    ///   - keepExistingDownloadState: Whether to preserve the downloaded flag when refreshing the same path.
    ///   - readStartedAt: The start of the server read. The read must be at least as recent as the rejection.
    /// - Returns: Failed-upload metadata for the confirmed location, or `nil` if the read cannot reconcile it.
    private func reconcileRejectedUpload(
        _ existing: ItemMetadataRecord,
        to incoming: SendableItemMetadata,
        keepExistingDownloadState: Bool,
        readStartedAt: Date?
    ) -> SendableItemMetadata? {
        guard existing.status == Status.uploadAwaitingReconciliation.rawValue,
              existing.hasPendingUpload,
              let readStartedAt,
              existing.syncTime <= readStartedAt,
              existing.ocId == incoming.ocId,
              existing.account == incoming.account,
              !existing.directory,
              !incoming.directory
        else { return nil }

        var failed = existing
        failed.status = Status.uploadError.rawValue
        if let relocated = relocatedFailedUpload(failed, to: incoming, readStartedAt: readStartedAt) {
            return relocated
        }
        guard incoming.uploaded, !incoming.etag.isEmpty else { return nil }
        var refreshed = existing.mergingRemoteMetadata(
            incoming,
            preserveVisitedDirectory: true,
            preserveDownloadState: keepExistingDownloadState,
            lock: .preserveLocal
        )
        refreshed.status = Status.uploadError.rawValue
        refreshed.sessionError = existing.sessionError
        if refreshed.etag.utf8.elementsEqual(existing.etag.utf8) {
            refreshed.chunkUploadId = existing.chunkUploadId
        }
        return refreshed
    }

    private func canMoveFailedDownload(_ item: ItemMetadataRecord, readStartedAt: Date?) -> Bool {
        item.status == Status.downloadError.rawValue && readStartedAt.map { item.syncTime <= $0 } == true
    }

    private func canRefreshFromListing(_ item: ItemMetadataRecord, readStartedAt: Date?) -> Bool {
        if item.isDownload {
            // A dated server read can invalidate an active fetch.
            return readStartedAt.map { item.syncTime <= $0 } == true
        }
        return item.status == Status.normal.rawValue || (item.status == Status.uploadError.rawValue && item.uploaded)
    }

    /// Derive the child updates for a complete read, keeping local transfer state until the listing can reconcile it.
    ///
    /// - Parameters:
    ///   - existingMetadatas: Stored records in the listed directory.
    ///   - updatedMetadatas: The listed children the merge plan can apply.
    ///   - keepExistingDownloadState: Whether a refresh preserves the stored downloaded flag.
    ///   - listedWithoutStoredRow: IDs absent during the mount check. A concurrent write may have placed them elsewhere.
    ///   - presentStoredRecoveryMetadata: Whether the caller can report stored upload recovery metadata.
    ///   - presentsPendingUploadVersions: Whether to also report the stored versions of pending uploads.
    ///   - readStartedAt: When the server read started, used to detect newer transfers and writes.
    ///   - storedListingItemIds: Accumulates IDs to report from the store in the listing.
    ///   - movingItemIdentifiers: Item identifiers whose moves the listing plan allows.
    ///   - allowsDownloadRefresh: Whether a same-path listing may refresh an active download.
    ///   - db: The connection in the caller's merge transaction.
    /// - Returns: New and updated items, directories to relocate, and whether any remote changes were deferred.
    /// - Throws: `NKError.staleRemoteRead` if a newer write makes a listed file unsafe to refresh, or a database error.
    private func processItemMetadatasToUpdate(
        existingMetadatas: [ItemMetadataRecord],
        updatedMetadatas: [SendableItemMetadata],
        keepExistingDownloadState: Bool,
        listedWithoutStoredRow: Set<String>,
        presentStoredRecoveryMetadata: Bool,
        presentsPendingUploadVersions: Bool,
        readStartedAt: Date?,
        storedListingItemIds: inout Set<String>,
        movingItemIdentifiers: Set<String>,
        allowsDownloadRefresh: Bool,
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
        var existingByItemIdentifier: [String: ItemMetadataRecord] = [:]
        existingByItemIdentifier.reserveCapacity(existingMetadatas.count)
        for existingMetadata in existingMetadatas where existingByItemIdentifier[existingMetadata.itemIdentifier] == nil {
            existingByItemIdentifier[existingMetadata.itemIdentifier] = existingMetadata
        }

        // `inheritedKeepDownloaded` depends on the item only through (account, parent serverUrl); every
        // child of a folder shares one serverUrl, so cache per serverUrl to collapse N parent lookups
        // (each a DB query) to one per distinct parent.
        var inheritedKeepDownloadedByServerUrl: [String: Bool] = [:]

        // Rows of listed items stored outside the listed folder, fetched in one pass instead of once per item.
        let storedElsewhereByItemIdentifier = try itemMetadatas(
            itemIdentifiers: updatedMetadatas.map(\.itemIdentifier).filter { existingByItemIdentifier[$0] == nil },
            in: db
        )

        for var updatedMetadata in updatedMetadatas {
            let listedHere = existingByItemIdentifier[updatedMetadata.itemIdentifier]
            let stored = listedHere ?? storedElsewhereByItemIdentifier[updatedMetadata.itemIdentifier]
            let hasPlannedMove = movingItemIdentifiers.contains(updatedMetadata.itemIdentifier)
            if presentStoredRecoveryMetadata,
               let stored,
               stored.uploadRecovery != nil || (presentsPendingUploadVersions && stored.hasPendingUpload)
            {
                storedListingItemIds.insert(stored.itemIdentifier)
            }
            if let stored, isStaleConflictListing(for: stored, readStartedAt: readStartedAt) {
                storedListingItemIds.insert(stored.itemIdentifier)
                hasDeferredRemoteChanges = true
                continue
            }
            if let stored, stored.hasPendingUpload {
                var retained = stored.metadata
                if hasPlannedMove || stored.hasSameLocation(as: updatedMetadata) {
                    let refreshed = reconcileRejectedUpload(
                        stored,
                        to: updatedMetadata,
                        keepExistingDownloadState: keepExistingDownloadState,
                        readStartedAt: readStartedAt
                    ) ?? relocatedFailedUpload(
                        stored,
                        to: updatedMetadata,
                        readStartedAt: readStartedAt,
                        allowsAbandonedUpload: hasPlannedMove
                    )
                    if let refreshed {
                        returningUpdatedMetadatas.append(refreshed)
                        retained = refreshed
                    }
                }
                hasDeferredRemoteChanges = hasDeferredRemoteChanges
                    || !retained.hasSameLocation(as: updatedMetadata)
                    || !retained.isInSameDatabaseStoreableRemoteState(updatedMetadata)
                continue
            }
            if let stored, isStaleFileListing(stored, incoming: updatedMetadata, readStartedAt: readStartedAt) {
                throw NKError.staleRemoteRead
            }

            // Another listing stored this item after this one checked for a second mount.
            if listedHere == nil,
               listedWithoutStoredRow.contains(updatedMetadata.ocId),
               storedElsewhereByItemIdentifier[updatedMetadata.itemIdentifier]?.deleted == false
            {
                hasDeferredRemoteChanges = true
                continue
            }

            if let existingMetadata = stored,
               listedHere != nil || !existingMetadata.hasSameLocation(as: updatedMetadata)
            {
                let pathChanged = !existingMetadata.hasSameLocation(as: updatedMetadata)
                // Placing a folder can park its children after the listing plan was built.
                let returnsFromHoldingPath = listedHere == nil && pathChanged && existingMetadata.isAtHoldingPath
                let needsConflictRefresh = existingMetadata.uploadRecovery?.conflictNeedsRefresh == true
                let remoteStateChanged = !existingMetadata.isInSameDatabaseStoreableRemoteState(updatedMetadata)
                let canRefresh = (!existingMetadata.isDownload || allowsDownloadRefresh || pathChanged)
                    && canRefreshFromListing(existingMetadata, readStartedAt: readStartedAt)
                let restoresFailedDownload = hasPlannedMove && canMoveFailedDownload(existingMetadata, readStartedAt: readStartedAt)
                if returnsFromHoldingPath || restoresFailedDownload || (canRefresh && (needsConflictRefresh || pathChanged || remoteStateChanged)) {
                    if updatedMetadata.directory, pathChanged {
                        directoriesNeedingRename.append(updatedMetadata)
                    }

                    updatedMetadata = existingMetadata.mergingRemoteMetadata(
                        updatedMetadata,
                        preserveVisitedDirectory: true,
                        preserveDownloadState: keepExistingDownloadState,
                        lock: pathChanged ? .clear : .preserveLocal
                    )
                    if existingMetadata.isDownload, !pathChanged {
                        updatedMetadata.status = existingMetadata.status
                    }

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
            } else {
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
    /// - Parameters:
    ///   - keptElsewhere: Item identifiers of rows the server still lists at their stored location outside this listing, which a listed item of the same `ocId` does not take.
    ///   - storedAtListingStart: When the listing was requested, and the remote path of every row then stored at the path read or directly below it, keyed by item identifier. A listing which would move such a row that another write moved away since then writes nothing and returns `nil`, because it may be older than that write.
    func depth1ReadUpdateItemMetadatas(
        account: String,
        serverUrl: String,
        updatedMetadatas: [SendableItemMetadata],
        keepExistingDownloadState: Bool,
        preserveDeletedTarget: Bool = false,
        recordVisit: Bool = true,
        listedWithoutStoredRow: Set<String> = [],
        keptElsewhere: Set<String> = [],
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
                keptElsewhere: keptElsewhere,
                storedAtListingStart: storedAtListingStart,
                readStartedAt: nil
            ).changes
        } catch {
            logger.error("Could not update any item metadatas.", [.account: account, .url: serverUrl, .error: error])
            return nil
        }
    }

    /// Merge a complete directory listing in one transaction, protecting transfers and changes newer than the read.
    ///
    /// - Parameters:
    ///   - account: The account whose directory is listed.
    ///   - serverUrl: The URL of the listed directory.
    ///   - updatedMetadatas: The server metadata, with the directory first and its direct children after it.
    ///   - keepExistingDownloadState: Whether to preserve the stored downloaded flag when metadata changes.
    ///   - preserveDeletedTarget: Keep a soft-deleted target deleted until a directory download succeeds. With `persistDeletions`, return listed versions for a directory download.
    ///   - recordVisit: Record a directory visit when File Provider requested the listing.
    ///   - listedWithoutStoredRow: IDs missing locally during mount checks. Keep an item at another path if a concurrent listing saved it there in the meantime.
    ///   - keptElsewhere: Item identifiers of rows the server still lists at their stored location outside this listing, which a listed item of the same `ocId` does not take.
    ///   - storedAtListingStart: The earlier snapshot time and paths, keyed by item identifier, used to detect items moved by a concurrent write.
    ///   - readStartedAt: When the server read started. Conflict recovery uses it to check the stored directory and pending upload are older than the listing.
    ///   - persistDeletions: Save missing entries as soft-deleted. File Provider item enumeration leaves that decision to change enumeration.
    ///   - confirmedFinderDirectory: The expected directory ID and path for a direct File Provider listing.
    ///   - isCancelled: A cancellation check used before the merge and before committing.
    /// - Returns: Metadata to report and the change set, including deferred changes. A directory download receives the listed versions used to fetch the files.
    /// - Throws: `NKError.staleRemoteRead` if the listing cannot be applied safely, `CancellationError` on cancellation, or a database error.
    func reconcileDepth1Read(
        account: String,
        serverUrl: String,
        updatedMetadatas: [SendableItemMetadata],
        keepExistingDownloadState: Bool,
        preserveDeletedTarget: Bool,
        recordVisit: Bool,
        listedWithoutStoredRow: Set<String>,
        keptElsewhere: Set<String> = [],
        storedAtListingStart: (time: Date, paths: [String: String])?,
        readStartedAt: Date?,
        persistDeletions: Bool = true,
        confirmedFinderDirectory: (ocId: String, path: String)? = nil,
        isCancelled: @Sendable @escaping () -> Bool = { false }
    ) throws -> (metadatas: [SendableItemMetadata], changes: ChangeSet) {
        try write(durability: .relaxed) { db in
            let resolvedMetadatas = try resolvingItemIdentifiers(of: updatedMetadatas, keptElsewhere: keptElsewhere, in: db)

            if let confirmedFinderDirectory {
                try checkLiveListingDirectory(
                    ocId: confirmedFinderDirectory.ocId,
                    path: confirmedFinderDirectory.path,
                    allowingTombstoneAtReadStart: readStartedAt,
                    in: db
                )
            }
            if let storedAtListingStart {
                let listedByItemIdentifier = Dictionary(
                    resolvedMetadatas.filter { storedAtListingStart.paths[$0.itemIdentifier] != nil }.map { ($0.itemIdentifier, $0) },
                    uniquingKeysWith: { first, _ in first }
                )

                for chunk in Array(listedByItemIdentifier.keys).chunked(into: Self.inClauseChunkSize) {
                    let writtenSince = try ItemMetadataRecord
                        .filter(keys: chunk)
                        .filter(
                            ItemMetadataRecord.Columns.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue
                                && ItemMetadataRecord.Columns.deleted == false
                                && !ItemMetadataRecord.syncedBefore(storedAtListingStart.time)
                        )
                        .fetchRecords(db, logger: logger)

                    let movedAway = writtenSince.first { stored in
                        guard let listed = listedByItemIdentifier[stored.itemIdentifier], let pathAtListingStart = storedAtListingStart.paths[stored.itemIdentifier] else {
                            return false
                        }

                        return !stored.hasSameRemotePath(as: pathAtListingStart) && !stored.hasSameLocation(as: listed)
                    }

                    if let movedAway {
                        logger.info("Not writing a listing which would move back an item another write moved since the listing was requested.", [.item: movedAway.ocId, .url: serverUrl])
                        throw NKError.staleRemoteRead
                    }
                }
            }

            guard !isCancelled() else { throw CancellationError() }
            // Folder fetches preserve deleted package members and publish the listed metadata after downloading.
            let fetchingDirectoryContents = preserveDeletedTarget && persistDeletions
            let plan = try planListingMerge(
                resolvedMetadatas,
                account: account,
                serverUrl: serverUrl,
                readStartedAt: readStartedAt,
                fetchingDirectoryContents: fetchingDirectoryContents,
                presentsDownloadRenames: !persistDeletions,
                in: db
            )
            if fetchingDirectoryContents, resolvedMetadatas.contains(where: { plan.localCopyIdsByServerId[$0.ocId] != nil }) {
                throw NKError.staleRemoteRead
            }
            let updatedMetadatas = resolvedMetadatas
                .filter { !plan.discardedOriginalIds.contains($0.itemIdentifier) }
                .map { conflictCopyListingMetadata($0, localCopyIdsByServerId: plan.localCopyIdsByServerId) }
            let movingItemIdentifiers = plan.movingItemIdentifiers

            let readTargetMetadata = updatedMetadatas.first
            let listedChildren = updatedMetadatas.dropFirst(readTargetMetadata?.directory == true ? 1 : 0)
            let withheldChildPaths: Set<String> = plan.withheldIncomingItemIdentifiers.isEmpty
                ? []
                : Set(listedChildren.lazy.filter { plan.withheldIncomingItemIdentifiers.contains($0.itemIdentifier) }.map { $0.remotePath() })
            let childrenToMerge = withheldChildPaths.isEmpty
                ? listedChildren
                : listedChildren.filter { !plan.withheldIncomingItemIdentifiers.contains($0.itemIdentifier) }[...]
            let placesReadTarget = try readTargetMetadata.map { target in
                try target.directory && (!preserveDeletedTarget || itemMetadata(itemIdentifier: target.itemIdentifier, in: db)?.deleted != true)
            } ?? false

            // Keep a displaced folder's children separate before comparing the listed folder's children.
            if placesReadTarget, let readTargetMetadata {
                try parkDirectories(
                    at: readTargetMetadata.serverUrl,
                    fileName: readTargetMetadata.fileName,
                    otherThan: readTargetMetadata.itemIdentifier,
                    in: db
                )
            }

            let existingMetadatas = try ItemMetadataRecord
                .filter(
                    ItemMetadataRecord.Columns.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue
                        && ItemMetadataRecord.hasServerUrl(equalTo: Self.trimListingUrl(serverUrl), includingDescendants: false)
                        && ItemMetadataRecord.Columns.account == account
                        && ItemMetadataRecord.Columns.uploaded == true
                )
                .fetchRecords(db, logger: logger)
            var storedListingItemIds = Set<String>()
            let missingMetadata = processItemMetadatasToDelete(
                existingMetadatas: existingMetadatas,
                updatedMetadatas: updatedMetadatas,
                readStartedAt: readStartedAt,
                storedListingItemIds: &storedListingItemIds
            ).filter { metadata in
                let wasKnownBeforeRead = readStartedAt.map { metadata.syncTime <= $0 } ?? true
                return persistDeletions || wasKnownBeforeRead
            }
            let replacementDirectoryPaths = Set(childrenToMerge.lazy.filter(\.directory).map { $0.remotePath() })
            if persistDeletions,
               let readStartedAt,
               missingMetadata.contains(where: { !$0.directory && !$0.deleted && $0.syncTime > readStartedAt })
            {
                throw NKError.staleRemoteRead
            }
            var retainedChildren = Set(existingMetadatas.lazy.filter {
                plan.withheldIncomingItemIdentifiers.contains($0.itemIdentifier) || withheldChildPaths.contains($0.remotePath())
            }.map(\.itemIdentifier))
            let deletionTime = Date()
            let metadatasToDelete = try missingMetadata.compactMap { missing -> SendableItemMetadata? in
                if plan.hasPendingUploads,
                   missing.directory,
                   !replacementDirectoryPaths.contains(missing.remotePath()),
                   try containsPendingUpload(below: missing.remotePath(), account: missing.account, in: db)
                {
                    retainedChildren.insert(missing.itemIdentifier)
                    return nil
                }
                var metadata = missing.metadata
                metadata.deleted = true
                metadata.syncTime = deletionTime
                return metadata
            }

            let metadatasToChange = try processItemMetadatasToUpdate(
                existingMetadatas: existingMetadatas,
                updatedMetadatas: Array(childrenToMerge),
                keepExistingDownloadState: keepExistingDownloadState,
                listedWithoutStoredRow: listedWithoutStoredRow,
                presentStoredRecoveryMetadata: !fetchingDirectoryContents,
                presentsPendingUploadVersions: !persistDeletions,
                readStartedAt: readStartedAt,
                storedListingItemIds: &storedListingItemIds,
                movingItemIdentifiers: movingItemIdentifiers,
                allowsDownloadRefresh: !recordVisit,
                in: db
            )

            // Recursive downloads publish the version from the listing that supplies their child paths.
            if fetchingDirectoryContents, !storedListingItemIds.isEmpty {
                throw NKError.staleRemoteRead
            }

            var metadatasToUpdate = metadatasToChange.updatedMetadatas + plan.conflictCopies
            var metadatasToCreate = metadatasToChange.newMetadatas
            let directoriesNeedingRename = metadatasToChange.directoriesNeedingRename

            var movedDescendants: [SendableItemMetadata] = []

            // Its placement moves the stored row of the folder read, so whether that row moves is taken first to report the move.
            let readTargetMoved = try placesReadTarget && readTargetMetadata.map { target in
                try target.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue && directoryMetadata(itemIdentifier: target.itemIdentifier, in: db).map { !$0.hasSameLocation(as: target) } == true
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
            var reportedItemIdentifiers = Set(childrenToMerge.map(\.itemIdentifier) + metadatasToDelete.map(\.itemIdentifier))
            let storedDescendants = try itemMetadatas(itemIdentifiers: movedDescendants.map(\.itemIdentifier), in: db)
            metadatasToUpdate += movedDescendants.compactMap { moved in
                storedDescendants[moved.itemIdentifier].flatMap { stored in
                    !stored.deleted && stored.hasSameLocation(as: moved) && reportedItemIdentifiers.insert(moved.itemIdentifier).inserted ? stored.metadata : nil
                }
            }

            var visitToRecord: String?

            if var readTargetMetadata {
                if readTargetMetadata.directory, recordVisit {
                    readTargetMetadata.visitedDirectory = true
                }

                if let existing = try itemMetadata(itemIdentifier: readTargetMetadata.itemIdentifier, in: db) {
                    // A folder fetch publishes a deleted directory only after its downloads succeed.
                    let canUpdateTarget = !preserveDeletedTarget || !existing.deleted

                    if readTargetMetadata.directory, !recordVisit {
                        readTargetMetadata.visitedDirectory = existing.visitedDirectory
                    }

                    // `visitedDirectory` is local-only, so it takes no part in the remote-state
                    // comparison and is recorded separately from `metadatasToUpdate`, which is also
                    // the change set handed to the framework.
                    if canUpdateTarget, readTargetMetadata.directory, recordVisit, !existing.visitedDirectory {
                        visitToRecord = readTargetMetadata.itemIdentifier
                    }

                    readTargetMetadata.keepPermissionsListedByParent(from: existing)

                    if canUpdateTarget,
                       existing.status == Status.normal.rawValue,
                       readTargetMoved || (!persistDeletions && existing.deleted) || !existing.isInSameDatabaseStoreableRemoteState(readTargetMetadata)
                    {
                        logger.info("Depth 1 read target changed.", [.item: readTargetMetadata.ocId])
                        readTargetMetadata = existing.mergingRemoteMetadata(
                            readTargetMetadata,
                            preserveVisitedDirectory: false,
                            preserveDownloadState: keepExistingDownloadState,
                            lock: .useIncoming
                        )
                        metadatasToUpdate.insert(readTargetMetadata, at: 0)
                    }
                } else {
                    logger.info("Depth 1 read target is new.", [.item: readTargetMetadata.ocId])
                    readTargetMetadata.keepDownloaded = try inheritedKeepDownloaded(for: readTargetMetadata, in: db)
                    metadatasToCreate.insert(readTargetMetadata, at: 0)
                }
            }

            // Evict any logical-address duplicates before persisting fresh
            // payloads, so an ocId rotation (or rename whose target collides
            // with a third row) does not leave two non-deleted siblings at
            // the same `(account, serverUrl, fileName)`.
            for metadata in metadatasToCreate + metadatasToUpdate {
                try evictLogicalDuplicates(
                    of: metadata,
                    in: db,
                    preservingItemIdentifiers: movingItemIdentifiers,
                    rejectInFlightEvictions: true,
                    failedDownloadsReadStartedAt: fetchingDirectoryContents ? nil : readStartedAt
                )
            }

            // A working-set scan reconciles missing children after checking the other folders.
            if persistDeletions {
                for chunk in metadatasToDelete.map(\.itemIdentifier).chunked(into: Self.inClauseChunkSize) {
                    try ItemMetadataRecord
                        .filter(keys: chunk)
                        .updateAll(
                            db,
                            ItemMetadataRecord.Columns.deleted.set(to: true),
                            ItemMetadataRecord.Columns.syncTime.set(to: deletionTime.timeIntervalSinceReferenceDate)
                        )
                }
            }

            for metadata in metadatasToUpdate + metadatasToCreate {
                try ItemMetadataRecord(metadata).upsertRow(db)
            }

            if let visitToRecord {
                try ItemMetadataRecord
                    .filter(key: visitToRecord)
                    .updateAll(db, ItemMetadataRecord.Columns.visitedDirectory.set(to: true))
            }

            // Use the stored locations so a deferred deletion keeps a parked folder at its holding name.
            let storedDeletions = try itemMetadatas(itemIdentifiers: metadatasToDelete.map(\.itemIdentifier), in: db)
            let deletions = metadatasToDelete.map { candidate in
                var metadata = storedDeletions[candidate.itemIdentifier]?.metadata ?? candidate
                metadata.deleted = true
                return metadata
            }
            var changes = ChangeSet(
                created: metadatasToCreate,
                updated: metadatasToUpdate,
                deleted: deletions,
                alreadyDeletedItemIdentifiers: Set(missingMetadata.filter(\.deleted).map(\.itemIdentifier))
            )
            if !plan.predecessors.isEmpty {
                let pendingIds = Set(metadatasToUpdate.lazy.filter(\.hasPendingUpload).map(\.itemIdentifier))
                var relatedMoves = plan.predecessors.compactMap { itemIdentifier, preceding in
                    pendingIds.contains(itemIdentifier) || !pendingIds.isDisjoint(with: preceding) ? itemIdentifier : nil
                }
                while let itemIdentifier = relatedMoves.popLast() {
                    guard changes.pendingMovePredecessors[itemIdentifier] == nil,
                          let preceding = plan.predecessors[itemIdentifier]
                    else { continue }
                    changes.pendingMovePredecessors[itemIdentifier] = preceding
                    relatedMoves.append(contentsOf: preceding)
                }
            }
            guard !isCancelled() else { throw CancellationError() }
            let hasUnpersistedOmissions = !persistDeletions
                && storedDeletions.values.contains { !$0.deleted && !$0.isLockFileOfLocalOrigin }
            let hasDeferredDeletions = !retainedChildren.isEmpty
                || !withheldChildPaths.isEmpty
                || !plan.discardedOriginalIds.isEmpty
                || hasUnpersistedOmissions
            let updatedChildIds = Set(updatedMetadatas.map(\.itemIdentifier))
            changes.hasDeferredRemoteChanges = hasDeferredDeletions
                || metadatasToChange.hasDeferredRemoteChanges
                || existingMetadatas.contains { existing in
                    existing.hasPendingUpload && !updatedChildIds.contains(existing.itemIdentifier) && !movingItemIdentifiers.contains(existing.itemIdentifier)
                }
            guard !fetchingDirectoryContents else { return (updatedMetadatas, changes) }
            // An omitted child can still belong to this folder until its possible move is confirmed.
            storedListingItemIds.formUnion(retainedChildren)
            let savedItems = try itemMetadatas(itemIdentifiers: Array(storedListingItemIds), in: db)
            let listingParent = Self.trimListingUrl(serverUrl).precomposedStringWithCanonicalMapping
            var storedChildren = savedItems.filter { id, row in
                storedListingItemIds.contains(id) && !row.deleted && row.serverUrl.precomposedStringWithCanonicalMapping == listingParent
            }
            var listedMetadatas = updatedMetadatas.compactMap { listed -> SendableItemMetadata? in
                guard !plan.withheldIncomingItemIdentifiers.contains(listed.itemIdentifier) else { return nil }
                if storedListingItemIds.contains(listed.itemIdentifier) {
                    return storedChildren.removeValue(forKey: listed.itemIdentifier)?.metadata
                }
                return listed
            }
            listedMetadatas += storedChildren.values.map(\.metadata)
            var orderedListing = listedMetadatas
            // A refreshed rejection can become a pending copy during this merge.
            if !fetchingDirectoryContents,
               readTargetMetadata?.directory == true,
               plan.hasPendingUploads || !plan.conflictCopies.isEmpty
            {
                let listedItemIdentifiers = Set(listedMetadatas.map(\.itemIdentifier))
                let localCopies = try ItemMetadataRecord
                    .filter(
                        ItemMetadataRecord.Columns.account == account
                            && ItemMetadataRecord.hasServerUrl(equalTo: Self.trimListingUrl(serverUrl), includingDescendants: false)
                            && ItemMetadataRecord.Columns.status == Status.uploadConflictCopy.rawValue
                            && ItemMetadataRecord.Columns.deleted == false
                    )
                    .order(ItemMetadataRecord.Columns.fileName)
                    .fetchRecords(db, logger: logger)
                    .filter { !listedItemIdentifiers.contains($0.itemIdentifier) }
                    .map(\.metadata)
                // Keep the target first and report pending renames before the server children.
                orderedListing = Array(listedMetadatas.prefix(1)) + localCopies + listedMetadatas.dropFirst()
            }
            guard !isCancelled() else { throw CancellationError() }
            return (orderedListing, changes)
        }
    }

    private func isWorkingSetUploadLocation(_ item: ItemMetadataRecord) -> Bool {
        !item.isLockFileOfLocalOrigin
            && !isLockFileName(item.fileName)
            && account.filesRootRelativePath(for: item.remotePath(), sourceMetadata: item.metadata) != nil
    }

    /// Return pending uploads under the account's Files root so the working-set scan can revisit their parent directories.
    /// Return `nil` if the database read fails.
    func workingSetPendingUploads() -> [SendableItemMetadata]? {
        read("Could not read the pending working-set uploads.") { db in
            let columns = ItemMetadataRecord.Columns.self
            return try ItemMetadataRecord
                .filter(columns.account == account.ncKitAccount && ItemMetadataRecord.hasPendingUpload)
                .fetchRecords(db, logger: logger)
                .filter(isWorkingSetUploadLocation)
                .map(\.metadata)
        }
    }

    private func claimedConflictCopyOcIds(account: String, in db: Database) throws -> Set<String> {
        let candidates = try conflictCopyReceiptCandidates(account: account, in: db)
        return Set(candidates.compactMap { $0.uploadRecovery?.conflictCopyReceipt?.ocId })
    }

    private func conflictCopyReceiptCandidates(account: String, in db: Database) throws -> [ItemMetadataRecord] {
        let columns = ItemMetadataRecord.Columns.self
        return try ItemMetadataRecord
            .filter(
                columns.account == account
                    && columns.status == Status.uploadConflictCopy.rawValue
                    && columns.deleted == false
                    && columns.session != nil
            )
            .fetchRecords(db, logger: logger)
    }

    /// Keep the synthetic item visible until the receipt's bytes are verified.
    private func conflictCopyListingMetadata(_ received: SendableItemMetadata, localCopyIdsByServerId: [String: (ocId: String, itemIdentifier: String)]) -> SendableItemMetadata {
        guard !received.directory, let localCopy = localCopyIdsByServerId[received.ocId] else { return received }
        var metadata = received
        metadata.ocId = localCopy.ocId
        metadata.itemIdentifier = localCopy.itemIdentifier
        return metadata
    }

    /// Plan moves and deferrals for a complete listing. At a verified collision, schedule the local
    /// conflict-copy rename ahead of the replacement that takes its name.
    ///
    /// - Parameters:
    ///   - listing: The complete server listing, including the directory metadata when available.
    ///   - account: The account whose directory is listed.
    ///   - serverUrl: The URL of the listed directory.
    ///   - readStartedAt: When the server read started. A newer local write takes precedence over the listing.
    ///   - fetchingDirectoryContents: Use the server's versions for a directory download and leave conflict recovery to enumeration.
    ///   - presentsDownloadRenames: Allow item enumeration to report a same-directory rename after a failed download without moving the stored item when the old name is free.
    ///   - db: The database connection for the transaction that will apply the plan.
    /// - Returns: The planned moves, their ordering, and the items to defer or report under a conflict copy's local ID.
    /// - Throws: `NKError.staleRemoteRead` when the listing contains conflicting identities or locations that cannot be safely reconciled, or a database error.
    private func planListingMerge(
        _ listing: [SendableItemMetadata],
        account: String,
        serverUrl: String,
        readStartedAt: Date?,
        fetchingDirectoryContents: Bool,
        presentsDownloadRenames: Bool,
        in db: Database
    ) throws -> ListingMergePlan {
        let parentPath = Self.trimListingUrl(serverUrl)
        let target = listing.first.flatMap { $0.directory && $0.hasSameRemotePath(as: parentPath) ? $0 : nil }
        let children = target == nil ? listing[...] : listing.dropFirst()
        let columns = ItemMetadataRecord.Columns.self
        let siblings = try ItemMetadataRecord
            .filter(
                columns.account == account
                    && ItemMetadataRecord.hasServerUrl(equalTo: parentPath, includingDescendants: false)
                    && columns.deleted == false
                    && columns.isLockFileOfLocalOrigin == false
            )
            .fetchRecords(db, logger: logger)
        var existingById = try itemMetadatas(itemIdentifiers: listing.map(\.itemIdentifier), in: db)
        let serverIdsWithoutLiveRecords = Set(listing.lazy.filter { !$0.directory && existingById[$0.itemIdentifier]?.deleted != false }.map(\.ocId))
        let pendingCopiesByServerId = try pendingConflictCopiesByServerId(account: account, for: serverIdsWithoutLiveRecords, in: db)
        let localCopyIdsByServerId = pendingCopiesByServerId.mapValues { (ocId: $0.ocId, itemIdentifier: $0.itemIdentifier) }
        for copy in pendingCopiesByServerId.values {
            existingById[copy.itemIdentifier] = copy
        }
        let listingWithLocalCopyIds = listing.map { conflictCopyListingMetadata($0, localCopyIdsByServerId: localCopyIdsByServerId) }
        var storedItemsByPath = Dictionary(
            siblings.map { ($0.remotePath().precomposedStringWithCanonicalMapping, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var listedItemsById: [String: SendableItemMetadata] = [:]
        var listedIdsByPath: [String: String] = [:]
        // The original ID belongs to the local copy until File Provider receives the new ID.
        var discardedOriginalIds = Set(listing.compactMap { incoming -> String? in
            guard let stored = existingById[incoming.itemIdentifier],
                  stored.account == account,
                  stored.isPendingConflictCopy,
                  !stored.deleted
            else { return nil }
            return incoming.itemIdentifier
        })
        var withheld = Set<String>()
        for (incoming, received) in zip(listingWithLocalCopyIds, listing) where !discardedOriginalIds.contains(received.itemIdentifier) {
            if let previous = listedItemsById[incoming.itemIdentifier], !previous.hasSameLocation(as: incoming) {
                throw NKError.staleRemoteRead
            }
            let path = incoming.remotePath().precomposedStringWithCanonicalMapping
            if let occupant = listedIdsByPath[path], occupant != incoming.itemIdentifier {
                throw NKError.staleRemoteRead
            }
            listedItemsById[incoming.itemIdentifier] = incoming
            listedIdsByPath[path] = incoming.itemIdentifier
        }

        let canCreateConflictCopy: Bool
        if let target,
           !fetchingDirectoryContents,
           let readStartedAt,
           target.account == account
        {
            let isRoot = target.ocId == NSFileProviderItemIdentifier.rootContainer.rawValue
            if isRoot {
                canCreateConflictCopy = target.hasSameRemotePath(as: self.account.davFilesUrl)
                    || self.account.matchesDAVResponsePath(parentPath, to: self.account.davFilesUrl, sourceMetadata: target)
            } else if let cached = existingById[target.itemIdentifier] {
                canCreateConflictCopy = cached.directory
                    && !cached.deleted
                    && cached.hasSameLocation(as: target)
                    && cached.syncTime <= readStartedAt
            } else {
                canCreateConflictCopy = false
            }
        } else {
            canCreateConflictCopy = false
        }
        var reservedNames = Set<String>()
        var copies: [String: SendableItemMetadata] = [:]
        var predecessors: [String: Set<String>] = [:]
        for (incoming, received) in zip(listingWithLocalCopyIds, listing) {
            let path = incoming.remotePath().precomposedStringWithCanonicalMapping
            guard let storedAtPath = storedItemsByPath[path] else { continue }
            // A hidden original still occupies the server name it shares with its local copy.
            let originalOccupiesCopyName = storedAtPath.isPendingConflictCopy && received.itemIdentifier == storedAtPath.itemIdentifier
            let differentItem = incoming.itemIdentifier != storedAtPath.itemIdentifier && !discardedOriginalIds.contains(received.itemIdentifier)
            guard originalOccupiesCopyName || differentItem,
                  storedAtPath.hasPendingUpload || storedAtPath.status == Status.uploadError.rawValue,
                  canCreateConflictCopy,
                  let readStartedAt,
                  incoming.serverUrl.precomposedStringWithCanonicalMapping == parentPath.precomposedStringWithCanonicalMapping,
                  !received.ocId.isEmpty,
                  !storedAtPath.directory,
                  !storedAtPath.isUpload,
                  !hasActiveItemModification(itemIdentifier: storedAtPath.itemIdentifier),
                  !isStaleConflictListing(for: storedAtPath, readStartedAt: readStartedAt),
                  storedAtPath.syncTime <= readStartedAt,
                  isWorkingSetUploadLocation(storedAtPath)
            else { continue }

            if reservedNames.isEmpty {
                reservedNames = Set((siblings.map(\.fileName) + children.map(\.fileName)).map(Self.conflictNameKey))
            }
            let name = Self.conflictCopyName(storedAtPath.fileName, reserving: reservedNames)
            reservedNames.insert(Self.conflictNameKey(name))
            var copy = storedAtPath
            copy.updateLocation(serverUrl: storedAtPath.serverUrl, fileName: name)
            copy.fileNameView = name
            copy.name = name
            copy.lock = false
            copy.lockToken = nil
            copy.session = nil
            copy.status = Status.uploadConflictCopy.rawValue
            copy.uploaded = false
            copy.syncTime = Date()
            copies[storedAtPath.itemIdentifier] = copy.metadata
            if differentItem {
                predecessors[incoming.itemIdentifier, default: []].insert(storedAtPath.itemIdentifier)
            }
            if listedItemsById.removeValue(forKey: storedAtPath.itemIdentifier) != nil {
                discardedOriginalIds.insert(storedAtPath.itemIdentifier)
            }
        }

        var moves = Set(copies.keys)
        for (itemIdentifier, incoming) in listedItemsById where !withheld.contains(itemIdentifier) {
            guard let existing = existingById[itemIdentifier], existing.account == account else { continue }
            let failedBeforeListing = canMoveFailedDownload(existing, readStartedAt: readStartedAt)
            if existing.deleted {
                // A source listing may have tombstoned the failed download before this folder listed its new address.
                if failedBeforeListing, !fetchingDirectoryContents {
                    moves.insert(itemIdentifier)
                }
                continue
            }
            guard !existing.hasSameLocation(as: incoming) else { continue }
            let previousPath = existing.remotePath().precomposedStringWithCanonicalMapping
            storedItemsByPath[previousPath] = existing
            if isStaleConflictListing(for: existing, readStartedAt: readStartedAt) {
                continue
            }
            if existing.hasPendingUpload {
                if existing.isPendingConflictCopy {
                    if let relocated = relocatedFailedUpload(existing, to: incoming, readStartedAt: readStartedAt, movingAcceptedConflictCopy: true) {
                        copies[itemIdentifier] = relocated
                        moves.insert(itemIdentifier)
                    } else {
                        withheld.insert(itemIdentifier)
                    }
                } else {
                    let allowsAbandonedUpload = existing.isUpload
                        && target != nil
                        && readStartedAt != nil
                        && !fetchingDirectoryContents
                        && !hasActiveItemModification(itemIdentifier: existing.itemIdentifier)
                    let moved = reconcileRejectedUpload(existing, to: incoming, keepExistingDownloadState: true, readStartedAt: readStartedAt)
                        ?? relocatedFailedUpload(
                            existing,
                            to: incoming,
                            readStartedAt: readStartedAt,
                            allowsAbandonedUpload: allowsAbandonedUpload
                        )
                    if moved != nil {
                        moves.insert(itemIdentifier)
                    } else {
                        withheld.insert(itemIdentifier)
                    }
                }
            } else {
                if failedBeforeListing {
                    let sameFolder = existing.serverUrl == incoming.serverUrl
                    let oldNameStillFree = listedIdsByPath[previousPath] == nil
                    if sameFolder, fetchingDirectoryContents || (presentsDownloadRenames && oldNameStillFree) {
                        continue
                    }
                    guard !fetchingDirectoryContents else { throw NKError.staleRemoteRead }
                } else {
                    guard canRefreshFromListing(existing, readStartedAt: readStartedAt),
                          readStartedAt.map({ existing.syncTime <= $0 }) != false
                    else { throw NKError.staleRemoteRead }
                }
                moves.insert(itemIdentifier)
            }
        }

        for (itemIdentifier, incoming) in listedItemsById where !withheld.contains(itemIdentifier) {
            let path = incoming.remotePath().precomposedStringWithCanonicalMapping
            let storedAtPath = try storedItemsByPath[path] ?? (target?.itemIdentifier == itemIdentifier ? itemMetadata(account: account, locatedAtRemoteUrl: path, in: db) : nil)
            guard let storedAtPath, storedAtPath.itemIdentifier != itemIdentifier, !storedAtPath.deleted, storedAtPath.account == account else { continue }
            if moves.contains(storedAtPath.itemIdentifier) {
                predecessors[itemIdentifier, default: []].insert(storedAtPath.itemIdentifier)
                continue
            }
            let protectsDescendant = try storedAtPath.directory && containsPendingUpload(below: path, account: account, in: db)
            if storedAtPath.hasPendingUpload || storedAtPath.status == Status.uploadError.rawValue || protectsDescendant {
                if target?.itemIdentifier == itemIdentifier {
                    throw NKError.staleRemoteRead
                }
                withheld.insert(itemIdentifier)
            } else if withheld.contains(storedAtPath.itemIdentifier) || !storedAtPath.directory || !incoming.directory {
                if storedAtPath.status != Status.normal.rawValue {
                    guard !fetchingDirectoryContents, canMoveFailedDownload(storedAtPath, readStartedAt: readStartedAt) else {
                        throw NKError.staleRemoteRead
                    }
                }
            }
        }

        // An item whose move was deferred still occupies its old path. Defer items that need that path.
        var pending = Array(withheld.subtracting(copies.keys))
        while let id = pending.popLast() {
            moves.remove(id)
            for (dependent, required) in predecessors where required.contains(id) && withheld.insert(dependent).inserted {
                pending.append(dependent)
            }
        }
        if let target, withheld.contains(target.itemIdentifier) {
            throw NKError.staleRemoteRead
        }
        let parentHasPendingUploads = try containsPendingUpload(below: parentPath, account: account, in: db)
        return (
            moves,
            predecessors,
            parentHasPendingUploads,
            withheld,
            discardedOriginalIds,
            localCopyIdsByServerId,
            copies.values.filter { moves.contains($0.itemIdentifier) }
        )
    }

    /// Find local copies whose upload receipts identify the listed server files. Skip IDs claimed by more than one copy.
    private func pendingConflictCopiesByServerId(account: String, for serverIdsWithoutLiveRecords: Set<String>, in db: Database) throws -> [String: ItemMetadataRecord] {
        guard !serverIdsWithoutLiveRecords.isEmpty else { return [:] }
        let copies = try conflictCopyReceiptCandidates(account: account, in: db)
        let receiptMatches = copies.compactMap { copy -> (acceptedOcId: String, copy: ItemMetadataRecord)? in
            guard let acceptedOcId = copy.uploadRecovery?.conflictCopyReceipt?.ocId, serverIdsWithoutLiveRecords.contains(acceptedOcId) else { return nil }
            return (acceptedOcId, copy)
        }
        return Dictionary(grouping: receiptMatches, by: \.acceptedOcId).compactMapValues { $0.count == 1 ? $0.first?.copy : nil }
    }

    private static func conflictNameKey(_ name: String) -> String {
        name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    /// Choose a name that fits the 255-byte filename limit and avoids both stored and listed sibling names.
    private static func conflictCopyName(_ original: String, reserving occupied: Set<String>) -> String {
        let parts = original as NSString
        let fileExtension = parts.pathExtension
        let maximumNameBytes = 255
        var candidate: String
        var attempt = 0
        repeat {
            attempt += 1
            let label = attempt == 1 ? " (conflicted copy)" : " (conflicted copy \(attempt))"
            var stem = parts.deletingPathExtension
            var suffix = fileExtension.isEmpty ? "" : ".\(fileExtension)"
            while stem.utf8.count + label.utf8.count + suffix.utf8.count > maximumNameBytes {
                if stem.isEmpty {
                    suffix.removeLast()
                } else {
                    stem.removeLast()
                }
            }
            candidate = stem + label + (suffix == "." ? "" : suffix)
        } while occupied.contains(conflictNameKey(candidate))
        return candidate
    }

    private static func trimListingUrl(_ url: String) -> String {
        url.last == "/" ? String(url.dropLast()) : url
    }

    /// Update the transfer status. Starting an edited upload assigns a fresh attempt ID.
    public func setStatusForItemMetadata(
        _ metadata: SendableItemMetadata,
        status: Status
    ) -> SendableItemMetadata? {
        write("Could not update status for item metadata.", [.item: metadata.ocId, .eTag: metadata.etag, .name: metadata.fileName]) { db in
            guard var record = try itemMetadata(itemIdentifier: metadata.itemIdentifier, in: db) else {
                logger.debug("Cannot update the status of a missing item.", [.item: metadata.ocId])
                return nil
            }
            if status == .uploading {
                if record.awaitsUploadVerification {
                    return record.metadata
                }
                record.session = record.uploadRecovery?.makeSessionIdentifier() ?? UUID().uuidString
            }

            record.status = status.rawValue
            if record.isDownload {
                record.downloaded = false
            } else if record.isUpload {
                record.uploaded = false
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

    /// Save the upload session before sending content. A conflict-copy retry must verify a possible prior write before trying to create the copy again.
    ///
    /// - Parameters:
    ///   - ocId: The item ID in the local database.
    ///   - destinationURL: The upload destination to check against the item's current path.
    ///   - baseVersion: The content version File Provider based the edit on.
    ///   - allowsFirstSyncUpload: Allow File Provider's before-first-sync version for an item outside upload recovery.
    ///   - replacingVerificationSession: The current verification session when sending another edit to an already accepted conflict copy.
    ///   - conflictCopyAttempt: The verified remote digest and the digest of the newer local content. The verified digest must match one in the saved receipt.
    /// - Returns: The metadata for the saved attempt or the existing verification session. Returns `nil` if the item is gone or the session cannot be replaced.
    /// - Throws: An upload reconciliation error when the destination or base version is stale, or a database error.
    func beginContentUpload(
        itemIdentifier: String,
        destinationURL: String,
        baseVersion: Data,
        allowsFirstSyncUpload: Bool = false,
        replacingVerificationSession: String? = nil,
        conflictCopyAttempt: (verifiedDigest: String, localDigest: String)? = nil
    ) throws -> SendableItemMetadata? {
        try write(durability: .full) { db in
            guard var item = try itemMetadata(itemIdentifier: itemIdentifier, in: db), !item.deleted else { return nil }
            try validateContentUpload(
                item,
                at: destinationURL,
                baseVersion: baseVersion,
                allowsFirstSyncUpload: allowsFirstSyncUpload
            )

            let session: String
            if let replacingVerificationSession {
                guard item.awaitsUploadVerification,
                      item.session == replacingVerificationSession,
                      let conflictCopyAttempt,
                      let receipt = item.uploadRecovery?.conflictCopyReceipt,
                      let acceptedOcId = receipt.ocId,
                      conflictCopyAttempt.verifiedDigest == receipt.digest
                      || conflictCopyAttempt.verifiedDigest == receipt.attemptedDigest
                else { return nil }

                session = UploadRecovery.conflictCopyVerification(
                    digest: conflictCopyAttempt.verifiedDigest,
                    ocId: acceptedOcId,
                    attemptedDigest: conflictCopyAttempt.localDigest
                ).makeSessionIdentifier()
            } else if item.awaitsUploadVerification {
                return item.metadata
            } else if item.isPendingConflictCopy {
                if item.isUpload, item.uploadRecovery?.isConflictCopyStaging != true {
                    // An earlier attempt may already have created a file that has since moved.
                    session = UploadRecovery.conflictCopyVerification(digest: nil, ocId: nil).makeSessionIdentifier()
                } else {
                    session = UploadRecovery.conflictCopyStaging.makeSessionIdentifier()
                }
            } else {
                session = item.uploadRecovery?.makeSessionIdentifier() ?? UUID().uuidString
            }

            try item.updateChanges(db) {
                if !$0.isPendingConflictCopy {
                    $0.status = Status.uploading.rawValue
                }
                $0.uploaded = false
                $0.session = session
            }
            return item.metadata
        }
    }

    /// Mark the first destination write before allowing the request to leave the client.
    ///
    /// - Returns: The new upload session ID to use when recording the result.
    func markConflictCopyDestinationStarted(itemIdentifier: String, stagingSession: String, destinationURL: String) throws -> String {
        try write(durability: .full) { db in
            guard var item = try itemMetadata(itemIdentifier: itemIdentifier, in: db),
                  !item.deleted,
                  item.isPendingConflictCopy,
                  item.session == stagingSession,
                  item.uploadRecovery?.isConflictCopyStaging == true,
                  matchesUploadPath(destinationURL, item: item)
            else { throw NKError.metadataDatabaseWriteFailed }
            let session = UUID().uuidString
            try item.updateChanges(db) { $0.session = session }
            return session
        }
    }

    /// Check the edit's base version before moving or renaming its server file so a rejected upload leaves the source in place.
    ///
    /// - Parameter allowsFirstSyncUpload: Allow File Provider's before-first-sync version for an item outside upload recovery.
    func checkMoveBeforeContentUpload(
        _ metadata: SendableItemMetadata,
        baseVersion: Data,
        allowsFirstSyncUpload: Bool
    ) throws {
        try writer.read { db in
            guard let item = try itemMetadata(itemIdentifier: metadata.itemIdentifier, in: db), !item.deleted else {
                throw NSFileProviderError(.cannotSynchronize)
            }
            try validateContentUpload(
                item,
                at: metadata.remotePath(),
                baseVersion: baseVersion,
                allowsFirstSyncUpload: allowsFirstSyncUpload
            )
        }
    }

    private func matchesUploadPath(_ path: String, item: ItemMetadataRecord) -> Bool {
        item.hasSameRemotePath(as: path)
            || account.matchesDAVResponsePath(item.remotePath(), to: path, sourceMetadata: item)
    }

    /// Check the destination and the edit's base version. Recovery after a conflict requires a fresh server version.
    private func validateContentUpload(
        _ item: ItemMetadataRecord,
        at destinationURL: String,
        baseVersion: Data,
        allowsFirstSyncUpload: Bool
    ) throws {
        guard matchesUploadPath(destinationURL, item: item), item.status != Status.uploadAwaitingReconciliation.rawValue else {
            throw UploadReconciliationError.awaitingListing
        }
        let conflictNeedsRefresh = item.uploadRecovery?.conflictNeedsRefresh
        if let conflictNeedsRefresh {
            guard !conflictNeedsRefresh,
                  baseVersion != NSFileProviderItemVersion.beforeFirstSyncComponent,
                  !item.etag.isEmpty
            else { throw UploadReconciliationError.versionConflict }
        }
        if allowsFirstSyncUpload,
           baseVersion == NSFileProviderItemVersion.beforeFirstSyncComponent,
           item.uploadRecovery == nil
        {
            return
        }
        if conflictNeedsRefresh != nil || (item.status == Status.uploadError.rawValue && item.uploaded) {
            let serverVersion = (item.fileProviderContentVersion ?? item.etag).utf8
            guard !baseVersion.isEmpty, !serverVersion.isEmpty else {
                throw UploadReconciliationError.awaitingListing
            }
            if !baseVersion.elementsEqual(serverVersion) {
                throw UploadReconciliationError.versionConflict
            }
        }
    }

    /// Keep a verification session when the server accepted the edit and its version is still unknown.
    ///
    /// - Parameters:
    ///   - verifiedRemotePath: When supplied, record the failure only if the row still identifies the verified path.
    ///   - awaitingReconciliation: Require a fresh listing before retrying an ordinary upload whose identity or version is uncertain.
    ///   - recovery: The information needed to retry or verify the upload. `nil` clears the session.
    /// - Returns: The updated metadata, or `nil` if the attempt no longer applies or the write fails.
    @discardableResult
    func recordUploadFailure(
        _ attempted: SendableItemMetadata,
        errorDescription: String,
        staleLockToken: String?,
        serverVersionConflict: Bool = false,
        verifiedRemotePath: String? = nil,
        awaitingReconciliation: Bool = false,
        recovery: UploadRecovery? = nil
    ) -> SendableItemMetadata? {
        write("Could not record upload failure.", [.item: attempted.ocId]) { db -> SendableItemMetadata? in
            guard let attemptID = attempted.session,
                  !attemptID.isEmpty,
                  var record = try itemMetadata(itemIdentifier: attempted.itemIdentifier, in: db),
                  !record.deleted,
                  record.isUpload || record.awaitsUploadVerification,
                  record.session == attemptID
            else { return nil }
            if let verifiedRemotePath, !matchesUploadPath(verifiedRemotePath, item: record) {
                return nil
            }

            try record.updateChanges(db) {
                if !$0.isPendingConflictCopy {
                    $0.status = awaitingReconciliation ? Status.uploadAwaitingReconciliation.rawValue : Status.uploadError.rawValue
                }
                $0.session = recovery?.makeSessionIdentifier() ?? ""
                $0.sessionError = errorDescription
                if awaitingReconciliation || serverVersionConflict || $0.isPendingConflictCopy {
                    $0.syncTime = Date()
                }
                if serverVersionConflict, !awaitingReconciliation, !$0.isPendingConflictCopy {
                    // File Provider keeps the rejected edit. Enumeration can refresh the server copy.
                    $0.uploaded = true
                }
                if let staleLockToken, $0.lockToken == staleLockToken {
                    $0.lockToken = nil
                }
            }
            return record.metadata
        } ?? nil
    }

    /// Clear the upload state and retain a tombstone until File Provider receives the deletion.
    private static func retirePendingUpload(_ item: inout ItemMetadataRecord, at date: Date) {
        // If the original was moved, its next listing can restore its own metadata and content state.
        item.deleted = true
        item.status = Status.normal.rawValue
        item.downloaded = false
        item.uploaded = true
        item.fileProviderContentVersion = nil
        item.chunkUploadId = nil
        item.session = nil
        item.syncTime = date
    }

    /// Check whether the database records the receipt's server file at another path so a retry won't recreate the copy at its old path.
    func conflictCopyWasPublishedAtAnotherPath(_ pending: SendableItemMetadata) -> Bool {
        guard pending.isPendingConflictCopy,
              let acceptedId = pending.uploadRecovery?.conflictCopyReceipt?.ocId,
              let existing = itemMetadata(ocId: acceptedId),
              !existing.deleted,
              existing.account == pending.account
        else { return false }
        return !existing.hasSameLocation(as: pending)
    }

    /// Mark the pending upload as deleted while holding the item reservation. The row must still match `expected`.
    func discardPendingUploadWhileModifying(_ expected: SendableItemMetadata) throws {
        try write(durability: .full) { db in
            guard var item = try itemMetadata(itemIdentifier: expected.itemIdentifier, in: db),
                  item.retainsLocalUpload,
                  item.metadata == expected
            else { throw NSFileProviderError(.cannotSynchronize) }
            try item.updateChanges(db) {
                Self.retirePendingUpload(&$0, at: Date())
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
    ///
    /// - Parameters:
    ///   - existingLocationOnly: Refresh only a downloaded file at its stored path, if its transfer state permits it.
    ///   - keptElsewhere: Item identifiers of rows the server still lists at their stored location, which the item read does not take.
    ///   - listedWithoutStoredRow: The `ocId`s of read items which had no live row when their stored locations were checked; the item read does not take a live row of such an item written elsewhere since.
    func reconcileItemMetadataFromRemoteRead(
        _ received: SendableItemMetadata,
        readStartedAt: Date,
        existingLocationOnly: Bool = false,
        keptElsewhere: Set<String> = [],
        listedWithoutStoredRow: Set<String> = [],
        isCancelled: @Sendable @escaping () -> Bool
    ) async throws -> (metadata: SendableItemMetadata, changes: ChangeSet) {
        // GRDB's async writer handles Swift task cancellation while waiting for the writer.
        try await writer.writeWithoutTransaction { db in
            var prepared: (metadata: SendableItemMetadata, changes: ChangeSet)?
            do {
                return try self.writeTransaction(in: db, durability: .full) { db in
                    guard !isCancelled() else { throw CancellationError() }
                    let received = try self.resolvingItemIdentifiers(
                        of: [received],
                        keptElsewhere: keptElsewhere,
                        listedWithoutStoredRow: listedWithoutStoredRow,
                        in: db
                    )[0]

                    if try self.localTransferOccupyingLocation(of: received, in: db) != nil {
                        throw NKError.staleRemoteRead
                    }
                    let existing = try self.itemMetadata(itemIdentifier: received.itemIdentifier, in: db)
                    if let existing, existing.isPendingConflictCopy, !existing.deleted {
                        throw NKError.staleRemoteRead
                    }
                    if existingLocationOnly {
                        guard let existing,
                              !existing.deleted,
                              !existing.directory,
                              existing.downloaded,
                              self.canRefreshFromListing(existing, readStartedAt: readStartedAt),
                              existing.hasSameLocation(as: received)
                        else { throw NKError.staleRemoteRead }
                    }
                    if !received.directory, existing?.deleted != false {
                        let claimedCopyIds = try self.claimedConflictCopyOcIds(account: received.account, in: db)
                        if claimedCopyIds.contains(received.ocId) {
                            throw NKError.staleRemoteRead
                        }
                    }

                    let metadata: SendableItemMetadata
                    let changes: ChangeSet
                    if let existing {
                        let relocated = self.relocatedFailedUpload(existing, to: received, readStartedAt: readStartedAt)
                        if existing.hasPendingUpload, relocated == nil {
                            return (existing.metadata, ChangeSet())
                        }
                        // An upload or lock change can finish while PROPFIND is in flight.
                        guard existing.syncTime <= readStartedAt else {
                            throw NKError.staleRemoteRead
                        }
                        if existingLocationOnly,
                           existing.uploadRecovery?.conflictNeedsRefresh != true,
                           existing.isInSameDatabaseStoreableRemoteState(received)
                        {
                            return (existing.metadata, ChangeSet())
                        }
                        var refreshed = relocated ?? existing.mergingRemoteMetadata(
                            received,
                            preserveVisitedDirectory: true,
                            preserveDownloadState: true,
                            lock: .preserveLocal
                        )
                        if existingLocationOnly, existing.isDownload {
                            refreshed.status = existing.status
                        }
                        metadata = refreshed
                        changes = ChangeSet(updated: [metadata])
                    } else {
                        var newMetadata = received
                        newMetadata.keepDownloaded = try self.inheritedKeepDownloaded(for: received, in: db)
                        metadata = newMetadata
                        changes = ChangeSet(created: [metadata])
                    }

                    if existingLocationOnly {
                        try ItemMetadataRecord(metadata).upsertRow(db)
                    } else {
                        // File Provider can retry a failed upload at the reported address once it is persisted.
                        if !metadata.hasPendingUpload {
                            prepared = (metadata, changes)
                        }
                        _ = try self.placeDirectory(metadata, in: db)
                        try self.insertItemMetadata(metadata, in: db)
                    }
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
    func setMaterializationStates(_ states: [(itemIdentifier: String, downloaded: Bool?, visitedDirectory: Bool?)], durability: WriteDurability = .full) {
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
                    .filter(key: state.itemIdentifier)
                    .updateAll(db, assignments)
            }
        }
    }

    /// Records that the provider returned `.excludedFromSync` for an item.
    ///
    /// The marker is stored separately from item metadata so remote enumeration and
    /// materialization updates cannot overwrite it before the system calls `deleteItem`.
    ///
    /// - Parameter itemIdentifier: The file provider item identifier to mark.
    /// - Returns: `true` when the marker was stored successfully.
    @discardableResult
    func markItemAsExcludedFromSync(itemIdentifier: String) -> Bool {
        write("Could not mark item as excluded from sync.", [.item: itemIdentifier]) { db in
            try ExcludedFromSyncItemRecord(itemIdentifier: itemIdentifier).upsert(db)
            return true
        } ?? false
    }

    /// Returns whether an item is awaiting the deletion callback caused by `.excludedFromSync`, or `false` when the database cannot be read.
    /// - Parameter itemIdentifier: The file provider item identifier to look up.
    func isItemExcludedFromSync(itemIdentifier: String) -> Bool {
        (try? excludedFromSyncMarkerExists(itemIdentifier: itemIdentifier)) ?? false
    }

    /// Returns whether an item is awaiting the deletion callback caused by `.excludedFromSync`.
    ///
    /// Throws when the database cannot be read, so a caller about to delete on the server can refuse instead of treating an excluded item as an ordinary deletion.
    ///
    func excludedFromSyncMarkerExists(itemIdentifier: String) throws -> Bool {
        try writer.read { db in
            try ExcludedFromSyncItemRecord.exists(db, key: itemIdentifier)
        }
    }

    /// Removes the durable exclusion marker after local metadata deletion succeeds.
    /// - Parameter itemIdentifier: The file provider item identifier whose marker should be removed.
    /// - Returns: `true` when the marker was removed successfully or was already absent.
    @discardableResult
    func removeExcludedFromSyncMarker(itemIdentifier: String) -> Bool {
        write("Could not remove excluded-from-sync marker.", [.item: itemIdentifier]) { db in
            _ = try ExcludedFromSyncItemRecord.deleteOne(db, key: itemIdentifier)
            return true
        } ?? false
    }

    /// Stores a page and its optional target in one transaction, preserving local metadata.
    /// Returns the metadata for the children after commit, or `nil` if the transaction fails.
    ///
    /// `cachedSince` is when the server listed the result set the page is cut from. A child whose row was stored after it is newer than the page: the row stays as it is and is returned as stored, unless it is a tombstone, which is left out.
    ///
    /// - Parameters:
    ///   - expectedDirectory: The directory ID and path that must still match before applying the page.
    ///   - keptElsewhere: Item identifiers of rows the server still lists at their stored location outside this page, which a listed item of the same `ocId` does not take.
    ///   - listedWithoutStoredRow: The `ocId`s of listed items which had no live row when their stored locations were checked; a listed item does not take a live row of such an item written elsewhere since.
    ///   - isCancelled: Check before writing and before committing the page.
    ///   - noteDeferredChange: Called once after commit if the page left a change for a complete listing.
    func persistPaginatedMetadata(
        target: SendableItemMetadata?,
        children: [SendableItemMetadata],
        cachedSince: Date? = nil,
        readStartedAt: Date? = nil,
        expectedDirectory: (ocId: String, path: String)? = nil,
        keptElsewhere: Set<String> = [],
        listedWithoutStoredRow: Set<String> = [],
        isCancelled: @Sendable @escaping () -> Bool = { false },
        noteDeferredChange: () -> Void = {}
    ) -> [SendableItemMetadata]? {
        var currentItem: SendableItemMetadata?
        var deferred = false
        do {
            let saved = try write(durability: .relaxed) { db in
                guard !isCancelled() else { throw CancellationError() }
                let resolved = try resolvingItemIdentifiers(
                    of: (target.map { [$0] } ?? []) + children,
                    keptElsewhere: keptElsewhere,
                    listedWithoutStoredRow: listedWithoutStoredRow,
                    in: db
                )
                let target = target == nil ? nil : resolved.first
                let children = Array(resolved.dropFirst(target == nil ? 0 : 1))
                if let expectedDirectory {
                    let verifiedFirstTarget = target?.directory == true && target?.ocId == expectedDirectory.ocId
                    try checkLiveListingDirectory(
                        ocId: expectedDirectory.ocId,
                        path: expectedDirectory.path,
                        allowingTombstoneAtReadStart: verifiedFirstTarget ? readStartedAt : nil,
                        in: db
                    )
                }
                // Defer both sightings if the same identifier still has two possible locations.
                let ambiguous = Dictionary(grouping: children, by: \.itemIdentifier).values.contains { sightings in
                    Set(sightings.map { $0.remotePath() }).count > 1
                }
                guard !ambiguous else { throw NKError.staleRemoteRead }
                var claimedCopyIds: Set<String>?
                func isClaimedConflictCopy(_ ocId: String) throws -> Bool {
                    let ids = try claimedCopyIds ?? claimedConflictCopyOcIds(account: account.ncKitAccount, in: db)
                    claimedCopyIds = ids
                    return ids.contains(ocId)
                }
                if let target {
                    guard try localTransferOccupyingLocation(of: target, in: db) == nil else { throw NKError.staleRemoteRead }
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
                    if let owner = try localTransferOccupyingLocation(of: child, includeDownloads: true, in: db) {
                        deferred = true
                        return owner.metadata
                    }
                    return try addItemMetadataPreservingLocalState(
                        child,
                        cachedSince: cachedSince,
                        readStartedAt: readStartedAt,
                        isClaimedConflictCopy: isClaimedConflictCopy,
                        noteDeferredChange: { deferred = true },
                        in: db
                    )
                }
                guard !isCancelled() else { throw CancellationError() }
                currentItem = nil
                return savedChildren
            }
            if deferred {
                noteDeferredChange()
            }
            return saved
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
    ///
    /// - Parameters:
    ///   - isClaimedConflictCopy: Checks whether a local copy's upload receipt already identifies this server item.
    ///   - noteDeferredChange: Records that this item needs a complete listing to reconcile.
    private func addItemMetadataPreservingLocalState(
        _ metadata: SendableItemMetadata,
        isTargetDirectory: Bool = false,
        cachedSince: Date? = nil,
        readStartedAt: Date?,
        isClaimedConflictCopy: (String) throws -> Bool = { _ in false },
        noteDeferredChange: () -> Void = {},
        in db: Database
    ) throws -> SendableItemMetadata? {
        var toWrite = metadata
        var unchangedSince: Int64?

        let existing = try itemMetadata(itemIdentifier: metadata.itemIdentifier, in: db)
        if existing?.deleted != false, try isClaimedConflictCopy(metadata.ocId) {
            noteDeferredChange()
            return nil
        }
        if let existing {
            if existing.isPendingConflictCopy, !existing.deleted {
                noteDeferredChange()
                return nil
            }
            // Keep the existing identity at its recorded address until a complete listing can reconcile the transfer.
            let awaitsCompleteListing = existing.isDownload
                || existing.status == Status.downloadError.rawValue
                || (existing.status == Status.uploadError.rawValue && existing.uploaded)
            if !existing.deleted,
               awaitsCompleteListing,
               !existing.hasSameLocation(as: metadata)
            {
                noteDeferredChange()
                return nil
            }
            let newerThanCachedPage = cachedSince.map { existing.syncTime > $0 } ?? false
            if newerThanCachedPage
                || isStaleConflictListing(for: existing, readStartedAt: readStartedAt)
                || isStaleFileListing(existing, incoming: metadata, readStartedAt: readStartedAt)
            {
                guard !existing.deleted else { return nil }
                if !existing.directory,
                   existing.serverUrl.precomposedStringWithCanonicalMapping != metadata.serverUrl.precomposedStringWithCanonicalMapping
                {
                    return nil
                }
                return existing.metadata
            }

            // A page cannot prove that the local name can be vacated, even when it finds the ID elsewhere.
            if existing.hasPendingUpload {
                guard existing.hasSameLocation(as: metadata) else {
                    noteDeferredChange()
                    return nil
                }
                if let refreshed = reconcileRejectedUpload(
                    existing,
                    to: metadata,
                    keepExistingDownloadState: true,
                    readStartedAt: readStartedAt
                ) {
                    try insertItemMetadata(refreshed, in: db)
                    return refreshed
                }
                return existing.metadata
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
                && existing.status == toWrite.status
                && existing.uploadRecovery?.conflictNeedsRefresh != true
                && existing.hasSameLocation(as: toWrite)
                && existing.isInSameDatabaseStoreableRemoteState(toWrite)

            if remoteStateUnchanged {
                // An ocId lookup can find a moved or deleted row, so check location and deletion state.
                // Compare visitedDirectory separately because it is local-only.
                if existing.visitedDirectory == toWrite.visitedDirectory {
                    logger.debug("Skipping item metadata write; database already holds this remote state.", [.item: toWrite.ocId, .name: toWrite.fileName])

                    // The row is not rewritten, but it was listed: a listing concludes about the
                    // children it did not return by the stamp of the ones it did, so the stamp moves
                    // on its own, and the reported mark moves with it.
                    let unchangedRevision = try revision(itemIdentifier: toWrite.itemIdentifier, in: db)
                    try ItemMetadataRecord
                        .filter(key: toWrite.itemIdentifier)
                        .updateAll(db, ItemMetadataRecord.Columns.syncTime.set(to: max(toWrite.syncTime, existing.syncTime).timeIntervalSinceReferenceDate))
                    toWrite.syncTime = max(toWrite.syncTime, existing.syncTime)
                    if let unchangedRevision {
                        try carryReportedMark(itemIdentifier: toWrite.itemIdentifier, unchangedSince: unchangedRevision, in: db)
                    }
                    return toWrite
                }

                unchangedSince = try revision(itemIdentifier: existing.itemIdentifier, in: db)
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
            try carryReportedMark(itemIdentifier: toWrite.itemIdentifier, unchangedSince: unchangedSince, in: db)
        }

        return toWrite
    }

    ///
    /// Mark an item as deleted.
    ///
    /// This is a soft delete and does not actually delete data for which there is ``removeItemMetadata(itemIdentifier:)``.
    ///
    /// - Parameters:
    ///     - itemIdentifier: The unique identifier of the item.
    ///
    @discardableResult public func deleteItemMetadata(itemIdentifier: String) -> Bool {
        write("Could not mark item as deleted.", [.item: itemIdentifier]) { db in
            try ItemMetadataRecord
                .filter(key: itemIdentifier)
                .updateAll(db, ItemMetadataRecord.Columns.deleted.set(to: true))
            logger.debug("Marked item as deleted.", [.item: itemIdentifier])
            return true
        } ?? false
    }

    ///
    /// Hard delete an item.
    ///
    /// Unlike ``deleteItemMetadata(itemIdentifier:)``, this actually deletes a data record.
    ///
    /// - Parameters:
    ///     - itemIdentifier: The unique identifier of the item.
    ///
    public func removeItemMetadata(itemIdentifier: String) {
        write("Could not remove item metadata.", [.item: itemIdentifier]) { db in
            _ = try ItemMetadataRecord.deleteOne(db, key: itemIdentifier)
            logger.debug("Removed item metadata from database.", [.item: itemIdentifier])
        }
    }

    public func renameItemMetadata(itemIdentifier: String, newServerUrl: String, newFileName: String) {
        write("Could not rename filename of item metadata with item identifier \(itemIdentifier) to proposed name \(newFileName) at proposed serverUrl \(newServerUrl).") { db in
            try renameItemMetadata(itemIdentifier: itemIdentifier, newServerUrl: newServerUrl, newFileName: newFileName, in: db)
        }
    }

    func renameItemMetadata(itemIdentifier: String, newServerUrl: String, newFileName: String, in db: Database) throws {
        guard var itemMetadata = try itemMetadata(itemIdentifier: itemIdentifier, in: db) else {
            logger.error("Could not find an item with item identifier \(itemIdentifier) to rename to \(newFileName)")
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
        itemIdentifier: String,
        sourcePath: String,
        newServerUrl: String,
        newFileName: String,
        isCancelled: @Sendable @escaping () -> Bool
    ) async throws -> SendableItemMetadata {
        try await writer.writeWithoutTransaction { db in
            try self.writeTransaction(in: db, durability: .full) { db in
                guard !isCancelled() else { throw CancellationError() }
                guard var metadata = try self.itemMetadata(itemIdentifier: itemIdentifier, in: db)?.metadata, !metadata.deleted else {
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

        return NSFileProviderItemIdentifier(parentDirectoryMetadata.itemIdentifier)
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
        return NSFileProviderItemIdentifier(parentMetadata.itemIdentifier)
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

            var updatedItemIdentifiers = Set(updatedItems.map(\.itemIdentifier))
            var deletedItemIdentifiers = Set(deletedItems.map(\.itemIdentifier))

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
                        guard deletedItemIdentifiers.contains(child.itemIdentifier) == false else {
                            continue
                        }

                        deletedItemIdentifiers.insert(child.itemIdentifier)
                        deletedItems.append(sendableMetadata)
                        logger.debug("Appended deleted item to working set changes.", [.item: child.ocId, .url: serverUrl])
                    } else {
                        guard updatedItemIdentifiers.contains(child.itemIdentifier) == false else {
                            continue
                        }

                        updatedItemIdentifiers.insert(child.itemIdentifier)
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

                    guard !deletedItemIdentifiers.contains(child.itemIdentifier) else {
                        continue
                    }

                    deletedItemIdentifiers.insert(child.itemIdentifier)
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
