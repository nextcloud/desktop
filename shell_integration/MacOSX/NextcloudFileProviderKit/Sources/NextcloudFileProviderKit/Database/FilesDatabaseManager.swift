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
    private let accountSnapshot: OSAllocatedUnfairLock<Account>
    var account: Account {
        accountSnapshot.withLock { $0 }
    }

    let syncOperations = SyncOperations()
    /// Share ownership and the starting ETag and path across managers accessing the same database.
    static let downloadOperations = OSAllocatedUnfairLock(initialState: [String: [String: ActiveDownload]]())
    private static let itemModifications = OSAllocatedUnfairLock(initialState: [String: Set<String>]())

    /// The open database: a pool on the domain's file, or an in-memory queue when no directory is available.
    let writer: any DatabaseWriter

    /// The database identifier at the time this manager opened it. Replacing the database or
    /// switching its DAV account changes the identifier and expires previous sync anchors.
    let storeIdentity: String

    /// Location of the database file, `nil` when the database lives in memory.
    let databaseURL: URL?

    /// Downloads the system has not yet reported as materialized. Managers opened by the extension share its registry across account setup.
    let pendingMaterializations: PendingMaterializationRegistry

    init(account: Account, continuingFrom previousManager: FilesDatabaseManager, storeIdentity: String) {
        accountSnapshot = OSAllocatedUnfairLock(initialState: account)
        self.storeIdentity = storeIdentity
        writer = previousManager.writer
        databaseURL = previousManager.databaseURL
        pendingMaterializations = previousManager.pendingMaterializations
        logger = FileProviderLogger(category: "FilesDatabaseManager", log: previousManager.logger.log)
    }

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
    public convenience init(
        account: Account,
        databaseDirectory: URL? = nil,
        fileProviderDomainIdentifier: NSFileProviderDomainIdentifier,
        log: any FileProviderLogging,
        defaults: UserDefaults = .standard
    ) throws {
        try self.init(
            account: account,
            databaseDirectory: databaseDirectory,
            fileProviderDomainIdentifier: fileProviderDomainIdentifier,
            log: log,
            pendingMaterializations: PendingMaterializationRegistry(),
            defaults: defaults
        )
    }

    init(
        account: Account,
        databaseDirectory customDatabaseDirectory: URL?,
        fileProviderDomainIdentifier: NSFileProviderDomainIdentifier,
        log: any FileProviderLogging,
        pendingMaterializations: PendingMaterializationRegistry,
        defaults: UserDefaults = .standard
    ) throws {
        accountSnapshot = OSAllocatedUnfairLock(initialState: account)
        self.pendingMaterializations = pendingMaterializations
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

        let previousAccount = domainDefaults.configuredDAVAccountIdentity
        let importOutcome = RealmStoreImporter.importIfNeeded(
            realmURL: realmLocation,
            sqliteURL: databaseLocation,
            account: account,
            previouslyConfiguredAccount: previousAccount,
            logger: logger
        )
        if importOutcome == .failed {
            // The next start retries the import; until then nothing may be written which that import would replace.
            throw OpenError.importFailed(realmLocation)
        }

        (writer, storeIdentity) = try Self.openDatabase(
            at: databaseLocation,
            label: fileProviderDomainIdentifier.rawValue,
            account: account,
            previouslyConfiguredAccount: previousAccount,
            logger: logger
        )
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
    private static func openDatabase(
        at url: URL,
        label: String,
        account: Account,
        previouslyConfiguredAccount: DAVAccountIdentity?,
        logger: FileProviderLogger
    ) throws -> (writer: any DatabaseWriter, storeIdentity: String) {
        do {
            return try openPool(at: url, label: label, account: account, previouslyConfiguredAccount: previouslyConfiguredAccount)
        } catch {
            guard isCorruptionError(error) else {
                logger.fault("Could not open the metadata database.", [.url: url.path, .error: error])
                throw OpenError.openFailed(url, underlying: error)
            }

            logger.fault("The metadata database is corrupt. Setting the file aside and starting with an empty one.", [.url: url.path, .error: error])
        }

        setAsideUnreadableDatabase(at: url, logger: logger)

        do {
            return try openPool(at: url, label: label, account: account, previouslyConfiguredAccount: previouslyConfiguredAccount)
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

    private static func openPool(
        at url: URL,
        label: String,
        account: Account,
        previouslyConfiguredAccount: DAVAccountIdentity?
    ) throws -> (writer: any DatabaseWriter, storeIdentity: String) {
        let pool = try DatabasePool(path: url.path, configuration: configuration(label: label))
        try DatabaseSchema.migrator.migrate(pool)
        let storeIdentity = try pool.write { db in
            try db.execute(sql: "PRAGMA user_version = \(StoreVersion.current)")
            return try StoreIdentityRecord.updateDatabaseForCurrentDAVAccount(
                account,
                previouslyConfiguredAccount: previouslyConfiguredAccount,
                in: db
            )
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

    var wasInvalidatedByDAVAccountChange: Bool {
        syncOperations.isInvalidated
    }

    func refreshCredentialsIfSameDAVAccount(_ incoming: Account) -> Bool {
        accountSnapshot.withLock { current in
            guard current.davAccountIdentity.matchesByteForByte(incoming.davAccountIdentity) else { return false }
            current = incoming
            return true
        }
    }

    func invalidateForDAVAccountChange() {
        syncOperations.invalidate()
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
        let operation = SyncOperations.Operation.current
        return try writer.writeWithoutTransaction { db in
            try writeTransaction(in: db, durability: durability, operation: operation, body)
        }
    }

    /// Run a write in one transaction. Cancellation can interrupt the wait for the writer.
    func write<T: Sendable>(
        durability: WriteDurability,
        _ body: @Sendable (Database) throws -> T
    ) async throws -> T {
        let operation = SyncOperations.Operation.current
        return try await writer.writeWithoutTransaction { db in
            try self.writeTransaction(in: db, durability: durability, operation: operation, body)
        }
    }

    private func writeTransaction<T>(
        in db: Database,
        durability: WriteDurability,
        operation: SyncOperations.Operation?,
        _ body: (Database) throws -> T
    ) throws -> T {
        try db.execute(sql: durability.pragma)

        var result: T?
        try db.inTransaction {
            // An account change updates the database identifier and the cached items together.
            // A DAV response queued by the previous manager must not overwrite those rows.
            guard !wasInvalidatedByDAVAccountChange,
                  operation?.isStopped != true,
                  try StoreIdentityRecord.fetchOne(db)?.identity == storeIdentity
            else {
                throw NSFileProviderError(.cannotSynchronize)
            }
            result = try body(db)
            guard !wasInvalidatedByDAVAccountChange, operation?.isStopped != true else {
                throw NSFileProviderError(.cannotSynchronize)
            }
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
        let operation = SyncOperations.Operation.current
        return await withCheckedContinuation { continuation in
            blockingCallQueue.async {
                let result = SyncOperations.Operation.$current.withValue(operation) { work(self) }
                continuation.resume(returning: result)
            }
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
                let matchesFileID = ItemMetadataRecord
                    .filter(chunk.contains(ItemMetadataRecord.Columns.fileId))
                    .filter(matchesDomainDAVAccountIncludingLegacyURLs)
                if try !matchesFileID.isEmpty(db) {
                    return true
                }
            }

            return false
        } ?? false
    }

    /// Look up item metadata by its full remote URL in this domain's database.
    public func itemMetadata(locatedAtRemoteUrl rawRemoteURL: String) -> SendableItemMetadata? {
        read("Could not look up item metadata by remote URL.", [.account: account.ncKitAccount, .url: rawRemoteURL]) { db in
            try self.itemMetadata(locatedAtRemoteUrl: rawRemoteURL, in: db)?.metadata
        } ?? nil
    }

    /// Look up the WebDAV Files root for Finder's `.rootContainer` identifier.
    public func rootItemMetadata() -> SendableItemMetadata? {
        read("Could not look up the root item metadata.", [.account: account.ncKitAccount]) { db in
            try fetchFilesRootRecord(in: db)?.metadata
        } ?? nil
    }

    var filesRootRequest: QueryInterfaceRequest<ItemMetadataRecord> {
        ItemMetadataRecord
            .filter(
                ItemMetadataRecord.Columns.directory
                    && matchesParentURLAndFileName(
                        parentURL: account.davFilesUrl,
                        fileName: SendableItemMetadata.filesRootPlaceholderName
                    )
            )
            .order(ItemMetadataRecord.Columns.deleted, ItemMetadataRecord.Columns.ocId)
    }

    private func fetchFilesRootRecord(matching predicate: SQLExpression? = nil, in db: Database) throws -> ItemMetadataRecord? {
        let request = predicate.map { filesRootRequest.filter($0) } ?? filesRootRequest
        return try request.fetchRecord(db, logger: logger)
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
                        && matchesParentDirectoryURL(serverUrl, includingDescendants: true)
                )
                .fetchRecords(db, logger: logger)
                .map(\.metadata)
        } ?? []
    }

    // MARK: - Lookup workers

    var matchesDomainDAVAccount: SQLExpression {
        ItemMetadataRecord.Columns.account == account.ncKitAccount
            && ItemMetadataRecord.Columns.urlBase == account.serverUrl
            && ItemMetadataRecord.Columns.userId == account.id
    }

    var matchesDomainDAVAccountIncludingLegacyURLs: SQLExpression {
        matchesDomainDAVAccount || matchesDomainAccountWithLegacyParentURL
    }

    private var matchesDomainAccountWithLegacyParentURL: SQLExpression {
        let columns = ItemMetadataRecord.Columns.self
        let missingAccountKeyWithMatchingLogin = columns.account == ""
            && (columns.user == "" || columns.user == account.username)
        // The account key contains the login and server URL. A backend user ID can change without changing the key.
        return !ItemMetadataRecord.hasStoredDAVRelativeParent
            && (columns.account == account.ncKitAccount || missingAccountKeyWithMatchingLogin)
            && (columns.urlBase == "" || columns.urlBase == account.serverUrl)
            && (columns.userId == "" || columns.userId == account.id)
    }

    func matchesParentURLAndFileName(parentURL: String, fileName: String) -> SQLExpression {
        matchStoredParentLocation(for: parentURL) {
            ItemMetadataRecord.matchesStoredParentLocationAndFileName(parentLocation: $0, fileName: fileName)
        }
    }

    func matchesParentDirectoryURL(_ directoryURL: String, includingDescendants: Bool) -> SQLExpression {
        matchStoredParentLocation(for: directoryURL) {
            ItemMetadataRecord.matchesStoredParentLocation($0, includingDescendants: includingDescendants)
        }
    }

    /// Match a parent such as `files:/Team` using the domain's account fields.
    /// Use the full URL for legacy rows whose parent could not be converted to a Files or Trash path.
    func matchStoredParentLocation(
        for parentURL: String,
        matching predicate: (String) -> SQLExpression
    ) -> SQLExpression {
        guard let relativeParentPath = account.davRelativePath(forURL: parentURL) else {
            return predicate(parentURL) && matchesDomainAccountWithLegacyParentURL
        }
        return predicate(relativeParentPath) && matchesDomainDAVAccount
    }

    func itemMetadata(ocId: String, in db: Database) throws -> ItemMetadataRecord? {
        try ItemMetadataRecord
            .filter(key: ocId)
            .filter(matchesDomainDAVAccountIncludingLegacyURLs)
            .fetchRecord(db, logger: logger)
    }

    func itemMetadatas(ocIds: [String], in db: Database) throws -> [String: ItemMetadataRecord] {
        var recordsByOcId: [String: ItemMetadataRecord] = [:]

        for chunk in ocIds.chunked(into: Self.inClauseChunkSize) {
            let records = ItemMetadataRecord
                .filter(chunk.contains(ItemMetadataRecord.Columns.ocId))
                .filter(matchesDomainDAVAccountIncludingLegacyURLs)
            for record in try records.fetchRecords(db, logger: logger) {
                recordsByOcId[record.ocId] = record
            }
        }

        return recordsByOcId
    }

    /// The row at a logical address derived from a full remote URL. A live row wins over a deleted one at the same address.
    func itemMetadata(
        locatedAtRemoteUrl rawRemoteURL: String,
        matching predicate: SQLExpression? = nil,
        in db: Database
    ) throws -> ItemMetadataRecord? {
        if let relativePath = account.davRelativePath(forURL: rawRemoteURL),
           Account.isStoredFilesRootLocation(relativePath) {
            return try fetchFilesRootRecord(matching: predicate, in: db)
        }

        // DAV responses contain decoded path components, so "#" and "?" can be part of a name.
        // Split the original URL to preserve the hostname as written and keep those characters in the path.
        guard let schemeSeparator = rawRemoteURL.range(of: "://"),
              let pathStart = rawRemoteURL[schemeSeparator.upperBound...].firstIndex(of: "/"),
              URLComponents(string: String(rawRemoteURL[..<pathStart]))?.host?.isEmpty == false
        else {
            return nil
        }

        let pathComponents = rawRemoteURL[pathStart...].split(separator: "/")
        guard let fileNameComponent = pathComponents.last else { return nil }

        let fileName = String(fileNameComponent)
        let parentEnd = pathComponents.dropLast().last?.endIndex ?? rawRemoteURL.index(after: pathStart)
        let rawParentURL = String(rawRemoteURL[..<parentEnd])

        let request = ItemMetadataRecord
            .filter(matchesParentURLAndFileName(parentURL: rawParentURL, fileName: fileName))
            .order(ItemMetadataRecord.Columns.deleted, ItemMetadataRecord.Columns.ocId)
        let matchingRequest = predicate.map { request.filter($0) } ?? request
        return try matchingRequest.fetchRecord(db, logger: logger)
    }

    func parentDirectoryMetadataForItem(_ itemMetadata: any ItemMetadata, in db: Database) throws -> ItemMetadataRecord? {
        guard !itemMetadata.isFilesRoot else { return nil }

        let parent = try self.itemMetadata(locatedAtRemoteUrl: itemMetadata.serverUrl, in: db)
        // Finder stores the root's pin on the synthetic root row.
        if parent?.isFilesRootWithServerID == true,
           let syntheticRoot = try self.itemMetadata(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue, in: db),
           syntheticRoot.account == account.ncKitAccount,
           syntheticRoot.directory,
           !syntheticRoot.deleted
        {
            return syntheticRoot
        }

        return parent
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
    /// Falls back to the synthetic root's pin when the parent row is missing.
    ///
    func inheritedKeepDownloaded(for metadata: SendableItemMetadata) -> Bool {
        read("Could not look up the inherited keep-downloaded flag.", [.item: metadata.ocId]) { db in
            try inheritedKeepDownloaded(for: metadata, in: db)
        } ?? false
    }

    func inheritedKeepDownloaded(for metadata: SendableItemMetadata, in db: Database) throws -> Bool {
        guard !metadata.isFilesRoot else { return false }

        if let parent = try parentDirectoryMetadataForItem(metadata, in: db) {
            return parent.keepDownloaded
        }

        if let root = try itemMetadata(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue, in: db) {
            return root.keepDownloaded
        }

        return false
    }

    // MARK: - Writing

    /// Commit the accepted content version and transfer state for the attempt that sent the edit.
    func recordSuccessfulUpload(
        _ attempted: SendableItemMetadata,
        uploadedOcId: String?,
        verifiedRemotePath: String? = nil,
        etag: String,
        modificationDate: Date,
        size: Int64
    ) throws -> SendableItemMetadata {
        try write(durability: .full) { db in
            guard let attemptID = attempted.session,
                  !attemptID.isEmpty,
                  var current = try itemMetadata(ocId: attempted.ocId, in: db),
                  !current.deleted,
                  current.isUpload || current.awaitsUploadVerification,
                  current.session == attemptID,
                  current.account == attempted.account
            else { throw NSFileProviderError(.cannotSynchronize) }
            if current.isPendingConflictCopy {
                guard let uploadedOcId, !uploadedOcId.isEmpty, uploadedOcId != current.ocId, !etag.isEmpty else {
                    throw CocoaError(.fileWriteUnknown)
                }
            } else if let uploadedOcId, uploadedOcId != current.ocId {
                throw UploadReconciliationError.awaitingListing
            }
            if let verifiedRemotePath {
                guard account.hasSameDAVPath(current.remotePath(), verifiedRemotePath) else { throw NSFileProviderError(.cannotSynchronize) }
            } else if !current.hasSameLocation(as: attempted), uploadedOcId != current.ocId {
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
                if let existing = try itemMetadata(ocId: uploadedOcId, in: db),
                   !existing.deleted,
                   !existing.hasSameLocation(as: current)
                {
                    throw CocoaError(.fileWriteUnknown)
                }
                var recovered = current
                recovered.ocId = uploadedOcId
                recovered.fileId = ""
                recovered.chunkUploadId = nil
                finishUpload(&recovered)
                try current.updateChanges(db) {
                    $0.deleted = true
                    $0.session = nil
                    $0.syncTime = recovered.syncTime
                }
                try insertItemMetadata(recovered.metadata, in: db)
                return recovered.metadata
            }
            try current.updateChanges(db, modify: finishUpload)
            return current.metadata
        }
    }

    /// A server response must not overwrite a pending edit from outside this DAV account.
    private func rejectServerMetadataThatWouldOverwritePendingUpload(
        _ metadata: SendableItemMetadata,
        in db: Database
    ) throws {
        guard metadata.uploaded, !metadata.deleted, !metadata.hasPendingUpload else { return }
        let pendingUpload = ItemMetadataRecord
            .filter(key: metadata.ocId)
            .filter(ItemMetadataRecord.hasPendingUpload)
            .filter(!matchesDomainDAVAccountIncludingLegacyURLs)
        guard try pendingUpload.isEmpty(db) else { throw NKError.invalidData }
    }

    /// Persist `metadata`, evicting any other live row at its logical address first.
    func insertItemMetadata(_ metadata: SendableItemMetadata, in db: Database) throws {
        try rejectServerMetadataThatWouldOverwritePendingUpload(metadata, in: db)
        try evictLogicalDuplicates(of: metadata, in: db)
        try ItemMetadataRecord(metadata, domainAccount: self.account).upsertRow(db)
        logger.debug("Added item metadata.", [.item: metadata.ocId, .name: metadata.fileName, .url: metadata.serverUrl])
    }

    private func isStaleConflictListing(for existing: ItemMetadataRecord, readStartedAt: Date?) -> Bool {
        guard let readStartedAt, readStartedAt < existing.syncTime else { return false }
        return existing.uploadRecovery?.conflictNeedsRefresh != nil
    }

    /// A different server item cannot take a name still held by a pending local upload.
    private func pendingUploadOccupyingLocation(
        of metadata: SendableItemMetadata,
        in db: Database
    ) throws -> ItemMetadataRecord? {
        let columns = ItemMetadataRecord.Columns.self
        return try ItemMetadataRecord
            .filter(
                matchesParentURLAndFileName(parentURL: metadata.serverUrl, fileName: metadata.fileName)
                    && columns.account == metadata.account
                    && columns.ocId != metadata.ocId
                    && ItemMetadataRecord.hasPendingUpload
            )
            .fetchRecord(db, logger: logger)
    }

    private func processItemMetadatasToDelete(
        existingMetadatas: [ItemMetadataRecord],
        updatedMetadatas: [SendableItemMetadata],
        readStartedAt: Date?,
        storedListingItemIds: inout Set<String>
    ) -> [ItemMetadataRecord] {
        let updatedOcIds = Set(updatedMetadatas.map(\.ocId))
        var deletedMetadatas: [ItemMetadataRecord] = []

        for existingMetadata in existingMetadatas where !updatedOcIds.contains(existingMetadata.ocId) {
            if isStaleConflictListing(for: existingMetadata, readStartedAt: readStartedAt) {
                storedListingItemIds.insert(existingMetadata.ocId)
                continue
            }
            // A conflict can be refreshed at another path without discarding the local edit.
            guard !existingMetadata.hasPendingUpload,
                  existingMetadata.uploadRecovery?.conflictNeedsRefresh != true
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
        readStartedAt: Date? = nil,
        in db: Database
    ) throws -> SendableItemMetadata? {
        if let readStartedAt, existing.syncTime > readStartedAt {
            return nil
        }

        guard existing.hasPendingUpload,
              existing.account == incoming.account,
              !existing.directory,
              !incoming.directory,
              !hasSameListingLocation(existing, incoming)
        else { return nil }

        let isAbandonedVerification = existing.status == Status.uploading.rawValue
            && existing.awaitsUploadVerification
            && !hasActiveItemModification(ocId: existing.ocId)
        guard existing.status == Status.uploadError.rawValue || isAbandonedVerification else { return nil }

        var relocated = existing
        relocated.status = Status.uploadError.rawValue
        if let recovery = existing.uploadRecovery {
            let legacyLocation: UploadRecovery.Location?
            if case .legacyVerification = recovery {
                // Older sessions can learn their accepted destination before a listing replaces it.
                let parentIdentifier: NSFileProviderItemIdentifier? = if account.hasSameDAVPath(existing.serverUrl, account.davFilesUrl) {
                    .rootContainer
                } else {
                    try parentDirectoryMetadataForItem(existing, in: db).map { .init($0.ocId) }
                }
                legacyLocation = parentIdentifier.map { parentIdentifier in
                    UploadRecovery.Location(
                        filename: existing.fileName,
                        parentIdentifier: parentIdentifier.rawValue,
                        changesFilename: true,
                        changesParent: true
                    )
                }
            } else {
                legacyLocation = nil
            }
            if let session = recovery.sessionAfterRelocation(legacyLocation: legacyLocation) {
                relocated.session = session
            }
        }
        relocated.updateLocation(parentURL: incoming.serverUrl, fileName: incoming.fileName, domainAccount: account)
        relocated.fileNameView = incoming.fileNameView
        relocated.name = incoming.name
        relocated.lockToken = nil
        relocated.syncTime = Date()
        return relocated.metadata
    }

    private func reconcileRejectedUpload(
        _ existing: ItemMetadataRecord,
        to incoming: SendableItemMetadata,
        keepExistingDownloadState: Bool,
        readStartedAt: Date?,
        in db: Database
    ) throws -> SendableItemMetadata? {
        guard existing.status == Status.uploadAwaitingReconciliation.rawValue
            || (existing.isPendingConflictCopy && !existing.isUpload),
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
        if let relocated = try relocatedFailedUpload(failed, to: incoming, readStartedAt: readStartedAt, in: db) {
            return relocated
        }
        if existing.isPendingConflictCopy || failed.awaitsUploadVerification {
            failed.syncTime = Date()
            return failed.metadata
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

    private func canRefreshFromListing(_ item: ItemMetadataRecord, readStartedAt: Date?) -> Bool {
        if item.isDownload {
            // A dated server read can invalidate an active fetch.
            return readStartedAt.map { item.syncTime <= $0 } == true
        }
        return item.status == Status.normal.rawValue || (item.status == Status.uploadError.rawValue && item.uploaded)
    }

    private func processItemMetadatasToUpdate(
        existingMetadatas: [ItemMetadataRecord],
        updatedMetadatas: ArraySlice<SendableItemMetadata>,
        keepExistingDownloadState: Bool,
        presentStoredRecoveryMetadata: Bool,
        readStartedAt: Date?,
        storedListingItemIds: inout Set<String>,
        movingOcIds: Set<String>,
        in db: Database
    ) throws -> (newMetadatas: [SendableItemMetadata], updatedMetadatas: [SendableItemMetadata], directoriesNeedingRename: [SendableItemMetadata]) {
        var returningNewMetadatas: [SendableItemMetadata] = []
        var returningUpdatedMetadatas: [SendableItemMetadata] = []
        var directoriesNeedingRename: [SendableItemMetadata] = []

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

        // A server-side identifier can rotate without changing the address. Reuse local state only
        // when there is one previous occupant and it is not moving or holding a pending edit.
        let priorByName = Dictionary(
            grouping: existingMetadatas.filter { !$0.deleted && !$0.isLockFileOfLocalOrigin },
            by: \.fileName
        )

        // Rows of listed items stored outside the listed folder, fetched in one pass instead of once per item.
        let storedElsewhereByOcId = try itemMetadatas(ocIds: updatedMetadatas.map(\.ocId).filter { existingByOcId[$0] == nil }, in: db)

        for var updatedMetadata in updatedMetadatas {
            let listedHere = existingByOcId[updatedMetadata.ocId]
            let stored = listedHere ?? storedElsewhereByOcId[updatedMetadata.ocId]
            let hasPlannedMove = movingOcIds.contains(updatedMetadata.ocId)
            if presentStoredRecoveryMetadata, let stored, stored.uploadRecovery != nil {
                storedListingItemIds.insert(stored.ocId)
            }
            if let stored, isStaleConflictListing(for: stored, readStartedAt: readStartedAt) {
                storedListingItemIds.insert(stored.ocId)
                continue
            }
            if let stored, stored.hasPendingUpload {
                if hasPlannedMove || hasSameListingLocation(stored, updatedMetadata) {
                    let refreshed = try reconcileRejectedUpload(
                        stored,
                        to: updatedMetadata,
                        keepExistingDownloadState: keepExistingDownloadState,
                        readStartedAt: readStartedAt,
                        in: db
                    ) ?? relocatedFailedUpload(stored, to: updatedMetadata, readStartedAt: readStartedAt, in: db)
                    if let refreshed {
                        returningUpdatedMetadatas.append(refreshed)
                    }
                }
                continue
            }

            if let existingMetadata = stored,
               listedHere != nil || !hasSameListingLocation(existingMetadata, updatedMetadata)
            {
                let pathChanged = !hasSameListingLocation(existingMetadata, updatedMetadata)
                // Placing a folder can park its children after the listing plan was built.
                let returnsFromHoldingPath = listedHere == nil && pathChanged && existingMetadata.isAtHoldingPath
                let needsConflictRefresh = existingMetadata.uploadRecovery?.conflictNeedsRefresh == true
                let remoteStateChanged = !existingMetadata.isInSameDatabaseStoreableRemoteState(updatedMetadata)
                if returnsFromHoldingPath || (canRefreshFromListing(existingMetadata, readStartedAt: readStartedAt) && (needsConflictRefresh || pathChanged || remoteStateChanged)) {
                    if updatedMetadata.directory, pathChanged {
                        directoriesNeedingRename.append(updatedMetadata)
                    }

                    updatedMetadata = existingMetadata.mergingRemoteMetadata(
                        updatedMetadata,
                        preserveVisitedDirectory: true,
                        preserveDownloadState: keepExistingDownloadState,
                        lock: pathChanged ? .clear : .preserveLocal
                    )
                    if existingMetadata.isDownload {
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
                if stored == nil,
                   let prior = localStateSourceForIdentifierRotation(
                       priorByName[updatedMetadata.fileName] ?? [],
                       incoming: updatedMetadata,
                       movingOcIds: movingOcIds
                   )
                {
                    updatedMetadata = prior.mergingRemoteMetadata(
                        updatedMetadata,
                        preserveVisitedDirectory: true,
                        preserveDownloadState: keepExistingDownloadState,
                        lock: .preserveLocal
                    )
                    returningNewMetadatas.append(updatedMetadata)
                    continue
                }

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

        return (returningNewMetadatas, returningUpdatedMetadatas, directoriesNeedingRename)
    }

    private func localStateSourceForIdentifierRotation(
        _ candidates: [ItemMetadataRecord],
        incoming: SendableItemMetadata,
        movingOcIds: Set<String>
    ) -> ItemMetadataRecord? {
        guard candidates.count == 1,
              let prior = candidates.first,
              !prior.hasPendingUpload,
              !movingOcIds.contains(prior.ocId),
              prior.directory == incoming.directory,
              hasSameListingLocation(prior, incoming)
        else { return nil }

        return prior
    }

    /// ONLY HANDLES UPDATES FOR IMMEDIATE CHILDREN
    /// (in case of directory renames/moves, the changes are recursed down)
    ///
    /// Everything, including the renames of moved directories, happens in one transaction. The rows are server-derived, so the write is relaxed.
    public func depth1ReadUpdateItemMetadatas(
        account: String,
        serverUrl: String,
        updatedMetadatas: [SendableItemMetadata],
        keepExistingDownloadState: Bool,
        preserveDeletedTarget: Bool = false,
        readStartedAt: Date? = nil
    ) -> ChangeSet? {
        do {
            return try saveDepth1Listing(
                account: account,
                serverUrl: serverUrl,
                updatedMetadatas: updatedMetadatas,
                keepExistingDownloadState: keepExistingDownloadState,
                preserveDeletedTarget: preserveDeletedTarget,
                readStartedAt: readStartedAt
            ).changes
        } catch {
            logger.error("Could not update any item metadatas.", [.account: account, .url: serverUrl, .error: error])
            return nil
        }
    }

    func saveDepth1Listing(
        account: String,
        serverUrl: String,
        updatedMetadatas: [SendableItemMetadata],
        keepExistingDownloadState: Bool,
        preserveDeletedTarget: Bool,
        persistDeletions: Bool = true,
        readStartedAt: Date?,
        isCancelled: @Sendable @escaping () -> Bool = { false },
        batch: (db: Database, plan: ListingMergePlan)? = nil
    ) throws -> (metadatas: [SendableItemMetadata], changes: ChangeSet) {
        let merge = { [self] (db: Database) throws -> (metadatas: [SendableItemMetadata], changes: ChangeSet) in
            guard !isCancelled() else { throw CancellationError() }
            // Folder fetches preserve deleted package members and publish the listed metadata after downloading.
            let fetchingDirectoryContents = preserveDeletedTarget && persistDeletions
            let plan = try batch?.plan ?? planListingMerges(
                [(serverUrl, updatedMetadatas, readStartedAt)],
                account: account,
                deferDownloadRetries: fetchingDirectoryContents,
                in: db
            )
            guard batch != nil || plan.blocked.isEmpty else { throw NKError.staleRemoteRead }
            let observedOcIds = batch?.plan.observedOcIds ?? []
            let movingOcIds = plan.movingOcIds
            let rejectUnconfirmedEvictions = batch == nil && plan.hasPendingUploads

            let readTargetMetadata = updatedMetadatas.first
            let childrenToMerge = updatedMetadatas.dropFirst(readTargetMetadata?.directory == true ? 1 : 0)
            // Capture the previous target at this location before directory placement can park it.
            let priorTarget = try readTargetMetadata.flatMap { target -> ItemMetadataRecord? in
                guard try itemMetadata(ocId: target.ocId, in: db) == nil else { return nil }
                let candidates = try ItemMetadataRecord
                    .filter(
                        matchesParentURLAndFileName(parentURL: target.serverUrl, fileName: target.fileName)
                            && ItemMetadataRecord.Columns.account == target.account
                            && ItemMetadataRecord.Columns.deleted == false
                            && ItemMetadataRecord.Columns.isLockFileOfLocalOrigin == false
                    )
                    .limit(2)
                    .fetchRecords(db, logger: logger)
                return localStateSourceForIdentifierRotation(candidates, incoming: target, movingOcIds: movingOcIds)
            }
            let placesReadTarget = try readTargetMetadata.map { target in
                try target.directory && (!preserveDeletedTarget || itemMetadata(ocId: target.ocId, in: db)?.deleted != true)
            } ?? false

            // Keep a displaced folder's children separate before comparing the listed folder's children.
            if placesReadTarget, let readTargetMetadata {
                try parkDirectories(
                    at: readTargetMetadata.serverUrl,
                    fileName: readTargetMetadata.fileName,
                    otherThan: readTargetMetadata.ocId,
                    in: db
                )
            }

            let existingMetadatas = try existingListingChildren(
                account: account,
                serverUrl: serverUrl,
                in: db
            )
            var storedListingItemIds = Set<String>()
            let missingMetadata = processItemMetadatasToDelete(
                existingMetadatas: existingMetadatas,
                updatedMetadatas: updatedMetadatas,
                readStartedAt: readStartedAt,
                storedListingItemIds: &storedListingItemIds
            ).filter { metadata in
                let wasKnownBeforeRead = readStartedAt.map { metadata.syncTime <= $0 } ?? true
                return !observedOcIds.contains(metadata.ocId) && (persistDeletions || wasKnownBeforeRead)
            }
            if rejectUnconfirmedEvictions {
                let directoryPaths = Set(childrenToMerge.filter(\.directory).map { $0.remotePath() })
                if missingMetadata.contains(where: { missing in
                    !missing.deleted
                        && !missing.isLockFileOfLocalOrigin
                        && !(missing.directory && directoryPaths.contains(missing.remotePath()))
                }) {
                    throw NKError.staleRemoteRead
                }
            }
            let metadatasToDelete = missingMetadata.map {
                var metadata = $0.metadata
                metadata.deleted = true
                return metadata
            }

            let metadatasToChange = try processItemMetadatasToUpdate(
                existingMetadatas: existingMetadatas,
                updatedMetadatas: childrenToMerge,
                keepExistingDownloadState: keepExistingDownloadState,
                presentStoredRecoveryMetadata: !fetchingDirectoryContents,
                readStartedAt: readStartedAt,
                storedListingItemIds: &storedListingItemIds,
                movingOcIds: movingOcIds,
                in: db
            )

            // Recursive downloads publish the version from the listing that supplies their child paths.
            if fetchingDirectoryContents, !storedListingItemIds.isEmpty {
                throw NKError.staleRemoteRead
            }

            let conflictCopies = plan.conflictCopies[listingKey(serverUrl)] ?? []
            var metadatasToUpdate = metadatasToChange.updatedMetadatas + conflictCopies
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
            var reportedOcIds = Set(childrenToMerge.map(\.ocId) + metadatasToDelete.map(\.ocId))
            let storedDescendants = try itemMetadatas(ocIds: movedDescendants.map(\.ocId), in: db)
            metadatasToUpdate += movedDescendants.compactMap { moved in
                storedDescendants[moved.ocId].flatMap { stored in
                    !stored.deleted && stored.hasSameLocation(as: moved) && reportedOcIds.insert(moved.ocId).inserted ? stored.metadata : nil
                }
            }

            var visitToRecord: String?

            if var readTargetMetadata {
                if readTargetMetadata.directory {
                    readTargetMetadata.visitedDirectory = true
                }

                if let existing = try itemMetadata(ocId: readTargetMetadata.ocId, in: db) {
                    // A folder fetch publishes a deleted directory only after its downloads succeed.
                    let canUpdateTarget = !preserveDeletedTarget || !existing.deleted

                    // `visitedDirectory` is local-only, so it takes no part in the remote-state
                    // comparison and is recorded separately from `metadatasToUpdate`, which is also
                    // the change set handed to the framework.
                    if canUpdateTarget, readTargetMetadata.directory, !existing.visitedDirectory {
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
                    if let priorTarget {
                        readTargetMetadata = priorTarget.mergingRemoteMetadata(
                            readTargetMetadata,
                            preserveVisitedDirectory: false,
                            preserveDownloadState: keepExistingDownloadState,
                            lock: .preserveLocal
                        )
                    } else {
                        readTargetMetadata.keepDownloaded = try inheritedKeepDownloaded(for: readTargetMetadata, in: db)
                    }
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
                    preservingOcIds: movingOcIds,
                    rejectUnconfirmedEvictions: rejectUnconfirmedEvictions,
                    rejectInFlightEvictions: true
                )
            }

            // A working-set scan reconciles missing children after checking the other folders.
            if persistDeletions {
                for chunk in metadatasToDelete.map(\.ocId).chunked(into: Self.inClauseChunkSize) {
                    try ItemMetadataRecord
                        .filter(keys: chunk)
                        .updateAll(db, ItemMetadataRecord.Columns.deleted.set(to: true))
                }
            }

            for metadata in metadatasToUpdate + metadatasToCreate {
                try rejectServerMetadataThatWouldOverwritePendingUpload(metadata, in: db)
                try ItemMetadataRecord(metadata, domainAccount: self.account).upsertRow(db)
            }

            if let visitToRecord {
                try ItemMetadataRecord
                    .filter(key: visitToRecord)
                    .updateAll(db, ItemMetadataRecord.Columns.visitedDirectory.set(to: true))
            }

            // Use the stored locations so a deferred deletion keeps a parked folder at its holding name.
            let storedDeletions = try itemMetadatas(ocIds: metadatasToDelete.map(\.ocId), in: db)
            let deletions = metadatasToDelete.map { candidate in
                var metadata = storedDeletions[candidate.ocId]?.metadata ?? candidate
                metadata.deleted = true
                return metadata
            }
            let changes = ChangeSet(
                created: metadatasToCreate,
                updated: metadatasToUpdate,
                deleted: deletions
            )
            guard !isCancelled() else { throw CancellationError() }
            guard batch == nil else { return (updatedMetadatas, changes) }
            let savedItems = try fetchingDirectoryContents ? [:] : itemMetadatas(ocIds: updatedMetadatas.map(\.ocId) + Array(storedListingItemIds), in: db)
            let listingParent = listingKey(serverUrl)
            var storedChildren = savedItems.filter { id, row in
                storedListingItemIds.contains(id) && !row.deleted && listingKey(row.serverUrl) == listingParent
            }
            var listedMetadatas = updatedMetadatas.compactMap { listed -> SendableItemMetadata? in
                if storedListingItemIds.contains(listed.ocId) {
                    return storedChildren.removeValue(forKey: listed.ocId)?.metadata
                }
                guard let saved = savedItems[listed.ocId],
                      !saved.deleted,
                      hasSameListingLocation(saved, listed)
                else { return listed }
                return saved.metadata
            }
            listedMetadatas += storedChildren.values.map(\.metadata)
            var orderedListing = listedMetadatas
            if readTargetMetadata?.directory == true {
                let listedOcIds = Set(listedMetadatas.map(\.ocId))
                let localCopies = try ItemMetadataRecord
                    .filter(
                        ItemMetadataRecord.Columns.account == account
                            && matchesParentDirectoryURL(Self.trimListingUrl(serverUrl), includingDescendants: false)
                            && ItemMetadataRecord.Columns.status == Status.uploadConflictCopy.rawValue
                            && ItemMetadataRecord.Columns.deleted == false
                    )
                    .order(ItemMetadataRecord.Columns.fileName)
                    .fetchRecords(db, logger: logger)
                    .filter { !listedOcIds.contains($0.ocId) }
                    .map(\.metadata)
                // Keep the target first and report pending renames before the server children.
                orderedListing = Array(listedMetadatas.prefix(1)) + localCopies + listedMetadatas.dropFirst()
            }
            guard !isCancelled() else { throw CancellationError() }
            return (orderedListing, changes)
        }
        if let batch {
            return try merge(batch.db)
        }
        return try write(durability: .relaxed, merge)
    }

    private typealias Listing = (serverUrl: String, metadatas: [SendableItemMetadata], readStartedAt: Date?)
    typealias ListingMergePlan = (
        blocked: Set<Int>,
        observedOcIds: Set<String>,
        movingOcIds: Set<String>,
        predecessors: [String: Set<String>],
        hasPendingUploads: Bool,
        conflictCopies: [String: [SendableItemMetadata]]
    )

    func saveWorkingSetListings(
        _ listings: [(serverUrl: String, metadatas: [SendableItemMetadata], readStartedAt: Date)],
        isCancelled: @Sendable @escaping () -> Bool = { false }
    ) throws -> (changes: [ChangeSet], blockedPaths: Set<String>, predecessors: [String: Set<String>]) {
        guard !listings.isEmpty else { return ([], [], [:]) }
        return try write(durability: .relaxed) { db in
            guard !isCancelled() else { throw CancellationError() }
            let account = account.ncKitAccount
            let plan = try planListingMerges(
                listings.map { ($0.serverUrl, $0.metadatas, Optional($0.readStartedAt)) },
                account: account,
                requiresPendingSources: true,
                in: db
            )
            let changes = try listings.enumerated().map { index, listing in
                guard !plan.blocked.contains(index) else { return ChangeSet() }
                return try saveDepth1Listing(
                    account: account,
                    serverUrl: listing.serverUrl,
                    updatedMetadatas: listing.metadatas,
                    keepExistingDownloadState: true,
                    preserveDeletedTarget: false,
                    persistDeletions: false,
                    readStartedAt: listing.readStartedAt,
                    isCancelled: isCancelled,
                    batch: (db, plan)
                ).changes
            }
            guard !isCancelled() else { throw CancellationError() }
            return (changes, Set(plan.blocked.map { listings[$0].serverUrl }), plan.predecessors)
        }
    }

    /// Keep ownership across the MOVE and PUT in a combined edit, before any network side effects.
    func beginItemModification(ocId: String) -> Bool {
        Self.itemModifications.withLock { $0[storeIdentity, default: []].insert(ocId).inserted }
    }

    private func hasActiveItemModification(ocId: String) -> Bool {
        Self.itemModifications.withLock { $0[storeIdentity]?.contains(ocId) == true }
    }

    func endItemModification(ocId: String) {
        Self.itemModifications.withLock { modifications in
            modifications[storeIdentity]?.remove(ocId)
            if modifications[storeIdentity]?.isEmpty == true {
                modifications.removeValue(forKey: storeIdentity)
            }
        }
    }

    /// Find the listings that must merge together before touching the live rows.
    private func planListingMerges(
        _ listings: [Listing],
        account: String,
        requiresPendingSources: Bool = false,
        deferDownloadRetries: Bool = false,
        in db: Database
    ) throws -> ListingMergePlan {
        let columns = ItemMetadataRecord.Columns.self
        let protectedOwners = try ItemMetadataRecord
            .filter(
                matchesDomainDAVAccountIncludingLegacyURLs
                    && columns.status != Status.normal.rawValue
                    && columns.deleted == false
                    && columns.isLockFileOfLocalOrigin == false
            )
            .fetchRecords(db, logger: logger)
        let pendingUploads = protectedOwners.filter(\.hasPendingUpload)
        var ownersByPath = Dictionary(
            protectedOwners.map { (listingKey($0.remotePath()), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var listingsByPath: [String: Int] = [:]
        var observations: [String: (metadata: SendableItemMetadata, indexes: Set<Int>)] = [:]
        var observationsByPath: [String: String] = [:]
        var dependencies: [Int: Set<Int>] = [:]
        var blocked = Set<Int>()

        for (index, listing) in listings.enumerated() {
            if listing.metadatas.first?.directory == true {
                listingsByPath[listingKey(listing.serverUrl)] = index
            }
            for metadata in listing.metadatas {
                if let previous = observations[metadata.ocId], !hasSameListingLocation(previous.metadata, metadata) {
                    blocked.formUnion(previous.indexes)
                    blocked.insert(index)
                }
                if let other = observationsByPath[listingKey(metadata.remotePath())], other != metadata.ocId {
                    blocked.formUnion(observations[other]?.indexes ?? [])
                    blocked.insert(index)
                }
                observationsByPath[listingKey(metadata.remotePath())] = metadata.ocId
                observations[metadata.ocId, default: (metadata, [])].indexes.insert(index)
            }
        }

        func link(_ indexes: Set<Int>) {
            guard let first = indexes.first else { return }
            dependencies[first, default: []].formUnion(indexes)
            for index in indexes {
                dependencies[index, default: []].insert(first)
            }
        }

        var moves: [String: Set<Int>] = [:]
        for (ocId, observation) in observations {
            let incoming = observation.metadata
            guard incoming.account == account,
                  let existing = try itemMetadata(ocId: ocId, in: db),
                  existing.account == account,
                  !existing.deleted,
                  !hasSameListingLocation(existing, incoming)
            else { continue }
            ownersByPath[listingKey(existing.remotePath())] = existing
            let readStartedAt = observation.indexes.compactMap { listings[$0].readStartedAt }.min()
            if isStaleConflictListing(for: existing, readStartedAt: readStartedAt) {
                continue
            }
            var participants = observation.indexes
            let source = listingsByPath[listingKey(existing.serverUrl)]
            if let source {
                participants.insert(source)
            }
            link(participants)
            if existing.hasPendingUpload {
                let relocation = try reconcileRejectedUpload(
                    existing,
                    to: incoming,
                    keepExistingDownloadState: true,
                    readStartedAt: readStartedAt,
                    in: db
                ) ?? relocatedFailedUpload(existing, to: incoming, readStartedAt: readStartedAt, in: db)
                // Keep the pending row at its old address so an unsuccessful source read is retried.
                guard source != nil, relocation != nil else {
                    blocked.formUnion(participants)
                    continue
                }
            } else {
                if deferDownloadRetries,
                   existing.status == Status.downloadError.rawValue,
                   let source,
                   observation.indexes.contains(source),
                   let readStartedAt,
                   existing.syncTime <= readStartedAt
                {
                    // The fetch can follow a rename in this folder. The saved row owns its old address until download succeeds.
                    continue
                }
                guard canRefreshFromListing(existing, readStartedAt: readStartedAt),
                      readStartedAt.map({ existing.syncTime <= $0 }) != false
                else {
                    blocked.formUnion(participants)
                    continue
                }
            }
            moves[ocId] = participants
        }

        var conflictCopiesById: [String: SendableItemMetadata] = [:]
        if requiresPendingSources {
            // Keep the File Provider identifier on the pending edit while freeing the occupied name.
            var reservedNamesByPath: [String: Set<String>] = [:]
            for upload in pendingUploads {
                let parent = listingKey(upload.serverUrl)
                guard !upload.directory,
                      !upload.isUpload,
                      !upload.isTrashed,
                      observations[upload.ocId] == nil,
                      let replacement = observationsByPath[listingKey(upload.remotePath())],
                      let source = listingsByPath[parent],
                      observations[replacement]?.indexes.contains(source) == true,
                      let readStartedAt = listings[source].readStartedAt,
                      upload.syncTime <= readStartedAt
                else { continue }

                if reservedNamesByPath[parent] == nil {
                    let siblings = try ItemMetadataRecord
                        .filter(
                            columns.account == account
                                && matchesParentDirectoryURL(Self.trimListingUrl(listings[source].serverUrl), includingDescendants: false)
                                && columns.deleted == false
                        )
                        .select(columns.fileName, as: String.self)
                        .fetchSet(db)
                    let listedNames = listings[source].metadatas.dropFirst().map(\.fileName)
                    reservedNamesByPath[parent] = Set(siblings.union(listedNames).map(Self.conflictNameKey))
                }
                let name = Self.conflictCopyName(upload.fileName, reserving: reservedNamesByPath[parent, default: []])
                reservedNamesByPath[parent, default: []].insert(Self.conflictNameKey(name))
                var copy = upload
                copy.updateLocation(parentURL: upload.serverUrl, fileName: name, domainAccount: self.account)
                copy.fileNameView = name
                copy.name = name
                copy.lock = false
                copy.lockToken = nil
                copy.session = nil
                copy.status = Status.uploadConflictCopy.rawValue
                copy.syncTime = Date()
                conflictCopiesById[upload.ocId] = copy.metadata
                moves[upload.ocId] = [source]
            }
        }

        var predecessors: [String: Set<String>] = [:]
        for (ocId, observation) in observations {
            guard let owner = ownersByPath[listingKey(observation.metadata.remotePath())], owner.ocId != ocId else { continue }
            guard let ownerListings = moves[owner.ocId] else {
                // A directory can be parked together with all of its children.
                if !owner.directory || !observation.metadata.directory {
                    blocked.formUnion(observation.indexes)
                }
                continue
            }
            link(observation.indexes.union(ownerListings))
            predecessors[ocId, default: []].insert(owner.ocId)
        }

        // A failed pending source could have contained another file that moved there.
        if requiresPendingSources, pendingUploads.contains(where: {
            listingsByPath[listingKey($0.serverUrl)] == nil
        }) {
            func isUnconfirmedDisappearance(_ previous: ItemMetadataRecord) -> Bool {
                if previous.directory,
                   let replacement = observationsByPath[previous.remotePath()],
                   observations[replacement]?.metadata.directory == true
                {
                    return false
                }
                return !previous.deleted
                    && !previous.hasPendingUpload
                    && !previous.isLockFileOfLocalOrigin
                    && observations[previous.ocId] == nil
            }
            for (index, listing) in listings.enumerated() where !blocked.contains(index) {
                let children = try existingListingChildren(account: account, serverUrl: listing.serverUrl, in: db)
                let previousTarget = try itemMetadata(locatedAtRemoteUrl: listing.serverUrl, in: db)
                if children.contains(where: isUnconfirmedDisappearance)
                    || previousTarget.map(isUnconfirmedDisappearance) == true
                {
                    blocked.insert(index)
                }
            }
        }

        var queue = Array(blocked)
        while let index = queue.popLast() {
            for dependent in dependencies[index] ?? [] where blocked.insert(dependent).inserted {
                queue.append(dependent)
            }
        }
        let movingOcIds = Set(moves.compactMap { $0.value.isDisjoint(with: blocked) ? $0.key : nil })
        let conflictCopies = Dictionary(
            grouping: conflictCopiesById.values.filter { movingOcIds.contains($0.ocId) },
            by: { listingKey($0.serverUrl) }
        )
        return (blocked, Set(observations.keys), movingOcIds, predecessors, !pendingUploads.isEmpty, conflictCopies)
    }

    private static func conflictNameKey(_ name: String) -> String {
        name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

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

    private func listingKey(_ url: String) -> String {
        let trimmedURL = Self.trimListingUrl(url)
        return Account.davRelativePath(forURL: trimmedURL, accountBaseURL: account.serverUrl, backendUserID: account.id) ?? trimmedURL
    }

    private func hasSameListingLocation(_ first: any ItemMetadata, _ second: any ItemMetadata) -> Bool {
        first.account == second.account && listingKey(first.remotePath()) == listingKey(second.remotePath())
    }

    private func existingListingChildren(
        account: String,
        serverUrl: String,
        in db: Database
    ) throws -> [ItemMetadataRecord] {
        try ItemMetadataRecord
            .filter(
                !ItemMetadataRecord.isFilesRoot
                    && matchesParentDirectoryURL(Self.trimListingUrl(serverUrl), includingDescendants: false)
                    && ItemMetadataRecord.Columns.account == account
                    && ItemMetadataRecord.Columns.uploaded == true
            )
            .fetchRecords(db, logger: logger)
    }

    /// Update the transfer status. Starting an edited upload assigns a fresh attempt ID.
    public func setStatusForItemMetadata(
        _ metadata: SendableItemMetadata,
        status: Status,
        replacingVerifiedUpload: Bool = false,
        verifiedRemotePath: String? = nil
    ) -> SendableItemMetadata? {
        write("Could not update status for item metadata.", [.item: metadata.ocId, .eTag: metadata.etag, .name: metadata.fileName]) { db in
            guard var record = try itemMetadata(ocId: metadata.ocId, in: db), !record.deleted else {
                logger.debug("Cannot update the status of a missing item.", [.item: metadata.ocId])
                return nil
            }
            if status == .uploading {
                if record.awaitsUploadVerification {
                    guard replacingVerifiedUpload else { return record.metadata }
                    guard record.session == metadata.session else { return nil }
                    if let verifiedRemotePath, !account.hasSameDAVPath(record.remotePath(), verifiedRemotePath) {
                        return nil
                    }
                } else if replacingVerifiedUpload {
                    return nil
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
        }
    }

    enum UploadReconciliationError: Error {
        case awaitingListing
        case versionConflict
    }

    func beginContentUpload(
        ocId: String,
        destinationURL: String,
        baseVersion: Data,
        replacingVerificationSession: String? = nil
    ) throws -> SendableItemMetadata? {
        try write(durability: .full) { db in
            guard var item = try itemMetadata(ocId: ocId, in: db), !item.deleted else { return nil }
            try validateContentUpload(item, at: destinationURL, baseVersion: baseVersion)

            let session: String
            if let replacingVerificationSession {
                guard item.awaitsUploadVerification,
                      let recovery = item.uploadRecovery,
                      item.session == replacingVerificationSession
                else { return nil }
                session = recovery.makeSessionIdentifier()
            } else if item.awaitsUploadVerification {
                return item.metadata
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

    func checkMoveBeforeContentUpload(_ metadata: SendableItemMetadata, baseVersion: Data) throws {
        try writer.read { db in
            guard let item = try itemMetadata(ocId: metadata.ocId, in: db), !item.deleted else {
                throw NSFileProviderError(.cannotSynchronize)
            }
            try validateContentUpload(item, at: metadata.remotePath(), baseVersion: baseVersion)
        }
    }

    private func validateContentUpload(_ item: ItemMetadataRecord, at destinationURL: String, baseVersion: Data) throws {
        guard account.hasSameDAVPath(item.remotePath(), destinationURL), item.status != Status.uploadAwaitingReconciliation.rawValue else {
            throw UploadReconciliationError.awaitingListing
        }
        let conflictNeedsRefresh = item.uploadRecovery?.conflictNeedsRefresh
        if let conflictNeedsRefresh {
            guard !conflictNeedsRefresh,
                  baseVersion != NSFileProviderItemVersion.beforeFirstSyncComponent,
                  !item.etag.isEmpty
            else { throw UploadReconciliationError.versionConflict }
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
                  var record = try itemMetadata(ocId: attempted.ocId, in: db),
                  !record.deleted,
                  record.isUpload || record.awaitsUploadVerification,
                  record.session == attemptID
            else { return nil }
            if let verifiedRemotePath, !account.hasSameDAVPath(record.remotePath(), verifiedRemotePath) {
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

    func discardPendingConflictCopy(ocId: String) throws {
        try write(durability: .full) { db in
            guard var item = try itemMetadata(ocId: ocId, in: db),
                  item.isPendingConflictCopy,
                  !item.isUpload
            else { throw NSFileProviderError(.cannotSynchronize) }
            try item.updateChanges(db) {
                $0.deleted = true
                $0.syncTime = Date()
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
        let prepared = OSAllocatedUnfairLock<(metadata: SendableItemMetadata, changes: ChangeSet)?>(initialState: nil)
        do {
            return try await write(durability: .full) { db in
                guard !isCancelled() else { throw CancellationError() }

                if try self.pendingUploadOccupyingLocation(of: received, in: db) != nil {
                    throw NKError.staleRemoteRead
                }

                let metadata: SendableItemMetadata
                let changes: ChangeSet
                if let existing = try self.itemMetadata(ocId: received.ocId, in: db) {
                    let relocated = try self.relocatedFailedUpload(
                        existing,
                        to: received,
                        readStartedAt: readStartedAt,
                        in: db
                    )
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
                    prepared.withLock { $0 = (metadata, changes) }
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
            guard let prepared = prepared.withLock({ $0 }) else { throw error }
            // A single-item lookup can still return the reconciled result if caching fails.
            self.logger.error("Could not persist remote item metadata.", [.item: received.ocId, .error: error])
            return prepared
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

        if !account.hasSameDAVPath(itemMetadata.remotePath(), newServerUrl + "/" + newFileName),
           itemMetadata.awaitsUploadVerification,
           let session = itemMetadata.uploadRecovery?.sessionAfterRelocation()
        {
            itemMetadata.status = Status.uploadError.rawValue
            itemMetadata.session = session
        }
        itemMetadata.updateLocation(parentURL: newServerUrl, fileName: newFileName, domainAccount: account)
        itemMetadata.fileNameView = newFileName
        itemMetadata.lockToken = nil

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
                if account.hasSameDAVPath(metadata.remotePath(), newServerUrl + "/" + newFileName) {
                    return metadata
                }
                guard account.hasSameDAVPath(metadata.remotePath(), sourcePath) else {
                    throw NSFileProviderError(.cannotSynchronize)
                }

                if metadata.awaitsUploadVerification,
                   let session = metadata.uploadRecovery?.sessionAfterRelocation()
                {
                    metadata.status = Status.uploadError.rawValue
                    metadata.session = session
                }
                metadata.serverUrl = newServerUrl
                metadata.fileName = newFileName
                metadata.fileNameView = newFileName
                metadata.lockToken = nil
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
        let location = Account.davRelativePath(forURL: metadata.serverUrl, accountBaseURL: metadata.urlBase, backendUserID: metadata.userId) ?? metadata.serverUrl

        if Account.isStoredFilesRootLocation(location) {
            return .rootContainer
        } else if location == "trash:" || location == "trash:/" {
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
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void = { _ in },
        isCancelled: @Sendable @escaping () -> Bool = { Task.isCancelled }
    ) async -> NSFileProviderItemIdentifier? {
        guard !isCancelled() else { return nil }
        if let parentItemIdentifier = parentItemIdentifierFromMetadata(metadata) {
            return parentItemIdentifier
        }

        let readResult = await Enumerator.readServerUrl(
            metadata.serverUrl,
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

    /// Return metadata for this domain's materialized items.
    ///
    /// Returns an empty array when no items are materialized and `nil` when the database read fails.
    public func materialisedItemMetadatas() -> [SendableItemMetadata]? {
        read("Could not fetch the materialized item metadata.") { db in
            try ItemMetadataRecord
                .filter(matchesDomainDAVAccountIncludingLegacyURLs && ItemMetadataRecord.isMaterialised)
                .fetchRecords(db, logger: logger)
                .map(\.metadata)
        }
    }

    func workingSetScanMetadatas() -> [SendableItemMetadata]? {
        read("Could not fetch metadata for the working-set scan.") { db in
            try ItemMetadataRecord
                .filter(
                    matchesDomainDAVAccountIncludingLegacyURLs
                        && (ItemMetadataRecord.isMaterialised || ItemMetadataRecord.hasPendingUpload)
                )
                .fetchRecords(db, logger: logger)
                .map(\.metadata)
        }
    }

    func markWorkingSetDeletion(
        _ candidate: SendableItemMetadata,
        listedParentOcId: String? = nil
    ) throws -> SendableItemMetadata? {
        try write(durability: .full) { db in
            guard var current = try itemMetadata(ocId: candidate.ocId, in: db),
                  current.account == candidate.account,
                  current.status < Status.inUpload.rawValue,
                  current.deleted || current.syncTime <= candidate.syncTime
            else { return nil }

            var expected = candidate
            if let listedParentOcId,
               let parent = try directoryMetadata(ocId: listedParentOcId, in: db),
               !parent.deleted,
               parent.account == candidate.account
            {
                // A complete listing proves the name is absent from the same directory after a rename.
                expected.serverUrl = parent.remotePath()
            }
            guard current.hasSameLocation(as: expected) else { return nil }

            try current.updateChanges(db) {
                $0.deleted = true
                $0.syncTime = Date()
            }
            return current.metadata
        }
    }

    ///
    /// Look up the not yet synchronized changes and deletions in the materialized items since the last given synchronization time.
    ///
    /// - Parameters:
    ///     - date: All items with a synchronization time later than this are considered.
    ///
    /// - Returns: Locally changed items in the working set grouped by "updated" and "deleted", or `nil` when the database could not be read.
    ///
    public func pendingWorkingSetChanges(since date: Date) -> (updated: [SendableItemMetadata], deleted: [SendableItemMetadata])? {
        logger.debug("Gathering pending working set changes...")

        return read("Could not gather pending working set changes.") { db in
            let pendingChanges = try ItemMetadataRecord
                .filter(
                    matchesDomainDAVAccountIncludingLegacyURLs
                        && (ItemMetadataRecord.isMaterialised || ItemMetadataRecord.Columns.status == Status.uploadConflictCopy.rawValue)
                        && ItemMetadataRecord.syncedAfter(date)
                )
                .fetchRecords(db, logger: logger)
            var updatedItems = pendingChanges.filter { !$0.deleted }.map(\.metadata)
            var deletedItems = pendingChanges.filter(\.deleted).map(\.metadata)

            for item in updatedItems {
                logger.debug("Found updated item.", [.item: item.ocId, .name: item.fileName])
            }

            for item in deletedItems {
                logger.debug("Found deleted item.", [.item: item.ocId, .name: item.fileName])
            }

            var updatedItemIdentifiers = Set(updatedItems.map(\.ocId))
            var deletedItemIdentifiers = Set(deletedItems.map(\.ocId))

            // Look for changed children
            for serverUrl in updatedItems.filter(\.directory).map({ $0.remotePath() }) {
                let children = try ItemMetadataRecord
                    .filter(
                        matchesDomainDAVAccountIncludingLegacyURLs
                            && matchesParentDirectoryURL(serverUrl, includingDescendants: false)
                            && ItemMetadataRecord.syncedAfter(date)
                    )
                    .fetchRecords(db, logger: logger)

                for child in children {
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

            // Look for deleted children recursively
            for serverUrl in deletedItems.filter(\.directory).map({ $0.remotePath() }) {
                let children = try ItemMetadataRecord
                    .filter(
                        matchesDomainDAVAccountIncludingLegacyURLs
                            && matchesParentDirectoryURL(serverUrl, includingDescendants: true)
                            && ItemMetadataRecord.syncedAfter(date)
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
            var request = ItemMetadataRecord
                .filter(ItemMetadataRecord.Columns.directory == false)
                .filter(matchesDomainDAVAccountIncludingLegacyURLs)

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
