//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import NextcloudKit
import os

///
/// The `NSFileProviderEnumerator` implementation that enumerates file-provider items and derives
/// remote change sets for one container.
///
/// An instance enumerates exactly one of three kinds of container, distinguished by
/// ``enumeratedItemIdentifier``:
///
/// - **Working set** (`.workingSet`): the items the system keeps track of — visited folders and
///   downloaded files. This is the only container a change notification ever signals (the app calls
///   `signalEnumerator(for: .workingSet)`), so working-set change enumeration is what drives remote
///   updates into the framework. See ``scanMaterialisedItemsForRemoteChanges()``.
/// - **Trash** (`.trashContainer`): items deleted on this device. See the `Trash` extension.
/// - **Regular directory**: a normal folder, read from the server and (for changes) diffed against
///   the local database. See the `ItemEnumeration` and `ChangeEnumeration` extensions.
///
/// The framework drives two distinct operations, kept on separate code paths:
///
/// - **Items** (``enumerateItems(for:startingAt:)``): the full current contents of the container,
///   paginated when the server supports it.
/// - **Changes** (``enumerateChanges(for:from:)``): only what changed since a sync anchor, reported
///   as creations/updates/deletions via a ``ChangeSet``.
///
/// Each public protocol method below is a thin dispatcher that validates input and routes to the
/// per-container-kind implementation living in a focused `Enumerator+*.swift` extension. The shared
/// remote read returns a ``RemoteReadResult``; the version-tagged sync anchor scheme lives in the
/// `SyncAnchor` extension; turning metadata into observer callbacks lives in `ObserverReporting`.
///
public final class Enumerator: NSObject, NSFileProviderEnumerator, Sendable {
    final class AccountReadCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private let tasks = NSHashTable<URLSessionTask>.weakObjects()
        private var cancelled = false

        var isCancelled: Bool {
            lock.withLock { cancelled }
        }

        func register(_ task: URLSessionTask) {
            let cancelNow = lock.withLock {
                if !cancelled {
                    tasks.add(task)
                }
                return cancelled
            }
            if cancelNow {
                task.cancel()
            }
        }

