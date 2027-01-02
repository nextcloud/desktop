//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import NextcloudFileProviderXPC
import NextcloudKit
import OSLog

///
/// The file provider replicated extension implementation.
///
/// `public` so the runtime can locate this principal class via the package's module name
/// (referenced from `Info.plist`'s `NSExtensionPrincipalClass`).
///
@objc public final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, @unchecked Sendable {
    ///
    /// The file provider domain managed by this file provider extension implementation.
    ///
    let domain: NSFileProviderDomain

    ///
    /// The password of the account, cached for when the main app cannot hand it over.
    ///
    let keychain: Keychain
    let log: any FileProviderLogging
    let logger: FileProviderLogger

    ///
    /// The file provider manager for the domain managed by this extension implementation.
    ///
    let manager: NSFileProviderManager?
    let createUploadJournalCleanup: CreateUploadJournalCleanup

    ///
    /// Observation of the process-global `blockSync` user default, used only to notice when synchronization is unblocked.
    ///
    /// See ``observeBlockSync()`` for why the gates do not depend on this.
    ///
    var blockSyncObservation: NSKeyValueObservation?

    // MARK: XPC

    ///
    /// The remote object proxy to interact with the app.
    ///
    /// This is updated by the `NSXPCListenerDelegate` implementation.
    ///
    var app: (any AppProtocol)?

    ///
    /// Connections established by the `NSXPCListenerDelegate` extension on this type.
    ///
    /// Shared by all instances in the process, so a new instance can close those of the one it replaces.
    ///
    static let connections = OSAllocatedUnfairLock(uncheckedState: [NSFileProviderDomainIdentifier: Set<NSXPCConnection>]())

    public var listener = NSXPCListener.anonymous()
    public let serviceName = NSFileProviderServiceName("com.nextcloud.desktopclient.ClientCommunicationService")

    ///
    /// NextcloudKit instance used by this file provider extension object.
    ///
    let ncKit: NextcloudKit
    private let databaseDirectory: URL?
    private let makeDAVValidationSession: (NextcloudKit, Account, String) -> String
    var thumbnailFetcher = NextcloudFileProviderKit.fetchThumbnails

    var ncAccount: Account?
    var dbManager: FilesDatabaseManager?
    var ignoredFiles: IgnoredFilesMatcher?
    lazy var ncKitBackground = NKBackground(nkCommonInstance: ncKit.nkCommonInstance)

    var syncActions = Set<UUID>()
    var errorActions = Set<UUID>()
    private var lastBatchFailed = false
    var actionsLock = NSLock()

    // Serialization state for `setupDomainAccount(…)`. See the method for details.
    private let setupLock = NSLock()
    private var pendingAccount: Account?
    private var setupChain: Task<Void, Never> = Task {}

    ///
    /// Incremented by ``removeAccount()``, so setups queued or running before it neither store nor publish their account.
    ///
    private(set) var setupGeneration = 0

    // Waiters parked in `awaitAccount(…)` until `ncAccount` and `dbManager` are published.
    let accountReadyLock = NSLock()
    private(set) var accountReadyWaiters = [UUID: CheckedContinuation<Void, Never>]()

    /// Whether or not we are going to recursively scan new folders when they are discovered.
    /// Apple's recommendation is that we should always scan the file hierarchy fully.
    /// This does lead to long load times when a file provider domain is initially configured.
    /// We can instead do a fast enumeration where we only scan folders as the user navigates through
    /// them, thereby avoiding this issue; the trade-off is that we will be unable to detect
    /// materialized file moves to unexplored folders, therefore deleting the item when we could have
    /// just moved it instead.
    ///
    /// Since it's not desirable to cancel a long recursive enumeration half-way through, we do the
    /// fast enumeration by default. We prompt the user on the client side to run a proper, full
    /// enumeration if they want for safety.
    var config: FileProviderDomainDefaults

    /// NextcloudKit's logger is configured once per process. Its configuration is not thread-safe, and a process hosts one extension per domain, so instances created concurrently, as the tests do, must not configure it again. The static initialiser runs once, before the first instance logs through it.
    private static let nextcloudKitLoggingConfiguration: Void = {
        #if DEBUG
            NKLogFileManager.configure(logLevel: .verbose)
        #else
            NKLogFileManager.configure(logLevel: .normal)
        #endif
    }()

    public required convenience init(domain: NSFileProviderDomain) {
        // The containing application must create a domain using
        // `NSFileProviderManager.add(_:, completionHandler:)`. The system will then launch the
        // application extension process, call `FileProviderExtension.init(domain:)` to instantiate
        // the extension for that domain, and call methods on the instance.
        self.init(domain: domain, ncKit: .shared)
    }

    init(
        domain: NSFileProviderDomain,
        ncKit: NextcloudKit,
        databaseDirectory: URL? = nil,
        globalDefaults: UserDefaults = .standard,
        makeDAVValidationSession: @escaping (NextcloudKit, Account, String) -> String = {
            $0.makeDAVValidationSession(account: $1, userAgent: $2)
        }
    ) {
        self.domain = domain
        let manager = NSFileProviderManager(for: domain)
        self.manager = manager
        createUploadJournalCleanup = CreateUploadJournalCleanup { completion in
            guard let manager else {
                completion(NSFileProviderError(.serverUnreachable))
                return
            }
            manager.waitForChanges(below: .rootContainer, completionHandler: completion)
        }

        // Set up logging.
        log = FileProviderLog(fileProviderDomainIdentifier: domain.identifier)
        logger = FileProviderLogger(category: "FileProviderExtension", log: log)
        config = FileProviderDomainDefaults(identifier: domain.identifier, log: log, globalDefaults: globalDefaults)
        logger.debug("Initializing with domain identifier.", [.domain: domain.identifier.rawValue])

        // Set up NextcloudKit.
        self.ncKit = ncKit
        self.databaseDirectory = databaseDirectory
        self.makeDAVValidationSession = makeDAVValidationSession
        _ = Self.nextcloudKitLoggingConfiguration
        logger.info("NextcloudKit logging configured.", [.url: NKLogFileManager.shared.currentLogFileURL()])
        keychain = Keychain(domain: domain, log: log)
        super.init()
        observeBlockSync()

        // The app reconnects once its connection is closed. Closing it in `invalidate()` would make the app wake the extension again right away.
        let staleConnections = Self.connections.withLockUnchecked { $0.removeValue(forKey: domain.identifier) }
        staleConnections?.forEach { $0.invalidate() }
    }

    public func invalidate() {
        logger.debug("File provider extension process is being invalidated.")
        createUploadJournalCleanup.invalidate()
        blockSyncObservation?.invalidate()
        blockSyncObservation = nil
        // The running drain nudges through this instance's manager and database, so it stops; what is still pending waits for the next enqueue's drain.
        AncestorRefreshCoalescer.shared(for: domain.identifier).cancel()
        dbManager?.checkpointForShutdown()
    }

    func insertSyncAction(_ actionId: UUID) {
        logger.debug("Inserting synchronization action.", [.item: actionId])

        actionsLock.lock()
        let oldActions = syncActions
        syncActions.insert(actionId)
        actionsLock.unlock()
        updatedSyncStateReporting(oldActions: oldActions)
    }

    func insertErrorAction(_ actionId: UUID) {
        logger.debug("Inserting error action.", [.item: actionId])

        actionsLock.lock()
        let oldActions = syncActions
        syncActions.remove(actionId)
        errorActions.insert(actionId)
        recordBatchOutcomeIfFinished(oldActions: oldActions)
        actionsLock.unlock()
        updatedSyncStateReporting(oldActions: oldActions)
    }

    func removeSyncAction(_ actionId: UUID) {
        logger.debug("Removing synchronization action.", [.item: actionId])

        actionsLock.lock()
        let oldActions = syncActions
        syncActions.remove(actionId)
        errorActions.remove(actionId)
        recordBatchOutcomeIfFinished(oldActions: oldActions)
        actionsLock.unlock()
        updatedSyncStateReporting(oldActions: oldActions)
    }

    /// Called with actionsLock held so the next batch starts with no pending errors.
    private func recordBatchOutcomeIfFinished(oldActions: Set<UUID>) {
        guard !oldActions.isEmpty, syncActions.isEmpty else { return }
        lastBatchFailed = !errorActions.isEmpty
        errorActions.removeAll()
    }

    func completeSyncAction(_ actionId: UUID, error: Error?) {
        if error == nil || (error as? CocoaError)?.code == .userCancelled {
            removeSyncAction(actionId)
        } else {
            insertErrorAction(actionId)
            signalEnumerator(completionHandler: { _ in })
        }
    }

    /// File Provider waits for an explicit resolution signal after a mutation returns cannotSynchronize.
    private static let unresolvedParentMutationError = CocoaError(
        .xpcConnectionReplyInvalid,
        userInfo: [NSUnderlyingErrorKey: NSFileProviderError(.cannotSynchronize) as NSError]
    )

    // MARK: - NSFileProviderReplicatedExtension protocol methods

    public func item(for identifier: NSFileProviderItemIdentifier, request _: NSFileProviderRequest, completionHandler: @Sendable @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        logger.debug("Received request for item.", [.item: identifier])

        let progress = Progress(totalUnitCount: 1)

        Task {
            // Same startup race as `fetchContents`, where answering `notAuthenticated` would
            // make the framework treat the item as unreachable rather than not-ready-yet.
            let ncAccount: Account

            do {
                ncAccount = try await awaitAccount()
            } catch {
                logger.error("Not fetching item because account was never set up.", [.item: identifier])
                completionHandler(nil, NSFileProviderError(.notAuthenticated))
                return
            }

            guard let dbManager else {
                logger.debug("Not fetching item because database is unavailable.", [.item: identifier])
                completionHandler(nil, NSFileProviderError(.notAuthenticated))
                return
            }

            do {
                let item = try await Item.resolveStoredItem(
                    identifier: identifier,
                    account: ncAccount,
                    remoteInterface: ncKit,
                    dbManager: dbManager,
                    includeDeleted: false,
                    log: log
                )
                progress.completedUnitCount = 1
                completionHandler(item, nil)
            } catch {
                completionHandler(nil, error)
            }
        }

        return progress
    }

    public func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?, request _: NSFileProviderRequest, completionHandler: @Sendable @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        guard !blockSync else {
            logger.info("Not fetching contents of item because synchronization is blocked.", [.item: itemIdentifier])
            completionHandler(nil, nil, NSFileProviderError(.serverUnreachable))

            return Progress()
        }

        let actionId = UUID()
        insertSyncAction(actionId)
        logger.debug("Received request to fetch contents of item.", [.item: itemIdentifier])

        guard requestedVersion == nil else {
            // TODO: Add proper support for file versioning
            logger.error("Can't return contents for a specific version as this is not supported.", [.item: itemIdentifier])
            insertErrorAction(actionId)
            completionHandler(
                nil,
                nil,
                NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError)
            )
            return Progress()
        }

        let progress = Progress()

        Task {
            let (localUrl, updatedItem, error) = await NetworkOperationCancellation(log: log).run(progress: progress) { cancellation in
                await self.performFetchContents(for: itemIdentifier, progress: progress, cancellation: cancellation, actionId: actionId)
            }
            completionHandler(localUrl, updatedItem, error)
        }

        return progress
    }

    private func performFetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        progress: Progress,
        cancellation: NetworkOperationCancellation,
        actionId: UUID
    ) async -> (URL?, Item?, Error?) {
        guard !cancellation.isCancelled else {
            removeSyncAction(actionId)
            return (nil, nil, CocoaError(.userCancelled))
        }
        // Wait for the account rather than failing outright: the system starts this process and
        // begins requesting content before the main app has handed the account over, and a
        // rejected fetch is a download the framework may never ask for again.
        let ncAccount: Account
        do {
            ncAccount = try await awaitAccount()
        } catch {
            if cancellation.isCancelled {
                removeSyncAction(actionId)
                return (nil, nil, CocoaError(.userCancelled))
            }
            logger.error("Not fetching contents for item because account was never set up.", [.item: itemIdentifier])
            insertErrorAction(actionId)
            return (nil, nil, NSFileProviderError(.notAuthenticated))
        }

        guard !cancellation.isCancelled else {
            removeSyncAction(actionId)
            return (nil, nil, CocoaError(.userCancelled))
        }
        guard let dbManager else {
            logger.debug("Not fetching contents for item because database is unavailable.", [.item: itemIdentifier])
            insertErrorAction(actionId)
            return (nil, nil, NSFileProviderError(.notAuthenticated))
        }

        let item: Item
        do {
            item = try await Item.resolveStoredItem(
                identifier: itemIdentifier,
                account: ncAccount,
                remoteInterface: ncKit,
                dbManager: dbManager,
                taskHandler: { cancellation.register(task: $0) },
                isCancelled: { cancellation.isCancelled },
                log: log
            )
        } catch {
            if cancellation.isCancelled {
                removeSyncAction(actionId)
                return (nil, nil, CocoaError(.userCancelled))
            }
            logger.error("Could not resolve the item for content fetch.", [.item: itemIdentifier, .error: error])
            insertErrorAction(actionId)
            return (nil, nil, error)
        }
        guard !cancellation.isCancelled else {
            removeSyncAction(actionId)
            return (nil, nil, CocoaError(.userCancelled))
        }

        let result = await item.performFetchContents(domain: domain, progress: progress, dbManager: dbManager, cancellation: cancellation)
        removeSyncAction(actionId)
        return result
    }

    public func createItem(
        basedOn itemTemplate: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @Sendable @escaping (
            NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?
        ) -> Void
    ) -> Progress {
        guard !blockSync else {
            logger.info("Not creating item because synchronization is blocked.", [.item: itemTemplate.itemIdentifier, .name: itemTemplate.filename])
            completionHandler(itemTemplate, [], false, NSFileProviderError(.serverUnreachable))

            return Progress()
        }

        let actionId = UUID()
        insertSyncAction(actionId)
        logger.debug("Received request to create item.", [.item: itemTemplate.itemIdentifier, .name: itemTemplate.filename])

        guard let ncAccount else {
            logger.debug("Not creating item because account is not set up yet.", [.item: itemTemplate.itemIdentifier])
            insertErrorAction(actionId)
            completionHandler(itemTemplate, [], false, NSFileProviderError(.notAuthenticated))
            return Progress()
        }

        guard let ignoredFiles else {
            logger.debug("Not creating item because ignore list not set up yet.", [.item: itemTemplate.itemIdentifier])
            insertErrorAction(actionId)
            completionHandler(itemTemplate, [], false, NSFileProviderError(.notAuthenticated))
            return Progress()
        }

        guard let dbManager else {
            logger.debug("Not creating item because database is unavailable.", [.item: itemTemplate.itemIdentifier])
            insertErrorAction(actionId)
            completionHandler(itemTemplate, [], false, NSFileProviderError(.notAuthenticated))
            return Progress()
        }

        // Keep new items trashed before upload local. Reimports and deletion conflicts can have a remote identity.
        if itemTemplate.parentItemIdentifier == .trashContainer, options.isEmpty {
            removeSyncAction(actionId)
            completionHandler(itemTemplate, [], false, NSFileProviderError(.excludedFromSync))
            return Progress()
        }

        let progress = Progress()
        createUploadJournalCleanup.createStarted()
        Task {
            defer { createUploadJournalCleanup.createFinished() }
            let (item, error) = await Item.create(
                basedOn: itemTemplate,
                fields: fields,
                contents: url,
                request: request,
                domain: self.domain,
                account: ncAccount,
                remoteInterface: ncKit,
                ignoredFiles: ignoredFiles,
                progress: progress,
                dbManager: dbManager,
                appProxy: app,
                log: log
            )

            if let fileProviderError = error as? NSFileProviderError, fileProviderError.code == .excludedFromSync {
                removeSyncAction(actionId)
            } else {
                completeSyncAction(actionId, error: error)
            }

            logger.debug("Calling item creation completion handler.", [.item: item?.itemIdentifier, .name: item?.filename, .error: error])

            await MainActor.run {
                completionHandler(
                    item ?? itemTemplate,
                    NSFileProviderItemFields(),
                    false,
                    error
                )
                Self.markReported(item, error: error, dbManager: dbManager)
            }
        }
        return progress
    }

    public func modifyItem(
        _ item: NSFileProviderItem,
        baseVersion: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @Sendable @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        // An item was modified on disk, process the item's modification
        // TODO: Handle finder things like tags, other possible item changed fields
        guard !blockSync else {
            logger.info("Not modifying item because synchronization is blocked.", [.item: item.itemIdentifier])
            completionHandler(item, [], false, NSFileProviderError(.serverUnreachable))

            return Progress()
        }

        let actionId = UUID()
        insertSyncAction(actionId)

        let identifier = item.itemIdentifier
        logger.debug("Received request to modify item.", [.item: item.itemIdentifier])

        guard let ncAccount else {
            logger.debug("Not modifying item because account not set up yet.", [.item: identifier])
            insertErrorAction(actionId)
            completionHandler(item, [], false, NSFileProviderError(.notAuthenticated))
            return Progress()
        }

        guard let ignoredFiles else {
            logger.debug("Not modifying item because ignore list not set up yet.", [.item: identifier])
            insertErrorAction(actionId)
            completionHandler(item, [], false, NSFileProviderError(.notAuthenticated))
            return Progress()
        }

        guard let dbManager else {
            logger.debug("Not modifying item because the database is unavailable.")
            insertErrorAction(actionId)
            completionHandler(item, [], false, NSFileProviderError(.notAuthenticated))
            return Progress()
        }

        let progress = Progress()

        Task {
            let existingItem: Item
            do {
                existingItem = try await Item.resolveStoredItem(
                    identifier: identifier,
                    account: ncAccount,
                    remoteInterface: ncKit,
                    dbManager: dbManager,
                    unresolvedParentError: Self.unresolvedParentMutationError,
                    log: log
                )
            } catch {
                logger.error("Could not resolve the item for modification.", [.item: identifier, .error: error])
                insertErrorAction(actionId)
                completionHandler(item, [], false, error)
                return
            }

            let (modifiedItem, error) = await existingItem.modify(
                itemTarget: item,
                baseVersion: baseVersion,
                changedFields: changedFields,
                contents: newContents,
                options: options,
                request: request,
                ignoredFiles: ignoredFiles,
                domain: domain,
                progress: progress,
                dbManager: dbManager,
                appProxy: app
            )

            completeSyncAction(actionId, error: error)

            let stillPendingFields = Self.pendingConflictCopyLocationFields(
                changedFields: changedFields,
                requestedItem: item,
                previousItem: existingItem,
                modifiedItem: modifiedItem,
                error: error
            )
            logger.debug("Calling item modification completion handler.", [.item: item.itemIdentifier, .name: item.filename, .error: error])
            await MainActor.run {
                completionHandler(modifiedItem ?? item, stillPendingFields, false, error)
                Self.markReported(modifiedItem, error: error, dbManager: dbManager)
            }
            if error == nil,
               existingItem.metadata.isPendingConflictCopy,
               let modifiedItem,
               modifiedItem.itemIdentifier != identifier
            {
                existingItem.signalUploadReconciliation(for: domain)
            }
        }

        return progress
    }

    /// Tell File Provider which location changes are still pending after a conflict copy uploads.
    ///
    /// - Parameters:
    ///   - changedFields: The fields File Provider requested to modify.
    ///   - requestedItem: The target filename and parent supplied by File Provider.
    ///   - previousItem: The item before modification, used to identify a pending conflict copy.
    ///   - modifiedItem: The resulting item with the location the upload confirmed.
    ///   - error: The modification error, if any.
    /// - Returns: Requested filename or parent changes that differ from the successful result. An
    ///   empty set indicates that no conflict-copy location fields need to be reported as pending.
    static func pendingConflictCopyLocationFields(
        changedFields: NSFileProviderItemFields,
        requestedItem: NSFileProviderItem,
        previousItem: Item,
        modifiedItem: Item?,
        error: Error?
    ) -> NSFileProviderItemFields {
        guard error == nil, previousItem.metadata.isPendingConflictCopy, let modifiedItem else { return [] }
        var pending: NSFileProviderItemFields = []
        if changedFields.contains(.filename), requestedItem.filename != modifiedItem.filename {
            pending.insert(.filename)
        }
        if changedFields.contains(.parentItemIdentifier), requestedItem.parentItemIdentifier != modifiedItem.parentItemIdentifier {
            pending.insert(.parentItemIdentifier)
        }
        return pending
    }

    public func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion _: NSFileProviderItemVersion,
        options _: NSFileProviderDeleteItemOptions = [],
        request _: NSFileProviderRequest,
        completionHandler: @Sendable @escaping (Error?) -> Void
    ) -> Progress {
        guard !blockSync else {
            logger.info("Not deleting item because synchronization is blocked.", [.item: identifier])
            completionHandler(NSFileProviderError(.serverUnreachable))

            return Progress()
        }

        let actionId = UUID()
        insertSyncAction(actionId)

        logger.debug("Received request to delete item.", [.item: identifier])

        guard let ncAccount else {
            logger.debug("Not deleting item because account is not set up yet.", [.item: identifier])
            insertErrorAction(actionId)
            completionHandler(NSFileProviderError(.notAuthenticated))
            return Progress()
        }

        guard let ignoredFiles else {
            logger.debug("Not deleting item because ignore list not received.", [.item: identifier])
            insertErrorAction(actionId)
            completionHandler(NSFileProviderError(.notAuthenticated))
            return Progress()
        }

        guard let dbManager else {
            logger.debug("Not deleting item because database unavailable.", [.item: identifier])
            insertErrorAction(actionId)
            completionHandler(NSFileProviderError(.notAuthenticated))
            return Progress()
        }

        let progress = Progress(totalUnitCount: 1)
        Task {
            let item: Item
            do {
                item = try await Item.resolveStoredItem(
                    identifier: identifier,
                    account: ncAccount,
                    remoteInterface: ncKit,
                    dbManager: dbManager,
                    unresolvedParentError: Self.unresolvedParentMutationError,
                    log: log
                )
            } catch {
                // NSFileProviderReplicatedExtension.h: deleting an item unknown to the extension should report a success.
                if (error as? NSFileProviderError)?.code == .noSuchItem, !identifier.rawValue.isEmpty, dbManager.isItemUnknown(identifier) {
                    logger.info("Item to delete is unknown, reporting success.", [.item: identifier])
                    removeSyncAction(actionId)
                    progress.completedUnitCount = 1
                    completionHandler(nil)
                    return
                }

                logger.error("Could not resolve the item for deletion.", [.item: identifier, .error: error])
                insertErrorAction(actionId)
                completionHandler(error)
                return
            }

            logger.debug("Found item for identifier.", [.item: identifier, .name: item.filename])
            let error = await item.delete(
                domain: domain,
                progress: progress,
                ignoredFiles: ignoredFiles,
                dbManager: dbManager,
                changeNotifier: self
            )

            if error != nil {
                insertErrorAction(actionId)
                signalEnumerator(completionHandler: { _ in })
            } else {
                removeSyncAction(actionId)
            }

            progress.completedUnitCount = 1
            logger.debug("Calling item deletion completion handler.", [.item: identifier, .name: item.filename, .error: error])
            completionHandler(error)
        }
        return progress
    }

    public func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier, request _: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        logger.debug("System requested enumerator.", [.item: containerItemIdentifier])

        // Refusing here is what stops remote changes arriving: the app discovers them and signals the working set, but the signal carries no data and reaches this extension as a request for an enumerator, so declining it declines both the push and the polling path.
        //
        // It has to be an error rather than an enumerator which reports nothing. An empty but successful enumeration tells the framework that the container is empty, which for a replicated extension is an instruction to delete every child of it from disk. Failing loses nothing; succeeding emptily loses the user's files.
        guard !blockSync else {
            logger.info("Not providing enumerator for item because synchronization is blocked.", [.item: containerItemIdentifier])
            throw NSFileProviderError(.serverUnreachable)
        }

        guard let ncAccount else {
            logger.debug("Not providing enumerator for item because account is not set up yet.", [.item: containerItemIdentifier])
            throw NSFileProviderError(.notAuthenticated)
        }

        guard let dbManager else {
            logger.debug("Not providing enumerator for item because database is unavailable.", [.item: containerItemIdentifier])
            throw NSFileProviderError(.notAuthenticated)
        }

        return try Enumerator(
            enumeratedItemIdentifier: containerItemIdentifier,
            account: ncAccount,
            remoteInterface: ncKit,
            dbManager: dbManager,
            domain: domain,
            log: log
        )
    }

    public func materializedItemsDidChange(completionHandler: @escaping () -> Void) {
        guard let ncAccount else {
            logger.debug("Not purging stale local file metadatas because account not set up.")
            completionHandler()
            return
        }

        guard let dbManager else {
            logger.debug("Not purging stale local file metadatas because database is not available.")
            completionHandler()
            return
        }

        guard let manager else {
            logger.debug("Could not get file provider manager.")
            completionHandler()
            return
        }

        let materialisedEnumerator = manager.enumeratorForMaterializedItems()
        let materialisedObserver = MaterializedEnumerationObserver(account: ncAccount, dbManager: dbManager, log: log) { [weak self] materialized, evicted in
            // Ordinary fetches update the database before this enumeration runs (#10085).
            // A fetch that preserves pending upload recovery waits for this confirmation.
            let changed = materialized.union(evicted)
            if let self, !changed.isEmpty {
                refreshRemoveDownloadVisibility(forAncestorsOfFileOcIds: Set(changed.map(\.rawValue)), domain: domain.identifier, manager: manager, dbManager: dbManager, logger: logger)
            }
            completionHandler()
        }
        materialisedObserver.enumerateItems(using: materialisedEnumerator)
    }

    // MARK: - Helper functions

    func signalEnumerator(completionHandler: @Sendable @escaping (_ error: Error?) -> Void) {
        guard let manager else {
            logger.error("Cannot get file provider manager for domain. Cannot signal enumerator.")
            return
        }

        manager.signalEnumerator(for: .workingSet, completionHandler: completionHandler)
    }

    private func signalEnumeratorAfterAccountSetup() {
        guard let manager else {
            logger.error("Could not get manager for domain. Cannot signal enumerator after account setup.")
            return
        }

        assert(ncAccount != nil)

        manager.signalErrorResolved(NSFileProviderError(.notAuthenticated)) { error in
            if error != nil {
                self.logger.error("Cannot resolve .notAuthenticated error.", [.error: error?.localizedDescription])
            }
        }

        logger.debug("Signalling enumerators.")
        notifyChange()

        // Also nudge the root container so its enumerator's `enumerateChanges(for:from:)` is
        // invoked shortly after the extension starts. Best-effort: when no enumerator is
        // active for the root container at signal time, the framework debounces the signal
        // and the call is effectively a no-op. The reliable refresh of cached
        // `NSFileProviderItem` snapshots after an extension version bump happens via
        // ``refreshFrameworkCacheIfExtensionVersionChanged`` below; this signal just shortens
        // the path on launches where Finder is already actively viewing the root.
        manager.signalEnumerator(for: .rootContainer) { error in
            if error != nil {
                self.logger.error("Failed to signal root container enumerator after account setup.", [.error: error?.localizedDescription])
            }
        }

        refreshFrameworkCacheIfExtensionVersionChanged()
    }

    ///
    /// On the first launch after the extension bundle's `CFBundleShortVersionString` changes, walk every non-deleted item in the database and call `NSFileProviderManager.requestModification(of: [.lastUsedDate], forItemWithIdentifier:)` for each.
    ///
    /// Each `requestModification` schedules a `modifyItem(…)` call from the framework into this extension. Our `modifyItem` builds a fresh ``Item`` from the database row and returns it via the completion handler — and the fresh `Item`'s ``Item/itemVersion`` carries a `metadataVersion` that embeds the current extension version (see ``Item/itemVersion``). The framework compares that against its cached `metadataVersion` (which was derived under the previous extension version), detects the mismatch, and writes the fresh snapshot — including the freshly computed `userInfo` keys, `contentPolicy`, `fileSystemFlags`, etc. — into its cache.
    ///
    /// Without this iteration, only items in the working set get their cached snapshots refreshed after a version bump (via the version-tagged sync anchor in ``Enumerator``). Placeholder children of containers Finder isn't actively enumerating — the bulk of items in a fresh sync — would otherwise keep their pre-upgrade snapshots until the user actively interacts with them. The same `requestModification(of: [.lastUsedDate], …)` nudge is used by ``Item/signalKeepDownloaded`` for individual keep-downloaded toggles.
    ///
    /// The current bundle version is persisted to ``FileProviderDomainDefaults/lastSeenExtensionVersion`` only after the iteration has finished issuing every nudge, so an interrupted launch redoes the work on the next start rather than skipping items.
    ///
    /// See nextcloud/desktop#10065.
    ///
    private func refreshFrameworkCacheIfExtensionVersionChanged() {
        guard let manager else {
            logger.error("Cannot refresh framework cache because the file provider manager is not available.")
            return
        }

        guard let dbManager else {
            logger.error("Cannot refresh framework cache because the database manager is not available.")
            return
        }

        guard let ncAccount else {
            logger.error("Cannot refresh framework cache because the account is not set up.")
            return
        }

        let bundle = Bundle(for: type(of: self))

        guard let currentVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String, currentVersion.isEmpty == false else {
            logger.error("Cannot refresh framework cache because the extension bundle has no CFBundleShortVersionString.")
            return
        }

        let lastSeenVersion = config.lastSeenExtensionVersion

        guard currentVersion != lastSeenVersion else {
            logger.debug("Extension version \"\(currentVersion)\" unchanged since last launch. Skipping framework cache refresh.")
            return
        }

        let items = dbManager
            .itemMetadatas(account: ncAccount.ncKitAccount)
            .filter { metadata in
                !metadata.deleted
                    && metadata.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue
                    && metadata.ocId != NSFileProviderItemIdentifier.trashContainer.rawValue
            }

        logger.info("Extension version changed from \"\(lastSeenVersion ?? "<nil>")\" to \"\(currentVersion)\". Requesting metadata refresh for \(items.count) item(s).")

        // Fire-and-forget: each `requestModification` returns quickly after scheduling the
        // framework's modifyItem call. Sequential awaits keep the request-queue throughput
        // predictable and avoid spawning one Swift `Task` per database row (which for large
        // synced sets would be wasteful even if the system-level queue would coalesce them).
        Task { [weak self] in
            guard let self else {
                return
            }

            for metadata in items {
                let identifier = NSFileProviderItemIdentifier(metadata.ocId)

                do {
                    try await manager.requestModification(of: [.lastUsedDate], forItemWithIdentifier: identifier)
                } catch {
                    logger.error("Failed to request modification on item for framework cache refresh after extension version bump.", [.item: identifier, .error: error.localizedDescription])
                }
            }

            // Persist the new version once every nudge has been issued — even if some of
            // them errored. The next launch under the same version will skip this work; the
            // small subset of items that errored will refresh through normal user-interaction
            // paths (item(for:), explicit enumeration) once Finder touches them, because the
            // `metadataVersion` comparison still detects the mismatch on those paths.
            config.lastSeenExtensionVersion = currentVersion
            logger.info("Framework cache refresh completed after extension version bump.", [.account: ncAccount])
        }
    }

    ///
    /// Concurrent invocations of this method are serialized: at most one `performSetup(…)` runs
    /// at a time. Duplicate invocations — by value equality on ``Account`` — received while a
    /// setup is already in flight (tracked via ``pendingAccount``) or already completed (tracked
    /// via ``ncAccount``) are dropped silently. This prevents concurrent XPC callers from each
    /// opening their own NextcloudKit session and spinning up their own `FilesDatabaseManager`
    /// (and hence their own database) for the same credentials.
    ///
    /// - Parameters:
    ///     - completionHandler: An optional completion handler which will be provided an error, if any occurred. Omitting this completion handler is fine, but you won't get notified of errors.
    ///
    @objc func setupDomainAccount(
        user: String,
        userId: String,
        serverUrl: String,
        password: String,
        userAgent: String = "Nextcloud-macOS/FileProviderExt",
        completionHandler: (@Sendable (NSError?) -> Void)? = nil
    ) {
        let account = Account(user: user, id: userId, serverUrl: serverUrl, password: password)

        logger.info("Setting up domain account for user: \(user), userId: \(userId), serverUrl: \(serverUrl), password: \(password.isEmpty ? "<empty>" : "<not-empty>"), ncKitAccount: \(account.ncKitAccount)")

        guard password.isEmpty == false else {
            logger.info("Cancelling domain account setup because \"password\" is an empty string.")
            completionHandler?(NSError(.missingAccountInformation))
            return
        }

        guard serverUrl.isEmpty == false else {
            logger.info("Cancelling domain account setup because \"serverUrl\" is an empty string.")
            completionHandler?(NSError(.missingAccountInformation))
            return
        }

        guard user.isEmpty == false else {
            logger.info("Cancelling domain account setup because \"user\" is an empty string.")
            completionHandler?(NSError(.missingAccountInformation))
            return
        }

        guard userId.isEmpty == false else {
            logger.info("Cancelling domain account setup because \"userId\" is an empty string.")
            completionHandler?(NSError(.missingAccountInformation))
            return
        }

        setupLock.lock()

        if account.preservingAccountKey(from: config) == ncAccount || account == pendingAccount {
            setupLock.unlock()
            logger.info("Cancelling domain account setup because of receiving the same account information repeatedly.")
            completionHandler?(nil)
            return
        }

        pendingAccount = account
        let previous = setupChain
        let generation = setupGeneration

        let next = Task { [weak self] in
            _ = await previous.value

            guard let self else {
                return
            }

            await performSetup(account: account, generation: generation, userAgent: userAgent, completionHandler: completionHandler)
            clearPendingAccount(matching: account)
        }

        setupChain = next
        setupLock.unlock()
    }

    ///
    /// Synchronous cleanup helper used by the ``setupChain`` continuation so the lock acquisition
    /// stays out of the surrounding asynchronous context. `NSLock.lock()` / `unlock()` are
    /// unavailable from async functions in Swift 6 because awaiting across them can deadlock the
    /// cooperative thread pool; doing the lock dance inside this synchronous method sidesteps the
    /// diagnostic without changing the semantics.
    ///
    private func clearPendingAccount(matching account: Account) {
        setupLock.lock()

        if pendingAccount == account {
            pendingAccount = nil
        }

        setupLock.unlock()
    }

    ///
    /// Store and publish the authenticated account, unless ``removeAccount()`` superseded its setup.
    ///
    func publishAccount(_ account: Account, generation: Int, userAgent: String) -> FileProviderErrorCode? {
        setupLock.lock()
        defer { setupLock.unlock() }

        guard generation == setupGeneration else {
            logger.info("Not publishing the authenticated account because it was removed meanwhile.")
            return .missingAccountInformation
        }

        // Two legacy domains can have the same login-derived key in the shared session store.
        if let session = ncKit.nkCommonInstance.nksessions.session(forAccount: account.ncKitAccount) {
            guard session.userId.utf8.elementsEqual(account.id.utf8),
                  session.urlBase.utf8.elementsEqual(account.serverUrl.utf8)
            else {
                logger.error("The active session belongs to a different DAV account.")
                return .invalidCredentials
            }
        }

        // A failed write keeps a published account in place, but must not leave the extension without any account.
        guard keychain.savePassword(account.password, for: account.username) || ncAccount == nil else {
            return .credentialStorageUnavailable
        }

        config.saveAccount(account)
        createUploadJournalCleanup.setDatabase(nil)
        ncKit.appendSession(account: account, userAgent: userAgent)
        ncAccount = account

        return nil
    }

    ///
    /// Forget the account and delete its stored password, superseding every setup queued or running until now.
    ///
    /// - Returns: `true` if no password of the domain is left in the keychain.
    ///
    @discardableResult
    func removeAccount() -> Bool {
        setupLock.lock()
        defer { setupLock.unlock() }

        setupGeneration += 1
        pendingAccount = nil
        ncAccount = nil
        createUploadJournalCleanup.setDatabase(nil)

        return keychain.deletePassword()
    }

    ///
    /// Runs the actual account setup work for one ``Account``.
    ///
    /// Must only be invoked from the ``setupChain`` serialization queue established by
    /// ``setupDomainAccount(user:userId:serverUrl:password:userAgent:completionHandler:)``.
    ///
    private func performSetup(
        account: Account,
        generation: Int,
        userAgent: String,
        completionHandler: (@Sendable (NSError?) -> Void)?
    ) async {
        guard setupLock.withLock({ generation == setupGeneration }) else {
            logger.info("Cancelling domain account setup because the account was removed meanwhile.")
            completionHandler?(NSError(.missingAccountInformation))
            return
        }

        let sessionKey = makeDAVValidationSession(ncKit, account, userAgent)
        defer { ncKit.removeDAVValidationSession(sessionKey) }

        var authAttemptState = AuthenticationAttemptResultState.connectionError // default

        // Retry a few times if we have a connection issue
        let options = NKRequestOptions(checkInterceptor: false)

        for authTimeout in AuthenticationTimeouts {
            authAttemptState = await ncKit.tryAuthenticationAttempt(
                account: account,
                sessionKey: sessionKey,
                options: options
            )

            guard authAttemptState == .connectionError else {
                break
            }

            logger.info("Authentication try timed out. Trying again soon.")
            try? await Task.sleep(nanoseconds: authTimeout)
        }

        switch authAttemptState {
            case .authenticationError:
                logger.error("Authentication failed due to bad credentials.")
                completionHandler?(NSError(.invalidCredentials))
                return
            case .connectionError:
                // Despite multiple connection attempts we are still getting connection issues.
                // Connection error should be provided
                logger.error("Authentication failed due to a connection error.")
                completionHandler?(NSError(.connection))
                return
            case .success:
                logger.info("Successfully authenticated.")
        }

        let account = account.preservingAccountKey(from: config)
        // Opening the database may import or migrate it, so it happens off the main actor.
        let databaseManager: FilesDatabaseManager

        do {
            databaseManager = try FilesDatabaseManager(
                account: account,
                databaseDirectory: databaseDirectory,
                fileProviderDomainIdentifier: domain.identifier,
                log: log
            )
        } catch {
            // Without its database the domain stays unavailable; every request keeps failing until a later setup succeeds.
            logger.fault("Could not open the metadata database. The domain is not set up.", [.error: error])
            completionHandler?(NSError(.databaseUnavailable))
            return
        }

        await MainActor.run {
            if let error = publishAccount(account, generation: generation, userAgent: userAgent) {
                completionHandler?(NSError(error))
                return
            }

            // TODO: Initial file creation does not persist item metadata until the upload succeeds.
            // If the extension restarts while that upload is still in progress, startup cleanup
            // cannot distinguish its chunks from an abandoned upload and may remove them.
            cleanupAbandonedChunkUploads(
                usingRemoteInterface: ncKit,
                dbManager: databaseManager,
                logger: logger
            )
            dbManager = databaseManager
            setupLock.withLock {
                if generation == setupGeneration {
                    createUploadJournalCleanup.setDatabase(databaseManager)
                }
            }

            ncKit.setup(groupIdentifier: Bundle.main.bundleIdentifier)
            signalAccountReady()
            completionHandler?(nil)
            signalEnumeratorAfterAccountSetup()
            createUploadJournalCleanup.schedule()
        }
    }

    ///
    /// The domain account, waiting up to `timeoutNanoseconds` for setup to publish it and its database.
    ///
    /// - Throws: `NSFileProviderError(.notAuthenticated)` when no account arrives within
    ///   `timeoutNanoseconds`, or `CancellationError` when the waiting task is cancelled.
    ///
    func awaitAccount(
        timeoutNanoseconds: UInt64 = 10_000_000_000,
        onWaiting: @Sendable () -> Void = {}
    ) async throws -> Account {
        try Task.checkCancellation()
        if let ncAccount, dbManager != nil {
            return ncAccount
        }

        let token = UUID()
        var timeoutTask: Task<Void, Never>?
        defer { timeoutTask?.cancel() }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                accountReadyLock.lock()
                accountReadyWaiters[token] = continuation
                accountReadyLock.unlock()

                // Setup may have finished between the check above and the enqueue.
                if (ncAccount != nil && dbManager != nil) || Task.isCancelled {
                    resumeAccountWaiter(token)
                    return
                }

                timeoutTask = Task { [weak self] in
                    do {
                        try await Task.sleep(nanoseconds: timeoutNanoseconds)
                    } catch {
                        return
                    }
                    self?.resumeAccountWaiter(token)
                }
                onWaiting()
            }
        } onCancel: {
            self.resumeAccountWaiter(token)
        }
        try Task.checkCancellation()

        // Read after the resume, not at the resume site: a timeout that races an account landing a
        // moment later should still hand back the account rather than fail the request.
        guard let account = ncAccount else {
            throw NSFileProviderError(.notAuthenticated)
        }

        return account
    }

    ///
    /// Resume one parked waiter, if it has not been resumed already.
    ///
    private func resumeAccountWaiter(_ token: UUID) {
        accountReadyLock.lock()
        let continuation = accountReadyWaiters.removeValue(forKey: token)
        accountReadyLock.unlock()
        continuation?.resume()
    }

    ///
    /// Release everything parked in ``awaitAccount(timeoutNanoseconds:)`` once setup has published
    /// ``ncAccount`` and ``dbManager``.
    ///
    func signalAccountReady() {
        accountReadyLock.lock()
        let waiters = accountReadyWaiters
        accountReadyWaiters.removeAll()
        accountReadyLock.unlock()

        if !waiters.isEmpty {
            logger.debug("Account is set up; releasing \(waiters.count) waiting request(s).")
        }

        for continuation in waiters.values {
            continuation.resume()
        }
    }

    func updatedSyncStateReporting(oldActions: Set<UUID>) {
        actionsLock.lock()

        guard oldActions.isEmpty != syncActions.isEmpty else {
            logger.debug("Cancelling synchronization state report due to lack of state change.")
            actionsLock.unlock()
            return
        }

        var argument: String?

        if oldActions.isEmpty, !syncActions.isEmpty {
            argument = "SYNC_STARTED"
        } else if !oldActions.isEmpty, syncActions.isEmpty {
            argument = lastBatchFailed ? "SYNC_FAILED" : "SYNC_FINISHED"
        }

        actionsLock.unlock()

        guard let argument else {
            logger.error("State argument is nil.")
            return
        }

        logger.debug("Reporting synchronization state.", [.name: argument])

        app?.reportSyncStatus(argument, forDomainIdentifier: domain.identifier.rawValue)
    }

    /// Reports the extension's current synchronization state to the app unconditionally.
    ///
    /// On reconnect, report active work or replay the last completed batch's outcome while idle.
    /// https://github.com/nextcloud/desktop/issues/10053.
    func reportCurrentSyncState() {
        actionsLock.lock()
        let syncing = !syncActions.isEmpty
        let failed = lastBatchFailed || !errorActions.isEmpty
        actionsLock.unlock()

        let argument = if syncing {
            "SYNC_STARTED"
        } else if failed {
            "SYNC_FAILED"
        } else {
            "SYNC_FINISHED"
        }

        logger.debug("Reporting current synchronization state on request.", [.name: argument])

        app?.reportSyncStatus(argument, forDomainIdentifier: domain.identifier.rawValue)
    }
}
