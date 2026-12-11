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
    /// The individual interr
    ///
    var connections = Set<NSXPCConnection>()

    public var listener = NSXPCListener.anonymous()
    public let serviceName = NSFileProviderServiceName("com.nextcloud.desktopclient.ClientCommunicationService")

    ///
    /// NextcloudKit instance used by this file provider extension object.
    ///
    let ncKit: NextcloudKit
    private let databaseDirectory: URL?
    private let makeDAVValidationSession: (NextcloudKit, Account, String) -> String
    private let saveAccountCredentials: (Keychain, Account, () throws -> String) throws -> String
    var thumbnailFetcher = NextcloudFileProviderKit.fetchThumbnails

    var ncAccount: Account? {
        currentSession()?.account
    }

    var dbManager: FilesDatabaseManager? {
        currentSession()?.dbManager
    }

    private var ignoreMatcher: IgnoredFilesMatcher?
    var ignoredFiles: IgnoredFilesMatcher? {
        get { setupLock.withLock { ignoreMatcher } }
        set { setupLock.withLock { ignoreMatcher = newValue } }
    }

    private var accountSession: AccountSyncSession?
    var syncSession: AccountSyncSession? {
        get { setupLock.withLock { accountSession } }
        set { setupLock.withLock { accountSession = newValue } }
    }

    func currentSession() -> AccountSyncSession? {
        syncSession
    }

    lazy var ncKitBackground = NKBackground(nkCommonInstance: ncKit.nkCommonInstance)

    var syncActions = Set<UUID>()
    var errorActions = Set<UUID>()
    var actionsLock = NSLock()

    private let setupLock = NSLock()
    private let accountValidationTimeout: Duration
    private struct AccountSetup {
        let id: UUID
        let account: Account
        let authoritative: Bool
        let lease: AccountSyncSession.Lease
        let task: Task<NSError?, Never>
    }

    private var pendingSetup: AccountSetup?
    private var retiringSession: AccountSyncSession?
    private var stopped = false
    private var invalidated = false
    private var generation = 0
    var setupGeneration: Int {
        setupLock.withLock { generation }
    }

    // Waiters parked in `awaitAccount(…)` until `ncAccount` is published.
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
        accountValidationTimeout: Duration = .seconds(20),
        makeDAVValidationSession: @escaping (NextcloudKit, Account, String) -> String = {
            $0.makeDAVValidationSession(account: $1, userAgent: $2)
        },
        saveAccountCredentials: @escaping (Keychain, Account, () throws -> String) throws -> String = { keychain, account, bind in
            try keychain.withSavedPassword(for: account.username, saving: {
                keychain.savePassword(account.password, for: account.username)
            }, perform: bind)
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
        self.accountValidationTimeout = accountValidationTimeout
        self.makeDAVValidationSession = makeDAVValidationSession
        self.saveAccountCredentials = saveAccountCredentials
        _ = Self.nextcloudKitLoggingConfiguration
        logger.info("NextcloudKit logging configured.", [.url: NKLogFileManager.shared.currentLogFileURL()])
        keychain = Keychain(domain: domain, log: log)
        super.init()
        observeBlockSync()
    }

    public func invalidate() {
        logger.debug("File provider extension process is being invalidated.")
        createUploadJournalCleanup.invalidate()
        blockSyncObservation?.invalidate()
        blockSyncObservation = nil
        // The running drain nudges through this instance's manager and database, so it stops; what is still pending waits for the next enqueue's drain.
        AncestorRefreshCoalescer.shared(for: domain.identifier).cancel()
        let session = setupLock.withLock {
            invalidated = true
            supersedeSetup()
            let session = accountSession
            accountSession = nil
            return session
        }
        if let session, let operation = session.begin() {
            session.close()
            session.ancestorRefreshCoalescer.cancel()
            session.dbManager.checkpointForShutdown()
            operation.finish()
        }
        signalAccountReady()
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
        actionsLock.unlock()
        updatedSyncStateReporting(oldActions: oldActions)
    }

    func removeSyncAction(_ actionId: UUID) {
        logger.debug("Removing synchronization action.", [.item: actionId])

        actionsLock.lock()
        let oldActions = syncActions
        syncActions.remove(actionId)
        errorActions.remove(actionId)
        actionsLock.unlock()
        updatedSyncStateReporting(oldActions: oldActions)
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
        let generation = setupGeneration
        Task {
            await NetworkOperationCancellation(log: log).run(progress: progress) { cancellation in
                var operation: AccountSyncSession.Operation?
                defer { operation?.finish() }
                do {
                    _ = try await self.awaitAccount(generation: generation)
                    guard let session = self.currentSession(),
                          self.setupGeneration == generation,
                          let admittedOperation = session.begin(cancellation: { cancellation.cancel(forSessionStop: true) })
                    else { throw NSFileProviderError(.serverUnreachable) }
                    operation = admittedOperation
                    let item = try await Item.resolveStoredItem(
                        identifier: identifier,
                        account: session.account,
                        remoteInterface: self.ncKit,
                        dbManager: session.dbManager,
                        includeDeleted: false,
                        taskHandler: { cancellation.register(task: $0) },
                        isCancelled: { cancellation.isCancelled },
                        log: self.log
                    )
                    try cancellation.checkCancellation()
                    progress.completedUnitCount = 1
                    completionHandler(item, nil)
                } catch {
                    let reportedError = cancellation.wasCancelledBySessionStop ? NSFileProviderError(.serverUnreachable) : error
                    completionHandler(nil, reportedError)
                }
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
        let generation = setupGeneration
        Task {
            await NetworkOperationCancellation(log: log).run(progress: progress) { cancellation in
                do {
                    _ = try await self.awaitAccount(generation: generation)
                    try cancellation.checkCancellation()
                    guard let session = self.currentSession(),
                          self.setupGeneration == generation,
                          let operation = session.begin(cancellation: { cancellation.cancel(forSessionStop: true) })
                    else { throw NSFileProviderError(.serverUnreachable) }
                    defer { operation.finish() }
                    let (url, item, error) = await self.performFetchContents(
                        for: itemIdentifier, progress: progress, cancellation: cancellation, actionId: actionId, session: session
                    )
                    if error != nil, cancellation.wasCancelledBySessionStop {
                        completionHandler(nil, nil, NSFileProviderError(.serverUnreachable))
                    } else {
                        completionHandler(url, item, error)
                    }
                } catch {
                    if cancellation.isCancelled {
                        self.removeSyncAction(actionId)
                        completionHandler(nil, nil, CocoaError(.userCancelled))
                    } else {
                        self.insertErrorAction(actionId)
                        completionHandler(nil, nil, error)
                    }
                }
            }
        }

        return progress
    }

    private func performFetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        progress: Progress,
        cancellation: NetworkOperationCancellation,
        actionId: UUID,
        session: AccountSyncSession
    ) async -> (URL?, Item?, Error?) {
        let ncAccount = session.account
        let dbManager = session.dbManager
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

        let result = await item.performFetchContents(
            domain: domain, progress: progress, dbManager: dbManager, cancellation: cancellation, accountSession: session
        )
        removeSyncAction(actionId)
        return result
    }

    public func createItem(
        basedOn itemTemplate: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options _: NSFileProviderCreateItemOptions = [],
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

        guard let session = currentSession(), let ignoredFiles, let operation = session.begin() else {
            insertErrorAction(actionId)
            completionHandler(itemTemplate, [], false, unavailableSessionError)
            return Progress()
        }
        let ncAccount = session.account
        let dbManager = session.dbManager

        let progress = Progress()
        createUploadJournalCleanup.createStarted()
        Task {
            defer { operation.finish() }
            defer { createUploadJournalCleanup.createFinished() }
            let (item, error) = await AccountSyncSession.$uploadSession.withValue(session) {
                await Item.create(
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
            }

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

        guard let session = currentSession(), let ignoredFiles, let operation = session.begin() else {
            insertErrorAction(actionId)
            completionHandler(item, [], false, unavailableSessionError)
            return Progress()
        }
        let ncAccount = session.account
        let dbManager = session.dbManager

        let progress = Progress()

        Task {
            defer { operation.finish() }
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

            let (modifiedItem, error) = await AccountSyncSession.$uploadSession.withValue(session) {
                await existingItem.modify(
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
            }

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

        guard let session = currentSession(), let ignoredFiles, let operation = session.begin() else {
            insertErrorAction(actionId)
            completionHandler(unavailableSessionError)
            return Progress()
        }
        let ncAccount = session.account
        let dbManager = session.dbManager

        let progress = Progress(totalUnitCount: 1)
        Task {
            defer { operation.finish() }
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
                logger.error("Could not resolve the item for deletion.", [.item: identifier, .error: error])
                insertErrorAction(actionId)
                completionHandler(error)
                return
            }

            logger.debug("Found item for identifier.", [.item: identifier, .name: item.filename])
            let error = await item.delete(domain: domain, ignoredFiles: ignoredFiles, dbManager: dbManager)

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

        guard let session = currentSession() else { throw unavailableSessionError }
        guard let operation = session.begin() else { throw NSFileProviderError(.serverUnreachable) }
        defer { operation.finish() }

        return try Enumerator(
            enumeratedItemIdentifier: containerItemIdentifier,
            account: session.account,
            remoteInterface: ncKit,
            dbManager: session.dbManager,
            domain: domain,
            accountSession: session,
            log: log
        )
    }

    public func materializedItemsDidChange(completionHandler: @escaping () -> Void) {
        guard let manager, let session = currentSession() else {
            completionHandler()
            return
        }
        let ncAccount = session.account
        let dbManager = session.dbManager

        let materialisedEnumerator = manager.enumeratorForMaterializedItems()
        let materialisedObserver = MaterializedEnumerationObserver(account: ncAccount, dbManager: dbManager, log: log) { [weak self] materialized, evicted in
            // Ordinary fetches update the database before this enumeration runs (#10085).
            // A fetch that preserves pending upload recovery waits for this confirmation.
            let changed = materialized.union(evicted)
            if let self, !changed.isEmpty {
                refreshRemoveDownloadVisibility(forAncestorsOfFileOcIds: Set(changed.map(\.rawValue)), domain: domain.identifier, manager: manager, dbManager: dbManager, logger: logger, accountSession: session)
            }
            completionHandler()
        }
        materialisedObserver.enumerateItems(using: materialisedEnumerator, accountSession: session)
    }

    // MARK: - Helper functions

    func signalEnumerator(completionHandler: @Sendable @escaping (_ error: Error?) -> Void) {
        guard let manager else {
            logger.error("Cannot get file provider manager for domain. Cannot signal enumerator.")
            return
        }

        manager.signalEnumerator(for: .workingSet, completionHandler: completionHandler)
    }

    private func signalEnumeratorAfterAccountSetup(_ session: AccountSyncSession) {
        guard let manager else {
            logger.error("Could not get manager for domain. Cannot signal enumerator after account setup.")
            return
        }

        manager.signalErrorResolved(NSFileProviderError(.notAuthenticated)) { error in
            if error != nil {
                self.logger.error("Cannot resolve .notAuthenticated error.", [.error: error?.localizedDescription])
            }
        }

        manager.signalErrorResolved(NSFileProviderError(.serverUnreachable)) { _ in }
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

        refreshFrameworkCacheIfExtensionVersionChanged(session)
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
    private func refreshFrameworkCacheIfExtensionVersionChanged(_ session: AccountSyncSession) {
        guard let manager else {
            logger.error("Cannot refresh framework cache because the file provider manager is not available.")
            return
        }

        let dbManager = session.dbManager
        let ncAccount = session.account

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
            guard let self, let operation = session.begin() else { return }
            defer { operation.finish() }

            for metadata in items {
                guard session.isOpen else { return }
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
            guard session.isOpen else { return }
            config.lastSeenExtensionVersion = currentVersion
            logger.info("Framework cache refresh completed after extension version bump.", [.account: ncAccount])
        }
    }

    /// Desktop may replace either the credentials or the DAV binding.
    func setupDomainAccount(
        user: String,
        userId: String,
        serverUrl: String,
        password: String,
        userAgent: String = "Nextcloud-macOS/FileProviderExt",
        completionHandler: (@Sendable (NSError?) -> Void)? = nil
    ) {
        guard !password.isEmpty, !serverUrl.isEmpty, !user.isEmpty, !userId.isEmpty else {
            completionHandler?(NSError(.missingAccountInformation))
            return
        }

        let account = Account(
            user: user,
            id: userId,
            serverUrl: Account.normalizedServerURLForSetup(serverUrl),
            password: password
        )
        let setup: Task<NSError?, Never> = setupLock.withLock {
            if let pending = pendingSetup, pending.authoritative, isSameAccount(pending.account, account) {
                return pending.task
            }
            if let current = accountSession, current.isOpen, isSameAccount(current.account, account) {
                supersedeSetup(invalidatingWaiters: false)
                return Task { nil }
            }
            guard !invalidated,
                  let directory = lifecycleDirectory,
                  let lease = retainOrAcquireLease(in: directory)
            else { return Task { NSFileProviderError(.serverUnreachable) as NSError } }

            if let current = accountSession, current.isOpen, isSameDAVBinding(current.account, account) {
                supersedeSetup(invalidatingWaiters: false)
                return startSetup(
                    account: account,
                    userAgent: userAgent,
                    authoritative: true,
                    lease: lease,
                    refreshing: current
                )
            }

            if pendingSetup != nil || accountSession != nil {
                supersedeSetup()
            }
            let previous = retireSession()
            let sameBinding = previous.map { isSameDAVBinding($0.account, account) } ?? false

            // A Finder retry must not reopen saved credentials while Desktop is replacing them.
            if previous != nil || config.user != nil || stopped {
                stopped = true
                guard persistStoppedMarker(in: directory) else {
                    return Task {
                        previous?.close(cancellingWrites: !sameBinding)
                        return NSFileProviderError(.serverUnreachable) as NSError
                    }
                }
            }
            return startSetup(
                account: account,
                userAgent: userAgent,
                authoritative: true,
                lease: lease,
                retiring: previous,
                sameBinding: sameBinding
            )
        }
        if let completionHandler {
            Task { await completionHandler(setup.value) }
        }
    }

    /// Finder can resume the saved account or share a Desktop setup already in progress.
    func resumeCachedAccount() async -> NSError? {
        let setup: Task<NSError?, Never> = setupLock.withLock {
            if let pendingSetup {
                return pendingSetup.task
            }
            if accountSession?.isOpen == true {
                return Task { nil }
            }
            guard !isOffline,
                  let directory = lifecycleDirectory,
                  let lease = acquireLease(in: directory),
                  !FileManager.default.fileExists(atPath: stoppedMarker(in: directory).path)
            else { return Task { NSFileProviderError(.serverUnreachable) as NSError } }
            guard let user = config.user,
                  let userId = config.userId,
                  let serverUrl = config.serverUrl,
                  let password = keychain.getPassword(for: user)
            else { return Task { NSError(.missingAccountInformation) } }
            let account = Account(user: user, id: userId, serverUrl: serverUrl, password: password)
            return startSetup(
                account: account,
                userAgent: "Nextcloud-macOS/FileProviderExt",
                authoritative: false,
                lease: lease
            )
        }
        return await setup.value
    }

    /// Called with setupLock held. A newer Desktop request can cancel a pending validation.
    private func startSetup(
        account: Account,
        userAgent: String,
        authoritative: Bool,
        lease: AccountSyncSession.Lease,
        retiring previous: AccountSyncSession? = nil,
        sameBinding: Bool = false,
        refreshing current: AccountSyncSession? = nil
    ) -> Task<NSError?, Never> {
        let id = UUID()
        let task = Task<NSError?, Never> { [weak self] in
            previous?.close(cancellingWrites: !sameBinding)
            guard let self else { return NSError(.missingAccountInformation) }
            defer {
                setupLock.withLock {
                    if pendingSetup?.id == id {
                        pendingSetup = nil
                    }
                }
            }
            return await performSetup(
                account: account,
                setupID: id,
                userAgent: userAgent,
                authoritative: authoritative,
                lease: lease,
                drainBeforePublishing: sameBinding ? previous : nil,
                refreshing: current
            )
        }
        pendingSetup = AccountSetup(id: id, account: account, authoritative: authoritative, lease: lease, task: task)
        return task
    }

    private func isSameAccount(_ lhs: Account, _ rhs: Account) -> Bool {
        isSameDAVBinding(lhs, rhs) && lhs.password.utf8.elementsEqual(rhs.password.utf8)
    }

    private func isSameDAVBinding(_ lhs: Account, _ rhs: Account) -> Bool {
        lhs.serverUrl.utf8.elementsEqual(rhs.serverUrl.utf8)
            && lhs.username.utf8.elementsEqual(rhs.username.utf8)
            && lhs.id.utf8.elementsEqual(rhs.id.utf8)
    }

    private var lifecycleDirectory: URL? {
        guard let directory = databaseDirectory ?? FileManager.default.fileProviderDomainSupportDirectory(for: domain.identifier) else {
            return nil
        }
        // Keep the lock outside the directory that contains the database.
        return directory.deletingLastPathComponent()
    }

    private func lifecyclePath(in directory: URL, extension suffix: String) -> URL {
        directory.appendingPathComponent(domain.identifier.rawValue).appendingPathExtension(suffix)
    }

    private func stoppedMarker(in directory: URL) -> URL {
        lifecyclePath(in: directory, extension: "sync-stopped")
    }

    private func acquireLease(in directory: URL) -> AccountSyncSession.Lease? {
        AccountSyncSession.Lease(at: lifecyclePath(in: directory, extension: "sync.lock"))
    }

    /// Called with setupLock held.
    private func retainOrAcquireLease(in directory: URL) -> AccountSyncSession.Lease? {
        accountSession?.retainLease() ?? retiringSession?.retainLease() ?? pendingSetup?.lease ?? acquireLease(in: directory)
    }

    private func persistStoppedMarker(in directory: URL) -> Bool {
        do {
            try Data().write(to: stoppedMarker(in: directory), options: .atomic)
            return true
        } catch {
            logger.error("Could not keep the domain offline across extension restarts.", [.error: error])
            return false
        }
    }

    private var unavailableSessionError: NSFileProviderError {
        setupLock.withLock {
            NSFileProviderError(isOffline ? .serverUnreachable : .notAuthenticated)
        }
    }

    /// Called with setupLock held. The marker covers a new instance created while Finder is offline.
    private var isOffline: Bool {
        if stopped || invalidated || retiringSession != nil {
            return true
        }
        guard accountSession == nil, let directory = lifecycleDirectory else { return false }
        return FileManager.default.fileExists(atPath: stoppedMarker(in: directory).path)
    }

    func stopSyncSession(forgettingPassword: Bool, completionHandler: (@Sendable (Bool) -> Void)?) {
        let (persisted, previous) = setupLock.withLock { () -> (Bool, AccountSyncSession?) in
            guard !invalidated, let directory = lifecycleDirectory else { return (false, nil) }
            let lease = retainOrAcquireLease(in: directory)
            defer { withExtendedLifetime(lease) {} }
            supersedeSetup()
            stopped = true
            let previous = retireSession()
            guard lease != nil else { return (false, previous) }
            // Purge under the lease even if the marker cannot be written.
            let passwordDeleted = !forgettingPassword || keychain.deletePassword()
            if !passwordDeleted {
                logger.error("Could not delete the signed-out account password.")
            }
            return (persistStoppedMarker(in: directory) && passwordDeleted, previous)
        }
        signalAccountReady()
        previous?.close()
        Task {
            let drained = await drain(previous)
            completionHandler?(persisted && drained)
        }
    }

    /// Called with setupLock held. Private DAV validation can unwind independently of newer setup.
    private func supersedeSetup(invalidatingWaiters: Bool = true) {
        if invalidatingWaiters {
            generation += 1
        }
        pendingSetup?.task.cancel()
        pendingSetup = nil
    }

    /// Detach first so new Finder requests cannot retrieve the closing session. Must hold setupLock.
    private func retireSession() -> AccountSyncSession? {
        if let accountSession {
            createUploadJournalCleanup.setDatabase(nil)
            retiringSession = accountSession
            self.accountSession = nil
        }
        return retiringSession
    }

    private func drain(_ session: AccountSyncSession?) async -> Bool {
        guard let session else { return true }
        guard await session.stop() else { return false }
        setupLock.withLock {
            if retiringSession === session {
                retiringSession = nil
            }
        }
        return true
    }

    @discardableResult
    func removeAccount() -> Bool {
        let (deleted, session) = setupLock.withLock {
            supersedeSetup()
            return (keychain.deletePassword(), retireSession())
        }
        session?.close()
        signalAccountReady()
        return deleted
    }

    private func validateDAVAccount(_ account: Account, userAgent: String) async -> NSError? {
        let sessionKey = makeDAVValidationSession(ncKit, account, userAgent)
        defer { ncKit.removeDAVValidationSession(sessionKey) }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: accountValidationTimeout)
        let cancellation = NetworkOperationCancellation(log: log)
        let timeout = Task {
            do {
                try await clock.sleep(until: deadline)
                cancellation.cancel()
            } catch {}
        }
        defer { timeout.cancel() }

        let authentication = await cancellation.run(progress: Progress()) { [ncKit] cancellation in
            for delay in AuthenticationTimeouts {
                let now = clock.now
                guard now < deadline, !cancellation.isCancelled else { break }
                let remaining = now.duration(to: deadline).components
                let interval = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
                let result = await ncKit.tryAuthenticationAttempt(
                    account: account, sessionKey: sessionKey, options: NKRequestOptions(timeout: interval, checkInterceptor: false),
                    taskHandler: { cancellation.register(task: $0) }
                )
                guard result == .connectionError else { return result }
                guard !cancellation.isCancelled else { break }
                try? await clock.sleep(until: min(deadline, clock.now.advanced(by: .nanoseconds(delay))))
            }
            return AuthenticationAttemptResultState.connectionError
        }

        if Task.isCancelled {
            return NSFileProviderError(.serverUnreachable) as NSError
        }
        if clock.now >= deadline {
            return NSError(domain: FileProviderAccountSetupErrorDomain, code: FileProviderAccountSetupErrorCode.timedOut.rawValue)
        }
        switch authentication {
            case .authenticationError: return NSError(.invalidCredentials)
            case .connectionError: return NSError(.connection)
            case .success: return nil
        }
    }

    private func performSetup(
        account: Account,
        setupID: UUID,
        userAgent: String,
        authoritative: Bool,
        lease: AccountSyncSession.Lease,
        drainBeforePublishing previous: AccountSyncSession?,
        refreshing current: AccountSyncSession?
    ) async -> NSError? {
        let unavailable = NSFileProviderError(.serverUnreachable) as NSError
        guard !Task.isCancelled else { return unavailable }
        if let error = await validateDAVAccount(account, userAgent: userAgent) {
            return error
        }
        // Same-binding requests share the store identity, so wait for admitted work before publishing new credentials.
        guard await drain(previous) else { return unavailable }

        let result: Result<AccountSyncSession, NSError> = setupLock.withLock {
            guard !invalidated, pendingSetup?.id == setupID else { return .failure(unavailable) }
            if let current {
                guard accountSession === current, current.isOpen else { return .failure(unavailable) }
                guard keychain.savePassword(account.password, for: account.username) else {
                    return .failure(NSError(.credentialStorageUnavailable))
                }

                ncKit.appendSession(account: account, userAgent: userAgent)
                current.updateCredentials(account)
                return .success(current)
            }

            guard let directory = lifecycleDirectory else { return .failure(unavailable) }
            do {
                let database = try FilesDatabaseManager(
                    account: account,
                    databaseDirectory: databaseDirectory,
                    fileProviderDomainIdentifier: domain.identifier,
                    log: log,
                    allowDAVRebind: authoritative,
                    saveCredentials: { try self.saveAccountCredentials(self.keychain, account, $0) }
                )

                config.serverUrl = account.serverUrl
                config.user = account.username
                config.userId = account.id
                if authoritative {
                    do {
                        try FileManager.default.removeItem(at: stoppedMarker(in: directory))
                    } catch CocoaError.fileNoSuchFile {
                        // Initial setup does not have a marker.
                    }
                }

                ncKit.appendSession(account: account, userAgent: userAgent)
                ncKit.setup(groupIdentifier: Bundle.main.bundleIdentifier)
                let session = AccountSyncSession(account: account, dbManager: database, lease: lease)
                cleanupAbandonedChunkUploads(usingRemoteInterface: ncKit, dbManager: database, logger: logger)
                createUploadJournalCleanup.setDatabase(database)
                accountSession = session
                retiringSession = nil
                stopped = false
                return .success(session)
            } catch {
                logger.error("Could not start the account session.", [.error: error])
                if case let .openFailed(_, underlying)? = error as? FilesDatabaseManager.OpenError,
                   underlying is StoreIdentityRecord.RebindNotAllowed
                {
                    return .failure(unavailable)
                }
                return .failure((error as NSError).domain == NSError(.credentialStorageUnavailable).domain
                    ? error as NSError : NSError(.databaseUnavailable))
            }
        }

        switch result {
            case let .failure(error):
                return error
            case let .success(session):
                if let operation = session.begin() {
                    signalAccountReady()
                    signalEnumeratorAfterAccountSetup(session)
                    if current == nil {
                        createUploadJournalCleanup.schedule()
                    }
                    operation.finish()
                }
                return session.isOpen ? nil : unavailable
        }
    }

    ///
    /// The domain account, waiting up to `timeoutNanoseconds` for setup to publish it.
    ///
    /// - Throws: `NSFileProviderError(.notAuthenticated)` when no account arrives within
    ///   `timeoutNanoseconds`, or `CancellationError` when the waiting task is cancelled.
    ///
    func awaitAccount(
        timeoutNanoseconds: UInt64 = 10_000_000_000,
        generation expectedGeneration: Int? = nil,
        onWaiting: @Sendable () -> Void = {}
    ) async throws -> Account {
        try Task.checkCancellation()
        let expectedGeneration = expectedGeneration ?? setupGeneration
        if let account = currentSession()?.account, expectedGeneration == setupGeneration {
            return account
        }
        guard acceptsAccountWaiters(generation: expectedGeneration) else {
            throw NSFileProviderError(.serverUnreachable)
        }

        let token = UUID()
        var timeoutTask: Task<Void, Never>?
        defer { timeoutTask?.cancel() }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                accountReadyLock.lock()
                accountReadyWaiters[token] = continuation
                accountReadyLock.unlock()

                // The account may have been published between the check above and the enqueue.
                if ncAccount != nil || !acceptsAccountWaiters(generation: expectedGeneration) || Task.isCancelled {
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
        guard acceptsAccountWaiters(generation: expectedGeneration) else {
            throw NSFileProviderError(.serverUnreachable)
        }
        guard let account = ncAccount else { throw NSFileProviderError(.notAuthenticated) }
        return account
    }

    private func acceptsAccountWaiters(generation: Int) -> Bool {
        setupLock.withLock { self.generation == generation && !isOffline }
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
    /// ``ncAccount``.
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
            argument = errorActions.isEmpty ? "SYNC_FINISHED" : "SYNC_FAILED"
            errorActions = []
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
    /// Unlike ``updatedSyncStateReporting(oldActions:)``, which is edge-triggered and deliberately
    /// bails when sync activity has not changed, this always emits a report. The main app opens an
    /// XPC connection to the extension on launch; at that point it needs the current resting state
    /// — typically idle, i.e. "all good" — otherwise it falls back to the misleading
    /// "Some files could not be synced!" message. See
    /// https://github.com/nextcloud/desktop/issues/10053.
    func reportCurrentSyncState() {
        actionsLock.lock()
        let syncing = !syncActions.isEmpty
        let failed = !errorActions.isEmpty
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