        func cancel() {
            let activeTasks = lock.withLock {
                cancelled = true
                let activeTasks = tasks.allObjects
                tasks.removeAllObjects()
                return activeTasks
            }
            activeTasks.forEach { $0.cancel() }
        }
    }

    struct AccountEnumeration: Sendable {
        let operation: AccountSyncSession.Operation
        let reads: AccountReadCancellation
    }

    /// Each task that derives, reports or acknowledges this request inherits the same permit.
    @TaskLocal static var accountEnumeration: AccountEnumeration?

    static var enumerationStopped: Bool {
        accountEnumeration?.reads.isCancelled == true
    }

    let enumeratedItemIdentifier: NSFileProviderItemIdentifier
    /// Internal (not private) so the concern-specific extensions in sibling files can read it.
    let enumeratedItemMetadata: SendableItemMetadata?

    var enumeratingSystemIdentifier: Bool {
        Self.isSystemIdentifier(enumeratedItemIdentifier)
    }

    let domain: NSFileProviderDomain?
    let dbManager: FilesDatabaseManager
    let accountSession: AccountSyncSession?

    // Internal (not private) so the change-enumeration extensions in sibling files can read these.
    let currentAnchor: NSFileProviderSyncAnchor
    let pageItemCount: Int
    let logger: FileProviderLogger
    let account: Account
    let remoteInterface: RemoteInterface
    let serverUrl: String

    /// Stores pending changes between File Provider requests. The changes are stored in the database so a new
    /// enumerator can resume the next batch.
    let changeBuffer: ChangeDeliveryBuffer

    /// Set by ``invalidate()``. A page handed over after that may never be ingested, so it is not marked as reported.
    let invalidation = InvalidationFlag()
    let itemEnumerationGeneration = OSAllocatedUnfairLock<UUID?>(initialState: nil)

    /// See ``WorkingSetScanLimits``.
    let scanLimits: WorkingSetScanLimits

    /// Signals the working set when a pass stopped at its budget; `nil` without a domain, as in tests which do not pass one.
    let changeNotificationInterface: ChangeNotificationInterface?

    /// Default number of items reported per page/batch when the system does not suggest one. Mirrors the
    /// per-page item budget used for paginated item enumeration (``pageItemCount``).
    static let defaultBatchSize = 1000

    /// Hard ceiling on the items reported in a single page/batch. The framework asserts past 100× the
    /// system's suggested size (≈20000 for the default suggestion of 200, which is the limit the
    /// `__FILEPROVIDER_OBSERVER_TOO_MANY_ITEMS__` crash hit); staying well under that avoids the assertion
    /// while keeping batch counts low. It also leaves headroom for the single recovered-parent item that
    /// invalid-parent recovery may prepend to a batch.
    static let maxBatchSize = 4000

    private static func isSystemIdentifier(_ identifier: NSFileProviderItemIdentifier) -> Bool {
        identifier == .rootContainer || identifier == .trashContainer || identifier == .workingSet
    }

    public convenience init(
        enumeratedItemIdentifier: NSFileProviderItemIdentifier,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        domain: NSFileProviderDomain? = nil,
        pageSize: Int = 1000,
        scanLimits: WorkingSetScanLimits = .default,
        changeNotificationInterface: ChangeNotificationInterface? = nil,
        log: any FileProviderLogging
    ) throws {
        try self.init(
            enumeratedItemIdentifier: enumeratedItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            domain: domain,
            pageSize: pageSize,
            scanLimits: scanLimits,
            changeNotificationInterface: changeNotificationInterface,
            accountSession: nil,
            log: log
        )
    }

    init(
        enumeratedItemIdentifier: NSFileProviderItemIdentifier,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        domain: NSFileProviderDomain? = nil,
        pageSize: Int = 1000,
        scanLimits: WorkingSetScanLimits = .default,
        changeNotificationInterface: ChangeNotificationInterface? = nil,
        accountSession: AccountSyncSession?,
        log: any FileProviderLogging
    ) throws {
        self.enumeratedItemIdentifier = enumeratedItemIdentifier
        self.remoteInterface = remoteInterface
        self.account = account
        self.dbManager = dbManager
        self.accountSession = accountSession
        currentAnchor = Self.syncAnchor(at: Date(), storeIdentity: dbManager.storeIdentity)
        self.domain = domain
        self.scanLimits = scanLimits
        self.changeNotificationInterface = changeNotificationInterface ?? domain.map { FileProviderChangeNotificationInterface(domain: $0, log: log) }
        pageItemCount = pageSize
        logger = FileProviderLogger(category: "Enumerator", log: log)
        changeBuffer = ChangeDeliveryBuffer(
            dbManager: dbManager,
            containerKey: enumeratedItemIdentifier.rawValue,
            hardRemoveDeleted: enumeratedItemIdentifier != .trashContainer,
            log: log
        )

        if Self.isSystemIdentifier(enumeratedItemIdentifier) {
            logger.info("Providing enumerator for a system defined container.", [.item: enumeratedItemIdentifier])
            serverUrl = account.davFilesUrl
            enumeratedItemMetadata = nil
        } else {
            enumeratedItemMetadata = dbManager.itemMetadata(enumeratedItemIdentifier)

            guard let enumeratedItemMetadata, enumeratedItemMetadata.deleted == false else {
                logger.error("Could not find item with identifier.", [.item: enumeratedItemIdentifier])
                throw NSFileProviderError(.noSuchItem)
            }

            logger.debug("Providing enumerator for item with identifier.", [.item: enumeratedItemIdentifier, .name: enumeratedItemMetadata.fileName])
            serverUrl = enumeratedItemMetadata.remotePath()
        }

        logger.info("Set up enumerator.", [.account: self.account.ncKitAccount, .url: serverUrl])
        super.init()
    }

    public func invalidate() {
        invalidation.set()
        logger.debug("Enumerator is being invalidated.", [.item: enumeratedItemIdentifier, .name: enumeratedItemMetadata?.fileName])
    }

    ///
    /// Resolve how many items to report per page/batch from the observer's system-set suggestion,
    /// falling back to ``defaultBatchSize`` when the system did not set one and clamping to
    /// ``maxBatchSize``.
    ///
    /// `suggestedBatchSize` / `suggestedPageSize` are optional observer properties the system sets to the
    /// value best suited to the current enumeration; they surface as `nil` (or `0`) when unset.
    ///
    func effectiveBatchSize(suggested: Int?) -> Int {
        let base = suggested.flatMap { $0 > 0 ? $0 : nil } ?? Self.defaultBatchSize
        return min(base, Self.maxBatchSize)
    }

    // MARK: - Protocol methods

    public func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        withAccountAdmission(onStopped: {
            observer.finishEnumeratingWithError(NSFileProviderError(.serverUnreachable))
        }) {
            dispatchItemEnumeration(for: observer, startingAt: page)
        }
    }

    private func dispatchItemEnumeration(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        guard dbManager.isForCurrentDAVAccount() else {
            observer.finishEnumeratingWithError(NSFileProviderError(.serverUnreachable))
            return
        }
        logger.info("Received enumerate items request for enumerator with user", [.account: account.ncKitAccount, .url: serverUrl])

        if enumeratedItemIdentifier == .trashContainer {
            enumerateTrashItems(for: observer)
        } else if enumeratedItemIdentifier == .workingSet {
            enumerateWorkingSetItems(for: observer, startingAt: page)
        } else {
            enumerateContainerItems(for: observer, startingAt: page)
        }
    }

    public func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        withAccountAdmission(onStopped: {
            observer.finishEnumeratingWithError(NSFileProviderError(.serverUnreachable))
        }) {
            dispatchChangeEnumeration(for: observer, from: anchor)
        }
    }

    private func dispatchChangeEnumeration(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        guard dbManager.isForCurrentDAVAccount() else {
            observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
            return
        }
        logger.debug("Enumerating changes (anchor: \(String(data: anchor.rawValue, encoding: .utf8) ?? "")).", [.url: serverUrl])

        let anchorKey = String(data: anchor.rawValue, encoding: .utf8) ?? ""

        // An intermediate anchor means that File Provider is asking for the next part of the same change
        // list. Check for that saved list before parsing the anchor as a normal sync anchor. If the list is
        // found, deliver its next batch; otherwise continue with normal validation, which rejects an
        // unknown or stale anchor.
        let isContinuation = readDeliveryState(reportingTo: observer) {
            try changeBuffer.isContinuation(forKey: anchorKey)
        }

        guard let isContinuation else {
            return
        }

        if isContinuation {
            if enumeratedItemIdentifier == .workingSet {
                enumerateWorkingSetChanges(for: observer, since: Date(), anchor: anchor)
            } else if enumeratedItemIdentifier == .trashContainer {
                enumerateTrashChanges(for: observer, anchor: anchor)
            } else {
                enumerateContainerChanges(for: observer, anchor: anchor)
            }
            return
        }

        // The version-tagged anchor check applies to every container. An anchor that does not parse,
        // or whose embedded extension version differs from the running build, is rejected as expired
        // so the framework drops its cached snapshots and re-enumerates. See nextcloud/desktop#10065.
        guard let anchorDate = validatedSyncAnchorDate(anchor, reportingTo: observer) else {
            return
        }

        if enumeratedItemIdentifier == .workingSet {
            enumerateWorkingSetChanges(for: observer, since: anchorDate, anchor: anchor)
        } else if enumeratedItemIdentifier == .trashContainer {
            enumerateTrashChanges(for: observer, anchor: anchor)
        } else {
            enumerateContainerChanges(for: observer, anchor: anchor)
        }
    }

    public func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        withAccountAdmission(onStopped: { completionHandler(nil) }) {
            completionHandler(dbManager.isForCurrentDAVAccount() ? currentAnchor : nil)
        }
    }

    private func withAccountAdmission(onStopped: () -> Void, perform work: () -> Void) {
        guard let accountSession else {
            work()
            return
        }
        let reads = AccountReadCancellation()
        guard let operation = accountSession.begin(cancellation: { reads.cancel() }) else {
            onStopped()
            return
        }
        Self.$accountEnumeration.withValue(AccountEnumeration(operation: operation, reads: reads), operation: work)
    }
}
