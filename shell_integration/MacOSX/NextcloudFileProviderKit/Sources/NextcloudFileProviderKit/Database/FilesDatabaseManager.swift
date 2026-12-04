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
        case metadataNotStored(SendableItemMetadata)
    }

    /// Commit the accepted content version and transfer state for the attempt that sent the edit.
    func recordSuccessfulUpload(
        _ attempted: SendableItemMetadata,
        remotePath: String? = nil,
        uploadedOcId: String?,
        verifiedRemotePath: String? = nil,
        publishedConflictCopy: SendableItemMetadata? = nil,
        publishedConflictCopyParent: NSFileProviderItemIdentifier? = nil,
        etag: String?,
        modificationDate: Date,
        size: Int64
    ) throws -> SendableItemMetadata {
        var preparedLocalVersion: SendableItemMetadata?
        do {
            return try write(durability: .full) { db in
                guard let attemptID = attempted.session,
                      !attemptID.isEmpty,
                      var current = try itemMetadata(ocId: attempted.ocId, in: db),
                      !current.deleted,
                      current.isUpload || current.awaitsUploadVerification,
                      current.session == attemptID,
                      current.account == attempted.account
                else { throw NSFileProviderError(.cannotSynchronize) }
                if current.isPendingConflictCopy {
                    guard let uploadedOcId,
                          !uploadedOcId.isEmpty,
                          uploadedOcId != current.ocId,
                          let etag,
                          !etag.isEmpty
                    else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    if let receipt = current.uploadRecovery?.conflictCopyReceipt, receipt.ocId != uploadedOcId {
                        throw CocoaError(.fileWriteUnknown)
                    }
                } else if let uploadedOcId, !uploadedOcId.isEmpty, uploadedOcId != current.ocId {
                    throw UploadReconciliationError.awaitingListing
                }
                if let publishedConflictCopy {
                    guard current.isPendingConflictCopy,
                          current.uploadRecovery?.conflictCopyReceipt?.ocId == publishedConflictCopy.ocId,
                          current.remotePath().utf8.elementsEqual(attempted.remotePath().utf8),
                          let publishedConflictCopyParent,
                          let verifiedRemotePath,
                          let etag,
                          let existing = try itemMetadata(ocId: publishedConflictCopy.ocId, in: db),
                          !existing.deleted,
                          !existing.directory,
                          existing.status == Status.normal.rawValue,
                          existing.uploaded,
                          existing.account == current.account,
                          existing.remotePath().utf8.elementsEqual(verifiedRemotePath.utf8),
                          let cachedETag = etagForConditionalWrite(existing.etag),
                          cachedETag.utf8.elementsEqual(etag.utf8)
                    else { throw CocoaError(.fileWriteUnknown) }
                    if publishedConflictCopyParent == .rootContainer {
                        guard existing.serverUrl.utf8.elementsEqual(account.davFilesUrl.utf8)
                            || account.matchesDAVResponsePath(existing.serverUrl, to: account.davFilesUrl, sourceMetadata: existing)
                        else { throw CocoaError(.fileWriteUnknown) }
                    } else {
                        guard let parent = try directoryMetadata(ocId: publishedConflictCopyParent.rawValue, in: db),
                              !parent.deleted,
                              parent.account == existing.account,
                              parent.remotePath().utf8.elementsEqual(existing.serverUrl.utf8)
                        else { throw CocoaError(.fileWriteUnknown) }
                    }
                    // The verified result was published independently before its receipt arrived.
                    try current.updateChanges(db) {
                        $0.deleted = true
                        $0.session = nil
                        $0.syncTime = Date()
                    }
                    return existing.metadata
                }
                if let verifiedRemotePath {
                    guard matchesUploadPath(verifiedRemotePath, item: current) else { throw NSFileProviderError(.cannotSynchronize) }
                } else if !matchesUploadPath(remotePath ?? attempted.remotePath(), item: current), uploadedOcId != current.ocId {
                    throw NSFileProviderError(.cannotSynchronize)
                }

                let finishUpload: (inout ItemMetadataRecord) -> Void = {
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
                }
                if current.isPendingConflictCopy, let uploadedOcId {
                    if let existing = try itemMetadata(ocId: uploadedOcId, in: db), !existing.deleted {
                        guard existing.hasSameLocation(as: current),
                              !existing.hasPendingUpload,
                              !hasActiveItemModification(ocId: uploadedOcId)
                        else { throw CocoaError(.fileWriteUnknown) }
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

    /// Rows of the listed directory which the listing no longer contains. A row already marked deleted is returned again, because its deletion stays to be reported until a delivered batch acknowledges it and removes the row.
    /// A different server item cannot take a name still held by a pending local upload.
    private func pendingUploadOccupyingLocation(
        of metadata: SendableItemMetadata,
        in db: Database
    ) throws -> ItemMetadataRecord? {
        let columns = ItemMetadataRecord.Columns.self
        return try ItemMetadataRecord
            .filter(
                ItemMetadataRecord.hasLocation(serverUrl: metadata.serverUrl, fileName: metadata.fileName)
                    && columns.account == metadata.account
                    && columns.ocId != metadata.ocId
                    && ItemMetadataRecord.hasPendingUpload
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
                  existingMetadata.status != Status.uploadError.rawValue || !existingMetadata.uploaded,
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
        movingAcceptedConflictCopy: Bool = false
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
                  !hasActiveItemModification(ocId: existing.ocId)
            else { return nil }
            relocated.session = recovery.makeSessionIdentifier()
        } else {
            guard existing.status == Status.uploadError.rawValue else { return nil }
            relocated.status = Status.uploadError.rawValue
        }
        relocated.updateLocation(serverUrl: incoming.serverUrl, fileName: incoming.fileName)
        relocated.fileNameView = incoming.fileNameView
        relocated.name = incoming.name
        relocated.path = incoming.path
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
        if let relocated = relocatedFailedUpload(failed, to: incoming, readStartedAt: readStartedAt) {
            return relocated
        }
        if existing.isPendingConflictCopy {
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
        updatedMetadatas: [SendableItemMetadata],
        keepExistingDownloadState: Bool,
        listedWithoutStoredRow: Set<String>,
        presentStoredRecoveryMetadata: Bool,
        presentsPendingUploadVersions: Bool,
        readStartedAt: Date?,
        storedListingItemIds: inout Set<String>,
        movingOcIds: Set<String>,
        batch: Bool,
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
            if presentStoredRecoveryMetadata,
               let stored,
               stored.uploadRecovery != nil || (presentsPendingUploadVersions && stored.hasPendingUpload)
            {
                storedListingItemIds.insert(stored.ocId)
            }
            if let stored, isStaleConflictListing(for: stored, readStartedAt: readStartedAt) {
                storedListingItemIds.insert(stored.ocId)
                hasDeferredRemoteChanges = true
                continue
            }
            if let stored, stored.hasPendingUpload {
                var retained = stored.metadata
                if hasPlannedMove || stored.hasSameLocation(as: updatedMetadata) {
                    let refreshed = try reconcileRejectedUpload(
                        stored,
                        to: updatedMetadata,
                        keepExistingDownloadState: keepExistingDownloadState,
                        readStartedAt: readStartedAt,
                        in: db
                    ) ?? relocatedFailedUpload(stored, to: updatedMetadata, readStartedAt: readStartedAt)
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
            if !batch, let stored, isStaleFileListing(stored, incoming: updatedMetadata, readStartedAt: readStartedAt) {
                throw NKError.staleRemoteRead
            }

            // Another listing stored this folder after this one checked for a second mount.
            if listedHere == nil,
               listedWithoutStoredRow.contains(updatedMetadata.ocId),
               storedElsewhereByOcId[updatedMetadata.ocId]?.deleted == false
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
                if returnsFromHoldingPath || (canRefresh && (needsConflictRefresh || pathChanged || remoteStateChanged)) {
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
                if stored == nil,
                   let prior = localStateSourceForIdentifierRotation(
                       priorByName[updatedMetadata.fileName] ?? [],
                       incoming: updatedMetadata,
                       movingOcIds: movingOcIds
                   )
                {
                    updatedMetadata = prior.mergingRemoteMetadata(
                        updatedMetadata,
                        preserveVisitedDirectory: false,
                        preserveDownloadState: keepExistingDownloadState,
                        lock: .useIncoming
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

        return (
            returningNewMetadatas,
            returningUpdatedMetadatas,
            directoriesNeedingRename,
            hasDeferredRemoteChanges
        )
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
              prior.hasSameLocation(as: incoming)
        else { return nil }

        return prior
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
            ).changes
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
        readStartedAt: Date?,
        confirmedMounts: [String: Set<String>] = [:],
        confirmedSiblingMountOcIds: Set<String> = [],
        persistDeletions: Bool = true,
        confirmedFinderDirectory: (ocId: String, path: String)? = nil,
        isCancelled: @Sendable @escaping () -> Bool = { false }
    ) throws -> (metadatas: [SendableItemMetadata], changes: ChangeSet) {
        try write(durability: .relaxed) { db in
            if let confirmedFinderDirectory {
                try checkLiveListingDirectory(
                    ocId: confirmedFinderDirectory.ocId,
                    path: confirmedFinderDirectory.path,
                    allowingTombstoneAtReadStart: readStartedAt,
                    in: db
                )
            }
            try checkListingSnapshot(
                updatedMetadatas,
                serverUrl: serverUrl,
                storedAtListingStart: storedAtListingStart,
                in: db
            )
            return try mergeDepth1Read(
                account: account,
                serverUrl: serverUrl,
                updatedMetadatas: updatedMetadatas,
                keepExistingDownloadState: keepExistingDownloadState,
                preserveDeletedTarget: preserveDeletedTarget,
                recordVisit: recordVisit,
                listedWithoutStoredRow: listedWithoutStoredRow,
                readStartedAt: readStartedAt,
                confirmedMounts: confirmedMounts,
                confirmedSiblingMountOcIds: confirmedSiblingMountOcIds,
                persistDeletions: persistDeletions,
                isCancelled: isCancelled,
                in: db
            )
        }
    }

    private func checkListingSnapshot(
        _ updatedMetadatas: [SendableItemMetadata],
        serverUrl: String,
        storedAtListingStart: (time: Date, paths: [String: String])?,
        in db: Database
    ) throws {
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
                    logger.info("Not writing a listing which would move back an item another write moved since the listing was requested.", [.item: movedAway.ocId, .url: serverUrl])
                    throw NKError.staleRemoteRead
                }
            }
        }
    }

    private func mergeDepth1Read(
        account: String,
        serverUrl: String,
        updatedMetadatas: [SendableItemMetadata],
        keepExistingDownloadState: Bool,
        preserveDeletedTarget: Bool,
        recordVisit: Bool,
        listedWithoutStoredRow: Set<String>,
        readStartedAt: Date?,
        confirmedMounts: [String: Set<String>],
        confirmedSiblingMountOcIds: Set<String> = [],
        persistDeletions: Bool,
        isCancelled: @Sendable @escaping () -> Bool,
        batch: ListingMergePlan? = nil,
        in db: Database
    ) throws -> (metadatas: [SendableItemMetadata], changes: ChangeSet) {
        guard !isCancelled() else { throw CancellationError() }
        let alternatePaths = try alternateMountPaths(
            in: [(serverUrl, updatedMetadatas, readStartedAt)],
            confirmedMounts: confirmedMounts,
            account: account,
            in: db
        )
        let canonicalMetadatas = batch != nil || alternatePaths.isEmpty
            ? updatedMetadatas
            : updatedMetadatas.filter { !alternatePaths.contains($0.remotePath()) }
        // Folder fetches preserve deleted package members and publish the listed metadata after downloading.
        let fetchingDirectoryContents = preserveDeletedTarget && persistDeletions
        let plan = try batch ?? planListingMerges(
            [(serverUrl, canonicalMetadatas, readStartedAt)],
            account: account,
            deferDownloadRetries: fetchingDirectoryContents,
            presentsDownloadRenames: !persistDeletions,
            preservedMountOcIds: confirmedSiblingMountOcIds,
            in: db
        )
        guard batch != nil || plan.blocked.isEmpty else { throw NKError.staleRemoteRead }
        if fetchingDirectoryContents, canonicalMetadatas.contains(where: { plan.conflictCopyOwners[$0.ocId] != nil }) {
            throw NKError.staleRemoteRead
        }
        let updatedMetadatas = canonicalMetadatas.map { conflictCopyListingMetadata($0, owners: plan.conflictCopyOwners) }
        let observedOcIds = batch?.observedOcIds ?? confirmedSiblingMountOcIds
        let movingOcIds = plan.movingOcIds
        let deferUnconfirmedDeletions = plan.unverifiedListingPaths.contains(serverUrl)

        let readTargetMetadata = updatedMetadatas.first
        let listedChildren = updatedMetadatas.dropFirst(readTargetMetadata?.directory == true ? 1 : 0)
        let withheldChildPaths: Set<String> = plan.withheldIncomingOcIds.isEmpty
            ? []
            : Set(listedChildren.lazy.filter { plan.withheldIncomingOcIds.contains($0.ocId) }.map { $0.remotePath() })
        let childrenToMerge = withheldChildPaths.isEmpty
            ? listedChildren
            : listedChildren.filter { !plan.withheldIncomingOcIds.contains($0.ocId) }[...]
        // Capture the previous target at this location before directory placement can park it.
        let priorTarget = try readTargetMetadata.flatMap { target -> ItemMetadataRecord? in
            guard try itemMetadata(ocId: target.ocId, in: db) == nil else { return nil }
            let candidates = try ItemMetadataRecord
                .filter(
                    ItemMetadataRecord.hasLocation(serverUrl: target.serverUrl, fileName: target.fileName)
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

        let existingMetadatas = try existingListingChildren(account: account, serverUrl: serverUrl, in: db)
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
        let replacementDirectoryPaths = Set(childrenToMerge.lazy.filter(\.directory).map { $0.remotePath() })
        if batch == nil,
           persistDeletions,
           let readStartedAt,
           missingMetadata.contains(where: { !$0.directory && !$0.deleted && $0.syncTime > readStartedAt })
        {
            throw NKError.staleRemoteRead
        }
        var retainedChildren = Set(existingMetadatas.lazy.filter {
            plan.withheldIncomingOcIds.contains($0.ocId) || withheldChildPaths.contains($0.remotePath())
        }.map(\.ocId))
        let deletionTime = Date()
        let metadatasToDelete = try missingMetadata.compactMap { missing -> SendableItemMetadata? in
            if plan.hasPendingUploads,
               missing.directory,
               !replacementDirectoryPaths.contains(missing.remotePath()),
               try containsPendingUpload(below: missing.remotePath(), account: missing.account, in: db)
            {
                retainedChildren.insert(missing.ocId)
                return nil
            }
            if deferUnconfirmedDeletions,
               !missing.deleted,
               !missing.isLockFileOfLocalOrigin,
               !(missing.directory && replacementDirectoryPaths.contains(missing.remotePath()))
            {
                if fetchingDirectoryContents {
                    throw NKError.staleRemoteRead
                }
                retainedChildren.insert(missing.ocId)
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
            movingOcIds: movingOcIds,
            batch: batch != nil,
            allowsDownloadRefresh: !recordVisit,
            in: db
        )

        // Recursive downloads publish the version from the listing that supplies their child paths.
        if fetchingDirectoryContents, !storedListingItemIds.isEmpty {
            throw NKError.staleRemoteRead
        }

        let conflictCopies = plan.conflictCopies[Self.trimListingUrl(serverUrl)] ?? []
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
                if let priorTarget {
                    readTargetMetadata = priorTarget.mergingRemoteMetadata(
                        readTargetMetadata,
                        preserveVisitedDirectory: false,
                        preserveDownloadState: keepExistingDownloadState,
                        lock: .useIncoming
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
                rejectInFlightEvictions: true
            )
        }

        // A working-set scan reconciles missing children after checking the other folders.
        if persistDeletions {
            for chunk in metadatasToDelete.map(\.ocId).chunked(into: Self.inClauseChunkSize) {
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
        let storedDeletions = try itemMetadatas(ocIds: metadatasToDelete.map(\.ocId), in: db)
        let deletions = metadatasToDelete.map { candidate in
            var metadata = storedDeletions[candidate.ocId]?.metadata ?? candidate
            metadata.deleted = true
            return metadata
        }
        var changes = ChangeSet(
            created: metadatasToCreate,
            updated: metadatasToUpdate,
            deleted: deletions,
            alreadyDeletedOcIds: Set(missingMetadata.filter(\.deleted).map(\.ocId))
        )
        if batch == nil, !plan.predecessors.isEmpty {
            let pendingIds = Set(metadatasToUpdate.lazy.filter(\.hasPendingUpload).map(\.ocId))
            var relatedMoves = plan.predecessors.compactMap { ocId, preceding in
                pendingIds.contains(ocId) || !pendingIds.isDisjoint(with: preceding) ? ocId : nil
            }
            while let ocId = relatedMoves.popLast() {
                guard changes.pendingMovePredecessors[ocId] == nil,
                      let preceding = plan.predecessors[ocId]
                else { continue }
                changes.pendingMovePredecessors[ocId] = preceding
                relatedMoves.append(contentsOf: preceding)
            }
        }
        guard !isCancelled() else { throw CancellationError() }
        let hasUnpersistedOmissions = batch == nil
            && !persistDeletions
            && storedDeletions.values.contains { !$0.deleted && !$0.isLockFileOfLocalOrigin }
        let hasDeferredDeletions = !retainedChildren.isEmpty || !withheldChildPaths.isEmpty || hasUnpersistedOmissions
        let updatedChildIds = Set(updatedMetadatas.map(\.ocId))
        changes.hasDeferredRemoteChanges = hasDeferredDeletions
            || metadatasToChange.hasDeferredRemoteChanges
            || existingMetadatas.contains { existing in
                existing.hasPendingUpload && !updatedChildIds.contains(existing.ocId) && !movingOcIds.contains(existing.ocId)
            }
        guard batch == nil, !fetchingDirectoryContents else { return (updatedMetadatas, changes) }
        // An omitted child can still belong to this folder until its possible move is confirmed.
        storedListingItemIds.formUnion(retainedChildren)
        let savedItems = try itemMetadatas(ocIds: Array(storedListingItemIds), in: db)
        let listingParent = Self.trimListingUrl(serverUrl).precomposedStringWithCanonicalMapping
        var storedChildren = savedItems.filter { id, row in
            storedListingItemIds.contains(id) && !row.deleted && row.serverUrl.precomposedStringWithCanonicalMapping == listingParent
        }
        var listedMetadatas = updatedMetadatas.compactMap { listed -> SendableItemMetadata? in
            guard !plan.withheldIncomingOcIds.contains(listed.ocId) else { return nil }
            if storedListingItemIds.contains(listed.ocId) {
                return storedChildren.removeValue(forKey: listed.ocId)?.metadata
            }
            return listed
        }
        listedMetadatas += storedChildren.values.map(\.metadata)
        var orderedListing = listedMetadatas
        if !fetchingDirectoryContents, readTargetMetadata?.directory == true, plan.hasPendingUploads {
            let listedOcIds = Set(listedMetadatas.map(\.ocId))
            let localCopies = try ItemMetadataRecord
                .filter(
                    ItemMetadataRecord.Columns.account == account
                        && ItemMetadataRecord.hasServerUrl(equalTo: Self.trimListingUrl(serverUrl), includingDescendants: false)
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

    private typealias Listing = (serverUrl: String, metadatas: [SendableItemMetadata], readStartedAt: Date?)
    typealias ListingMergePlan = (
        blocked: Set<Int>,
        observedOcIds: Set<String>,
        movingOcIds: Set<String>,
        predecessors: [String: Set<String>],
        hasPendingUploads: Bool,
        unverifiedListingPaths: Set<String>,
        withheldIncomingOcIds: Set<String>,
        conflictCopyOwners: [String: String],
        conflictCopies: [String: [SendableItemMetadata]]
    )

    typealias FileReplacement = (ocId: String, readStartedAt: Date)

    private func isWorkingSetPendingUpload(_ item: ItemMetadataRecord) -> Bool {
        item.hasPendingUpload
            && !item.isLockFileOfLocalOrigin
            && !isLockFileName(item.fileName)
            && account.filesRootRelativePath(for: item.remotePath(), sourceMetadata: item.metadata) != nil
    }

    func workingSetPendingUploads() -> [SendableItemMetadata]? {
        read("Could not read the pending working-set uploads.") { db in
            let columns = ItemMetadataRecord.Columns.self
            return try ItemMetadataRecord
                .filter(columns.account == account.ncKitAccount && ItemMetadataRecord.hasPendingUpload)
                .fetchRecords(db, logger: logger)
                .filter(isWorkingSetPendingUpload)
                .map(\.metadata)
        }
    }

    func saveWorkingSetListings(
        _ listings: [WorkingSetPendingListing],
        confirmedMissingUploadIds: Set<String>,
        missingDirectoryPaths: Set<String>,
        fileReplacements: [String: FileReplacement],
        unverifiedListingPaths: Set<String>,
        confirmedMounts: [String: Set<String>],
        unresolvedSearchMountOcIds: Set<String> = [],
        isCancelled: @Sendable @escaping () -> Bool
    ) throws -> (changes: [ChangeSet?], blockedPaths: Set<String>, predecessors: [String: Set<String>]) {
        guard !listings.isEmpty else { return ([], [], [:]) }
        return try write(durability: .relaxed) { db in
            guard !isCancelled() else { throw CancellationError() }
            let account = account.ncKitAccount
            var unverifiedListingPaths = unverifiedListingPaths
            var staleListingIndexes = Set<Int>()
            // Validate every listing before any directory placement rewrites its descendants.
            for (index, listing) in listings.enumerated() {
                do {
                    try checkListingSnapshot(
                        listing.metadatas,
                        serverUrl: listing.serverUrl,
                        storedAtListingStart: listing.storedAtListingStart,
                        in: db
                    )
                    let listedIds = Set(listing.metadatas.map(\.ocId))
                    let existing = try itemMetadatas(ocIds: Array(listedIds), in: db)
                    let stale = listing.metadatas.contains { incoming in
                        guard let stored = existing[incoming.ocId], !stored.hasPendingUpload else { return false }
                        return isStaleFileListing(stored, incoming: incoming, readStartedAt: listing.readStartedAt)
                    }
                    let filesWrittenSinceRequest = try listingChildrenRequest(account: account, serverUrl: listing.serverUrl)
                        .filter(
                            ItemMetadataRecord.Columns.directory == false
                                && ItemMetadataRecord.Columns.deleted == false
                                && !ItemMetadataRecord.hasPendingUpload
                                && ItemMetadataRecord.syncedAfter(listing.readStartedAt)
                        )
                        .select(ItemMetadataRecord.Columns.ocId, as: String.self)
                        .fetchSet(db)
                    if stale || !filesWrittenSinceRequest.isSubset(of: listedIds) {
                        throw NKError.staleRemoteRead
                    }
                } catch let error as NKError where error == .staleRemoteRead {
                    unverifiedListingPaths.insert(listing.serverUrl)
                    staleListingIndexes.insert(index)
                }
            }
            let snapshots: [Listing] = listings.map { ($0.serverUrl, $0.metadatas, $0.readStartedAt) }
            let alternatePaths = try alternateMountPaths(
                in: snapshots.enumerated().filter { !staleListingIndexes.contains($0.offset) }.map(\.element),
                confirmedMounts: confirmedMounts,
                unverifiedListingPaths: unverifiedListingPaths,
                account: account,
                in: db
            )
            let canonicalListings = snapshots.map { listing -> Listing in
                guard !alternatePaths.isEmpty else { return listing }
                let items = Self.isWithinMount(at: listing.serverUrl, among: alternatePaths)
                    ? []
                    : listing.metadatas.filter { !alternatePaths.contains($0.remotePath()) }
                return (listing.serverUrl, items, listing.readStartedAt)
            }
            let unresolvedMountOcIds = unresolvedSearchMountOcIds.union(listings.flatMap(\.unresolvedMountOcIds))
            let preservedMountOcIds = unresolvedMountOcIds.union(listings.flatMap(\.confirmedSiblingMountOcIds))
            let plan = try planListingMerges(
                canonicalListings,
                account: account,
                requiresPendingSources: true,
                confirmedMissingUploadIds: confirmedMissingUploadIds,
                missingDirectoryPaths: missingDirectoryPaths,
                fileReplacements: fileReplacements,
                unverifiedListingPaths: unverifiedListingPaths,
                blockedListings: staleListingIndexes,
                preservedMountOcIds: preservedMountOcIds,
                verifiedSiblingRenames: listings.map(\.verifiedSiblingRenameOcIds),
                in: db
            )
            let changes = try canonicalListings.enumerated().map { index, listing -> ChangeSet? in
                guard !listing.metadatas.isEmpty, !plan.blocked.contains(index) else { return nil }
                return try mergeDepth1Read(
                    account: account,
                    serverUrl: listing.serverUrl,
                    updatedMetadatas: listing.metadatas,
                    keepExistingDownloadState: true,
                    preserveDeletedTarget: false,
                    recordVisit: false,
                    listedWithoutStoredRow: listings[index].listedWithoutStoredRow,
                    readStartedAt: listing.readStartedAt,
                    confirmedMounts: [:],
                    persistDeletions: true,
                    isCancelled: isCancelled,
                    batch: plan,
                    in: db
                ).changes
            }
            guard !isCancelled() else { throw CancellationError() }
            return (changes, Set(plan.blocked.map { listings[$0].serverUrl }), plan.predecessors)
        }
    }

    private func alternateMountPaths(
        in listings: [Listing],
        confirmedMounts: [String: Set<String>],
        unverifiedListingPaths: Set<String> = [],
        account: String,
        in db: Database
    ) throws -> Set<String> {
        guard !confirmedMounts.isEmpty else { return [] }

        let observations = listings.lazy.flatMap(\.metadatas)
        let mountsById = Dictionary(grouping: observations.filter { confirmedMounts[$0.ocId] != nil }, by: \.ocId)
        let confirmedPaths = confirmedMounts.values.reduce(into: Set<String>()) { $0.formUnion($1) }
        let observationsByPath = Dictionary(
            grouping: observations.filter { confirmedPaths.contains($0.remotePath()) },
            by: { $0.remotePath() }
        )
        let columns = ItemMetadataRecord.Columns.self
        let claimedCopyIds = try claimedConflictCopyOcIds(account: account, in: db)
        var omittedPaths = Set<String>()

        for (id, paths) in confirmedMounts {
            guard let observed = mountsById[id],
                  let first = observed.first,
                  !first.fileId.isEmpty,
                  observed.allSatisfy({ $0.directory && $0.fileId == first.fileId && $0.account == account }),
                  paths.allSatisfy({ observationsByPath[$0]?.allSatisfy { $0.ocId == id } == true })
            else { continue }
            if let stored = try itemMetadata(ocId: id, in: db) {
                guard !stored.deleted,
                      stored.directory,
                      stored.account == account,
                      stored.fileId == first.fileId,
                      paths.contains(stored.remotePath())
                else { continue }
            }

            // Preserve a path with a live local row or descendants, so an alias cannot displace tracked items.
            let occupied = try paths.filter { path in
                guard let mount = observationsByPath[path]?.first else { return true }
                let atMount = ItemMetadataRecord.hasLocation(serverUrl: mount.serverUrl, fileName: mount.fileName)
                let belowMount = ItemMetadataRecord.hasServerUrl(equalTo: path, includingDescendants: true)
                return try !ItemMetadataRecord
                    .filter(
                        columns.account == account
                            && columns.deleted == false
                            && (atMount || belowMount)
                    )
                    .isEmpty(db)
            }
            var claimPathsById = [String: Set<String>]()
            if !claimedCopyIds.isEmpty {
                for listing in listings where !Self.isWithinMount(at: listing.serverUrl, among: omittedPaths) {
                    let containingPaths = paths.filter { Self.isWithinMount(at: listing.serverUrl, among: [$0]) }
                    guard !containingPaths.isEmpty else { continue }
                    for file in listing.metadatas where !file.directory && claimedCopyIds.contains(file.ocId) {
                        claimPathsById[file.ocId, default: []].formUnion(containingPaths)
                    }
                }
            }
            let requiredClaimPaths = Set(claimPathsById.values.compactMap { $0.count == 1 ? $0.first : nil })
            guard occupied.count <= 1,
                  requiredClaimPaths.count <= 1,
                  let canonical = occupied.first ?? requiredClaimPaths.first ?? paths.min()
            else { continue }
            let alternates = paths.subtracting([canonical])

            let discarded = Dictionary(
                grouping: listings.lazy
                    .filter { Self.isWithinMount(at: $0.serverUrl, among: alternates) }
                    .flatMap(\.metadatas),
                by: \.ocId
            )
            if !discarded.isEmpty {
                let discardedPaths = omittedPaths.union(alternates)
                let retained = Dictionary(
                    grouping: listings.lazy
                        .filter { !Self.isWithinMount(at: $0.serverUrl, among: discardedPaths) }
                        .filter { !unverifiedListingPaths.contains($0.serverUrl) }
                        .flatMap { listing in
                            listing.metadatas.lazy
                                .filter { discarded[$0.ocId] != nil }
                                .map { (metadata: $0, readStartedAt: listing.readStartedAt) }
                        },
                    by: { $0.metadata.ocId }
                )
                let discardedItems = try itemMetadatas(ocIds: Array(discarded.keys), in: db)

                // Preserve a cached item unless a fresh canonical listing still places it at the mirrored path.
                let canDiscardKnownItems = discardedItems.values.allSatisfy { stored in
                    guard !stored.deleted else { return true }
                    let path = stored.remotePath()
                    guard Self.isWithinMount(at: path, among: [canonical]),
                          retained[stored.ocId]?.contains(where: { observation in
                              observation.metadata.hasSameLocation(as: stored)
                                  && observation.metadata.directory == stored.directory
                                  && observation.readStartedAt.map { $0 >= stored.syncTime } == true
                          }) == true
                    else { return false }

                    let relativePath = path.dropFirst(canonical.count)
                    return discarded[stored.ocId, default: []].allSatisfy { observation in
                        observation.account == stored.account
                            && observation.directory == stored.directory
                            && alternates.contains { observation.hasSameRemotePath(as: $0 + relativePath) }
                    }
                }
                guard canDiscardKnownItems else { continue }

                let discardedClaimIds = claimedCopyIds.intersection(discarded.keys)
                guard discardedClaimIds.allSatisfy({ ocId in
                    retained[ocId]?.contains(where: { !$0.metadata.directory }) == true
                }) else { continue }
            }

            omittedPaths.formUnion(alternates)
        }

        return omittedPaths
    }

    private func claimedConflictCopyOcIds(account: String, in db: Database) throws -> Set<String> {
        let columns = ItemMetadataRecord.Columns.self
        let candidates = try ItemMetadataRecord
            .filter(
                columns.account == account
                    && columns.status == Status.uploadConflictCopy.rawValue
                    && columns.deleted == false
                    && columns.session != nil
            )
            .fetchRecords(db, logger: logger)
        return Set(candidates.compactMap { $0.uploadRecovery?.conflictCopyReceipt?.ocId })
    }

    /// Keep the synthetic item visible until the receipt's bytes are verified.
    private func conflictCopyListingMetadata(_ received: SendableItemMetadata, owners: [String: String]) -> SendableItemMetadata {
        guard !received.directory, let owner = owners[received.ocId] else { return received }
        var metadata = received
        metadata.ocId = owner
        return metadata
    }

    private static func isWithinMount(at serverUrl: String, among mountPaths: Set<String>) -> Bool {
        let path = trimListingUrl(serverUrl).precomposedStringWithCanonicalMapping
        return mountPaths.contains { path == $0 || path.hasPrefix($0.precomposedStringWithCanonicalMapping + "/") }
    }

    private func planListingMerges(
        _ listings: [Listing],
        account: String,
        requiresPendingSources: Bool = false,
        deferDownloadRetries: Bool = false,
        presentsDownloadRenames: Bool = false,
        confirmedMissingUploadIds: Set<String> = [],
        missingDirectoryPaths: Set<String> = [],
        fileReplacements: [String: FileReplacement] = [:],
        unverifiedListingPaths: Set<String> = [],
        blockedListings: Set<Int> = [],
        preservedMountOcIds: Set<String> = [],
        verifiedSiblingRenames: [Set<String>]? = nil,
        in db: Database
    ) throws -> ListingMergePlan {
        let columns = ItemMetadataRecord.Columns.self
        let protectedOwners = try ItemMetadataRecord
            .filter(
                columns.account == account
                    && columns.status != Status.normal.rawValue
                    && columns.deleted == false
                    && columns.isLockFileOfLocalOrigin == false
            )
            .fetchRecords(db, logger: logger)
        let pendingUploads = protectedOwners.filter(isWorkingSetPendingUpload)
        let claimedCopies = pendingUploads.compactMap { upload -> (acceptedOcId: String, pendingOcId: String)? in
            guard upload.isPendingConflictCopy, let acceptedOcId = upload.uploadRecovery?.conflictCopyReceipt?.ocId else { return nil }
            return (acceptedOcId, upload.ocId)
        }
        let cachedCopies = try itemMetadatas(ocIds: claimedCopies.map(\.acceptedOcId), in: db)
        let conflictCopyOwners = Dictionary(grouping: claimedCopies, by: \.acceptedOcId).compactMapValues { copies -> String? in
            guard copies.count == 1, let copy = copies.first, cachedCopies[copy.acceptedOcId]?.deleted != false else { return nil }
            return copy.pendingOcId
        }
        var ownersByPath = Dictionary(
            protectedOwners.map { ($0.remotePath(), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var listingsByPath: [String: Int] = [:]
        var observations: [String: (metadata: SendableItemMetadata, indexes: Set<Int>, isAcceptedCopy: Bool)] = [:]
        var observationsByPath: [String: String] = [:]
        var dependencies: [Int: Set<Int>] = [:]
        var blocked = blockedListings

        for (index, listing) in listings.enumerated() {
            if listing.metadatas.first?.directory == true {
                listingsByPath[Self.trimListingUrl(listing.serverUrl)] = index
            }
            for received in listing.metadatas {
                let metadata = conflictCopyListingMetadata(received, owners: conflictCopyOwners)
                let isAcceptedCopy = metadata.ocId != received.ocId
                if let previous = observations[metadata.ocId],
                   previous.isAcceptedCopy != isAcceptedCopy
                   || !previous.metadata.hasSameLocation(as: metadata)
                {
                    blocked.formUnion(previous.indexes)
                    blocked.insert(index)
                }
                if let other = observationsByPath[metadata.remotePath()], other != metadata.ocId {
                    blocked.formUnion(observations[other]?.indexes ?? [])
                    blocked.insert(index)
                }
                observationsByPath[metadata.remotePath()] = metadata.ocId
                observations[metadata.ocId, default: (metadata, [], isAcceptedCopy)].indexes.insert(index)
            }
        }

        var withheldIncomingOcIds = Set<String>()
        var withheldDirectoryPaths = Set<String>()
        let preservedMounts = try itemMetadatas(ocIds: Array(preservedMountOcIds), in: db)
        for stored in preservedMounts.values where stored.account == account && !stored.deleted {
            let path = stored.remotePath()
            guard let replacementId = observationsByPath[path],
                  replacementId != stored.ocId,
                  let replacement = observations[replacementId]
            else { continue }
            withheldIncomingOcIds.insert(replacementId)
            if replacement.metadata.directory {
                withheldDirectoryPaths.insert(path)
            }
        }
        func link(_ indexes: Set<Int>) {
            guard let first = indexes.first else { return }
            dependencies[first, default: []].formUnion(indexes)
            for index in indexes {
                dependencies[index, default: []].insert(first)
            }
        }

        func movedParentListing(for existing: ItemMetadataRecord, previousSource: Int?) throws -> Int? {
            let sourcePath = Self.trimListingUrl(existing.serverUrl)
            let fileReplacement = fileReplacements[sourcePath]
            let parentMayHaveMoved = if previousSource == nil {
                missingDirectoryPaths.contains(sourcePath) || fileReplacement != nil
            } else {
                existing.isUpload
            }
            guard existing.hasPendingUpload,
                  parentMayHaveMoved,
                  let parent = try parentDirectoryMetadataForItem(existing, in: db),
                  parent.directory,
                  !parent.deleted,
                  !withheldIncomingOcIds.contains(parent.ocId),
                  let movedParent = observations[parent.ocId]?.metadata,
                  movedParent.directory,
                  movedParent.account == parent.account,
                  !parent.hasSameLocation(as: movedParent),
                  let source = listingsByPath[Self.trimListingUrl(movedParent.remotePath())],
                  listings[source].metadatas.first?.ocId == parent.ocId,
                  !unverifiedListingPaths.contains(listings[source].serverUrl),
                  let readStartedAt = listings[source].readStartedAt,
                  readStartedAt >= parent.syncTime
            else { return nil }

            // A different directory at the old location can establish that the original folder moved.
            if let previousSource {
                let listing = listings[previousSource]
                guard !unverifiedListingPaths.contains(listing.serverUrl),
                      let replacement = listing.metadatas.first,
                      replacement.directory,
                      replacement.ocId != parent.ocId,
                      replacement.account == parent.account,
                      let replacementReadStartedAt = listing.readStartedAt,
                      replacementReadStartedAt >= parent.syncTime
                else { return nil }
            } else if let fileReplacement {
                // Both the target read and its containing listing must identify the replacement.
                guard fileReplacement.readStartedAt >= parent.syncTime,
                      fileReplacement.ocId != parent.ocId,
                      !withheldIncomingOcIds.contains(fileReplacement.ocId),
                      let observation = observations[fileReplacement.ocId],
                      !observation.metadata.directory,
                      observation.metadata.account == parent.account,
                      observation.metadata.hasSameRemotePath(as: sourcePath),
                      observation.indexes.contains(where: {
                          let listing = listings[$0]
                          return !unverifiedListingPaths.contains(listing.serverUrl)
                              && listing.readStartedAt.map { $0 >= parent.syncTime } == true
                      })
                else { return nil }
            }
            return source
        }

        func listingAboveMissingUploadFolder(for existing: ItemMetadataRecord) throws -> Int? {
            let sourcePath = Self.trimListingUrl(existing.serverUrl)
            guard existing.hasPendingUpload,
                  missingDirectoryPaths.contains(sourcePath),
                  observationsByPath[sourcePath] == nil,
                  let parent = try parentDirectoryMetadataForItem(existing, in: db),
                  parent.directory,
                  parent.account == existing.account,
                  !preservedMountOcIds.contains(parent.ocId),
                  observations[parent.ocId] == nil,
                  let index = listingsByPath[Self.trimListingUrl(parent.serverUrl)],
                  !unverifiedListingPaths.contains(listings[index].serverUrl),
                  let containingFolder = listings[index].metadatas.first,
                  containingFolder.directory,
                  containingFolder.account == parent.account,
                  let readStartedAt = listings[index].readStartedAt,
                  readStartedAt >= parent.syncTime,
                  readStartedAt >= existing.syncTime
            else { return nil }

            // The folder above the missing path must still be the same directory.
            if parent.serverUrl == self.account.davFilesUrl {
                guard containingFolder.ocId == NSFileProviderItemIdentifier.rootContainer.rawValue else { return nil }
            } else {
                guard let stored = try parentDirectoryMetadataForItem(parent, in: db),
                      stored.directory,
                      !stored.deleted,
                      stored.ocId == containingFolder.ocId,
                      stored.account == containingFolder.account,
                      readStartedAt >= stored.syncTime
                else { return nil }
            }
            return index
        }

        let existingById = try itemMetadatas(ocIds: Array(observations.keys), in: db)
        var moves: [String: Set<Int>] = [:]
        var conflictCopiesById: [String: SendableItemMetadata] = [:]
        for (ocId, observation) in observations {
            let incoming = observation.metadata
            guard incoming.account == account,
                  let existing = existingById[ocId],
                  existing.account == account,
                  !existing.deleted,
                  !existing.hasSameLocation(as: incoming)
            else { continue }
            // Keep the withheld item's current address protected until its move can be merged.
            ownersByPath[existing.remotePath()] = existing
            guard !withheldIncomingOcIds.contains(ocId) else { continue }
            let readStartedAt = observation.indexes.compactMap { listings[$0].readStartedAt }.min()
            if isStaleConflictListing(for: existing, readStartedAt: readStartedAt) {
                continue
            }
            let hasVerifiedLocation = observation.indexes.contains { !unverifiedListingPaths.contains(listings[$0].serverUrl) }
            if !existing.hasPendingUpload, !hasVerifiedLocation {
                let verifiedRename = incoming.directory && observation.indexes.contains { verifiedSiblingRenames?[$0].contains(ocId) == true }
                // An incomplete upload search does not invalidate a rename checked at both paths.
                if try !verifiedRename || containsPendingUpload(below: existing.remotePath(), account: account, in: db) {
                    withheldIncomingOcIds.insert(ocId)
                    blocked.formUnion(observation.indexes.filter { listings[$0].metadatas.first?.ocId == ocId })
                    continue
                }
            }
            var participants = observation.indexes
            let previousSource = listingsByPath[Self.trimListingUrl(existing.serverUrl)]
            let movedParentSource = try movedParentListing(for: existing, previousSource: previousSource)
            let source = try previousSource ?? movedParentSource ?? listingAboveMissingUploadFolder(for: existing)
            if let source {
                participants.insert(source)
            }
            if let movedParentSource {
                participants.insert(movedParentSource)
            }
            link(participants)
            if existing.hasPendingUpload {
                let relocation: SendableItemMetadata? = if observation.isAcceptedCopy {
                    relocatedFailedUpload(
                        existing,
                        to: incoming,
                        readStartedAt: readStartedAt,
                        movingAcceptedConflictCopy: true
                    )
                } else {
                    try reconcileRejectedUpload(
                        existing,
                        to: incoming,
                        keepExistingDownloadState: true,
                        readStartedAt: readStartedAt,
                        in: db
                    ) ?? relocatedFailedUpload(existing, to: incoming, readStartedAt: readStartedAt)
                }
                // Directory placement carries an uploading child at its unchanged relative path without replacing its attempt.
                let inheritsParentMove = if relocation == nil,
                                            let movedParentSource,
                                            existing.isUpload,
                                            let readStartedAt,
                                            existing.syncTime <= readStartedAt
                {
                    incoming.hasSameRemotePath(as: Self.trimListingUrl(listings[movedParentSource].serverUrl) + "/" + existing.fileName)
                } else {
                    false
                }
                // Keep the pending row at its old address so an unsuccessful source read is retried.
                guard let source,
                      !unverifiedListingPaths.contains(listings[source].serverUrl),
                      hasVerifiedLocation,
                      relocation != nil || inheritsParentMove
                else {
                    blocked.formUnion(participants)
                    continue
                }
                if observation.isAcceptedCopy, let relocation {
                    conflictCopiesById[ocId] = relocation
                }
            } else {
                let presentsSameFolderRename = presentsDownloadRenames && existing.serverUrl == incoming.serverUrl
                if deferDownloadRetries || presentsSameFolderRename,
                   existing.status == Status.downloadError.rawValue,
                   let source,
                   observation.indexes.contains(source),
                   let readStartedAt,
                   existing.syncTime <= readStartedAt
                {
                    // The listing can expose a rename. The saved row owns its old address until download succeeds.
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

        if !confirmedMissingUploadIds.isEmpty {
            // Keep the File Provider identifier on the edit after its original is confirmed missing.
            var reservedNamesByPath: [String: Set<String>] = [:]
            for upload in pendingUploads where confirmedMissingUploadIds.contains(upload.ocId) {
                let parent = Self.trimListingUrl(upload.serverUrl)
                guard !upload.directory,
                      !upload.isUpload,
                      !upload.isTrashed,
                      observations[upload.ocId] == nil,
                      let source = listingsByPath[parent],
                      !unverifiedListingPaths.contains(listings[source].serverUrl),
                      let readStartedAt = listings[source].readStartedAt,
                      upload.syncTime <= readStartedAt
                else { continue }
                if let replacement = observationsByPath[upload.remotePath()] {
                    guard observations[replacement]?.indexes.contains(source) == true else { continue }
                } else if upload.status != Status.uploadAwaitingReconciliation.rawValue {
                    continue
                }

                if reservedNamesByPath[parent] == nil {
                    let siblings = try ItemMetadataRecord
                        .filter(
                            columns.account == account
                                && ItemMetadataRecord.hasServerUrl(equalTo: parent, includingDescendants: false)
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
                copy.updateLocation(serverUrl: upload.serverUrl, fileName: name)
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
        func withholdReplacement(_ metadata: SendableItemMetadata, in indexes: Set<Int>) {
            withheldIncomingOcIds.insert(metadata.ocId)
            if metadata.directory {
                withheldDirectoryPaths.insert(metadata.remotePath())
            }
            blocked.formUnion(indexes.filter { listings[$0].metadatas.first?.ocId == metadata.ocId })
        }

        if !pendingUploads.isEmpty {
            for (ocId, observation) in observations where !withheldIncomingOcIds.contains(ocId) {
                let incoming = observation.metadata
                guard let occupant = try itemMetadata(account: account, locatedAtRemoteUrl: incoming.remotePath(), in: db),
                      occupant.directory,
                      occupant.ocId != ocId,
                      !occupant.deleted,
                      try containsPendingUpload(below: occupant.remotePath(), account: account, in: db)
                else { continue }
                if let ownerListings = moves[occupant.ocId] {
                    link(observation.indexes.union(ownerListings))
                    predecessors[ocId, default: []].insert(occupant.ocId)
                } else {
                    withholdReplacement(incoming, in: observation.indexes)
                }
            }
        }
        for (ocId, observation) in observations where !withheldIncomingOcIds.contains(ocId) {
            guard let owner = ownersByPath[observation.metadata.remotePath()], owner.ocId != ocId else { continue }
            guard let ownerListings = moves[owner.ocId] else {
                // A directory can be parked together with all of its children.
                if owner.hasPendingUpload {
                    withholdReplacement(observation.metadata, in: observation.indexes)
                } else if withheldIncomingOcIds.contains(owner.ocId) || !owner.directory || !observation.metadata.directory {
                    blocked.formUnion(observation.indexes)
                }
                continue
            }
            link(observation.indexes.union(ownerListings))
            predecessors[ocId, default: []].insert(owner.ocId)
        }

        for (index, listing) in listings.enumerated() where Self.isWithinMount(at: listing.serverUrl, among: withheldDirectoryPaths) {
            blocked.insert(index)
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
            by: { Self.trimListingUrl($0.serverUrl) }
        )
        return (
            blocked,
            Set(observations.keys).union(preservedMountOcIds),
            movingOcIds,
            predecessors,
            !pendingUploads.isEmpty,
            unverifiedListingPaths,
            withheldIncomingOcIds,
            conflictCopyOwners,
            conflictCopies
        )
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

    private func existingListingChildren(account: String, serverUrl: String, in db: Database) throws -> [ItemMetadataRecord] {
        try listingChildrenRequest(account: account, serverUrl: serverUrl).fetchRecords(db, logger: logger)
    }

    private func listingChildrenRequest(account: String, serverUrl: String) -> QueryInterfaceRequest<ItemMetadataRecord> {
        ItemMetadataRecord.filter(
            ItemMetadataRecord.Columns.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue
                && ItemMetadataRecord.hasServerUrl(equalTo: Self.trimListingUrl(serverUrl), includingDescendants: false)
                && ItemMetadataRecord.Columns.account == account
                && ItemMetadataRecord.Columns.uploaded == true
        )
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

    enum UploadReconciliationError: Error {
        case awaitingListing
        case versionConflict
    }

    func beginContentUpload(
        ocId: String,
        destinationURL: String,
        baseVersion: Data,
        allowsFirstSyncUpload: Bool = false,
        replacingVerificationSession: String? = nil,
        conflictCopyAttempt: (verifiedDigest: String, localDigest: String)? = nil
    ) throws -> SendableItemMetadata? {
        try write(durability: .full) { db in
            guard var item = try itemMetadata(ocId: ocId, in: db), !item.deleted else { return nil }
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
    func markConflictCopyDestinationStarted(ocId: String, stagingSession: String, destinationURL: String) throws -> String {
        try write(durability: .full) { db in
            guard var item = try itemMetadata(ocId: ocId, in: db),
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

    func checkMoveBeforeContentUpload(
        _ metadata: SendableItemMetadata,
        baseVersion: Data,
        allowsFirstSyncUpload: Bool
    ) throws {
        try writer.read { db in
            guard let item = try itemMetadata(ocId: metadata.ocId, in: db), !item.deleted else {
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

    func discardPendingConflictCopyWhileModifying(ocId: String) throws {
        try write(durability: .full) { db in
            guard var item = try itemMetadata(ocId: ocId, in: db),
                  item.isPendingConflictCopy
            else { throw NSFileProviderError(.cannotSynchronize) }
            try item.updateChanges(db) {
                $0.deleted = true
                $0.session = nil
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
        existingLocationOnly: Bool = false,
        isCancelled: @Sendable @escaping () -> Bool
    ) async throws -> (metadata: SendableItemMetadata, changes: ChangeSet) {
        // GRDB's async writer handles Swift task cancellation while waiting for the writer.
        try await writer.writeWithoutTransaction { db in
            var prepared: (metadata: SendableItemMetadata, changes: ChangeSet)?
            do {
                return try self.writeTransaction(in: db, durability: .full) { db in
                    guard !isCancelled() else { throw CancellationError() }

                    if try self.pendingUploadOccupyingLocation(of: received, in: db) != nil {
                        throw NKError.staleRemoteRead
                    }
                    let existing = try self.itemMetadata(ocId: received.ocId, in: db)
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

    /// A target read can add a missing parent, but cannot establish a directory move or replace a local occupant.
    func persistRecoveredParentDirectory(
        _ directory: SendableItemMetadata,
        isCancelled: @Sendable @escaping () -> Bool
    ) async throws -> SendableItemMetadata {
        try await writer.writeWithoutTransaction { db in
            try self.writeTransaction(in: db, durability: .full) { db in
                guard !isCancelled() else { throw CancellationError() }

                let columns = ItemMetadataRecord.Columns.self
                let occupied = try !ItemMetadataRecord
                    .filter(
                        columns.account == directory.account
                            && columns.deleted == false
                            && columns.ocId != directory.ocId
                            && ItemMetadataRecord.hasLocation(serverUrl: directory.serverUrl, fileName: directory.fileName)
                    )
                    .isEmpty(db)
                guard !occupied else { throw NKError.staleRemoteRead }

                if let existing = try self.itemMetadata(ocId: directory.ocId, in: db) {
                    guard existing.directory,
                          !existing.deleted,
                          existing.hasSameLocation(as: directory)
                    else { throw NKError.staleRemoteRead }
                    return existing.metadata
                }

                var recovered = directory
                recovered.keepDownloaded = try self.inheritedKeepDownloaded(for: recovered, in: db)
                try ItemMetadataRecord(recovered).upsertRow(db)
                guard !isCancelled() else { throw CancellationError() }
                return recovered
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

    /// Stores a page and its optional target in one transaction, preserving local metadata.
    /// Returns the metadata for the children after commit, or `nil` if the transaction fails.
    ///
    /// `cachedSince` is when the server listed the result set the page is cut from. A child whose row was stored after it is newer than the page: the row stays as it is and is returned as stored, unless it is a tombstone, which is left out.
    func persistPaginatedMetadata(
        target: SendableItemMetadata?,
        children: [SendableItemMetadata],
        cachedSince: Date? = nil,
        readStartedAt: Date? = nil,
        confirmedMounts: [String: Set<String>] = [:],
        expectedDirectory: (ocId: String, path: String)? = nil,
        isCancelled: @Sendable @escaping () -> Bool = { false },
        noteDeferredChange: () -> Void = {}
    ) -> [SendableItemMetadata]? {
        var currentItem: SendableItemMetadata?
        var deferred = false
        do {
            let saved = try write(durability: .relaxed) { db in
                guard !isCancelled() else { throw CancellationError() }
                if let expectedDirectory {
                    let verifiedFirstTarget = target?.directory == true && target?.ocId == expectedDirectory.ocId
                    try checkLiveListingDirectory(
                        ocId: expectedDirectory.ocId,
                        path: expectedDirectory.path,
                        allowingTombstoneAtReadStart: verifiedFirstTarget ? readStartedAt : nil,
                        in: db
                    )
                }
                let serverUrl = target?.remotePath() ?? children.first?.serverUrl ?? account.davFilesUrl
                let observations = target.map { [$0] + children } ?? children
                let alternatePaths = try alternateMountPaths(
                    in: [(serverUrl, observations, readStartedAt)],
                    confirmedMounts: confirmedMounts,
                    account: account.ncKitAccount,
                    in: db
                )
                let remainingChildren = children.filter { !alternatePaths.contains($0.remotePath()) }
                // Defer both sightings if the same identifier still has two possible locations.
                let ambiguous = Dictionary(grouping: remainingChildren, by: \.ocId).values.contains { sightings in
                    Set(sightings.map { $0.remotePath() }).count > 1
                }
                guard !ambiguous else { throw NKError.staleRemoteRead }
                let claimedCopyIds = try claimedConflictCopyOcIds(account: account.ncKitAccount, in: db)
                if let target {
                    guard try pendingUploadOccupyingLocation(of: target, in: db) == nil else { throw NKError.staleRemoteRead }
                    currentItem = target
                    _ = try addItemMetadataPreservingLocalState(
                        target,
                        isTargetDirectory: target.directory,
                        readStartedAt: readStartedAt,
                        in: db
                    )
                }

                let savedChildren = try remainingChildren.compactMap { child -> SendableItemMetadata? in
                    currentItem = child
                    if let owner = try pendingUploadOccupyingLocation(of: child, in: db) {
                        deferred = true
                        return owner.metadata
                    }
                    if claimedCopyIds.contains(child.ocId), try itemMetadata(ocId: child.ocId, in: db)?.deleted != false {
                        deferred = true
                        return nil
                    }
                    return try addItemMetadataPreservingLocalState(
                        child,
                        cachedSince: cachedSince,
                        readStartedAt: readStartedAt,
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
    private func addItemMetadataPreservingLocalState(
        _ metadata: SendableItemMetadata,
        isTargetDirectory: Bool = false,
        cachedSince: Date? = nil,
        readStartedAt: Date?,
        noteDeferredChange: () -> Void = {},
        in db: Database
    ) throws -> SendableItemMetadata? {
        var toWrite = metadata
        var unchangedSince: Int64?

        if let existing = try itemMetadata(ocId: metadata.ocId, in: db) {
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
                if let refreshed = try reconcileRejectedUpload(
                    existing,
                    to: metadata,
                    keepExistingDownloadState: true,
                    readStartedAt: readStartedAt,
                    in: db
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
