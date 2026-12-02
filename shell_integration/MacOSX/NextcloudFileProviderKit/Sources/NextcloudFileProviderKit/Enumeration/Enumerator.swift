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
///   reported to File Provider in pages.
/// - **Changes** (``enumerateChanges(for:from:)``): only what changed since a sync anchor, reported
///   as creations/updates/deletions via a ``ChangeSet``.
///
/// Each public protocol method below is a thin dispatcher that validates input and routes to the
/// per-container-kind implementation living in a focused `Enumerator+*.swift` extension. The shared
/// remote read returns a ``RemoteReadResult``; the version-tagged sync anchor scheme lives in the
/// `SyncAnchor` extension; turning metadata into observer callbacks lives in `ObserverReporting`.
///
public final class Enumerator: NSObject, NSFileProviderEnumerator, Sendable {
    let enumeratedItemIdentifier: NSFileProviderItemIdentifier
    let enumeratedItemMetadata: SendableItemMetadata?

    private var enumeratingSystemIdentifier: Bool {
        Self.isSystemIdentifier(enumeratedItemIdentifier)
    }

    let domain: NSFileProviderDomain?
    let dbManager: FilesDatabaseManager
    var account: Account {
        dbManager.account
    }

    // Internal (not private) so the change-enumeration extensions in sibling files can read these.
    let currentAnchor: NSFileProviderSyncAnchor
    let pageItemCount: Int
    let logger: FileProviderLogger
    let remoteInterface: RemoteInterface
    let serverUrl: String

    /// Stores pending changes between File Provider requests. The changes are stored in the database so a new
    /// enumerator can resume the next batch.
    let changeBuffer: ChangeDeliveryBuffer
    let containerItemSnapshot = OSAllocatedUnfairLock<(id: UUID, items: [SendableItemMetadata])?>(initialState: nil)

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

    public init(
        enumeratedItemIdentifier: NSFileProviderItemIdentifier,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        domain: NSFileProviderDomain? = nil,
        pageSize: Int = 1000,
        log: any FileProviderLogging
    ) throws {
        guard !dbManager.wasInvalidatedByDAVAccountChange else {
            throw NSFileProviderError(.cannotSynchronize)
        }

        self.enumeratedItemIdentifier = enumeratedItemIdentifier
        self.remoteInterface = remoteInterface
        self.dbManager = dbManager
        currentAnchor = Self.syncAnchor(at: Date(), storeIdentity: dbManager.storeIdentity)
        self.domain = domain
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
            serverUrl = dbManager.account.davFilesUrl
            enumeratedItemMetadata = nil
        } else {
            // Finder opens the Files root with `.rootContainer` above. The server's root ocId
            // is kept for DAV metadata, so reject it as a Finder container identifier.
            enumeratedItemMetadata = try dbManager.itemMetadataIfCurrentDAVAccount(enumeratedItemIdentifier)

            guard let enumeratedItemMetadata,
                  !enumeratedItemMetadata.deleted,
                  !enumeratedItemMetadata.isFilesRootWithServerID
            else {
                logger.error("Could not find item with identifier.", [.item: enumeratedItemIdentifier])
                throw NSFileProviderError(.noSuchItem)
            }

            logger.debug("Providing enumerator for item with identifier.", [.item: enumeratedItemIdentifier, .name: enumeratedItemMetadata.fileName])
            serverUrl = enumeratedItemMetadata.remotePath()
        }

        logger.info("Set up enumerator.", [.account: dbManager.account.ncKitAccount, .url: serverUrl])
        super.init()
    }

    public func invalidate() {
        containerItemSnapshot.withLock { $0 = nil }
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

    /// Cancel async work such as a shared capabilities wait when account setup stops this read.
    func runEnumerationTask(_ work: sending @escaping () async -> Void) {
        let task = Task { await work() }
        SyncOperations.Operation.current?.cancelReadOnStop { task.cancel() }
    }

    /// Reject an old anchor after the database changes. While setup is in progress, File Provider
    /// can retry when the extension signals that the server is reachable again.
    func enumerationErrorIfStopped(staleAccountError: NSFileProviderError.Code) -> NSFileProviderError? {
        guard dbManager.isForCurrentDAVAccount() else { return NSFileProviderError(staleAccountError) }
        return SyncOperations.Operation.current?.isStopped == true ? NSFileProviderError(.serverUnreachable) : nil
    }

    /// Claim the synchronous observer delivery so it cannot cross an account update.
    func beginEnumerationDelivery(staleAccountError: NSFileProviderError.Code) -> NSFileProviderError? {
        if let error = enumerationErrorIfStopped(staleAccountError: staleAccountError) {
            return error
        }
        guard SyncOperations.Operation.current?.beginDelivery() != false else {
            return enumerationErrorIfStopped(staleAccountError: staleAccountError) ?? NSFileProviderError(.serverUnreachable)
        }
        return nil
    }

    // MARK: - Protocol methods

    public func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        logger.info("Received enumerate items request for enumerator with user", [.account: account.ncKitAccount, .url: serverUrl])

        guard let operation = dbManager.syncOperations.begin() else {
            let error: NSFileProviderError.Code = dbManager.isForCurrentDAVAccount() ? .serverUnreachable : .cannotSynchronize
            observer.finishEnumeratingWithError(NSFileProviderError(error))
            return
        }

        guard dbManager.isForCurrentDAVAccount() else {
            observer.finishEnumeratingWithError(NSFileProviderError(.cannotSynchronize))
            return
        }

        SyncOperations.Operation.$current.withValue(operation) {
            if enumeratedItemIdentifier == .trashContainer {
                enumerateTrashItems(for: observer)
            } else if enumeratedItemIdentifier == .workingSet {
                enumerateWorkingSetItems(for: observer, startingAt: page)
            } else {
                enumerateContainerItems(for: observer, startingAt: page)
            }
        }
    }

    public func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        guard let operation = dbManager.syncOperations.begin() else {
            let error: NSFileProviderError.Code = dbManager.isForCurrentDAVAccount() ? .serverUnreachable : .syncAnchorExpired
            observer.finishEnumeratingWithError(NSFileProviderError(error))
            return
        }

        SyncOperations.Operation.$current.withValue(operation) {
            dispatchChangeEnumeration(for: observer, from: anchor)
        }
    }

    private func dispatchChangeEnumeration(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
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
        guard let operation = dbManager.syncOperations.begin() else {
            completionHandler(nil)
            return
        }
        defer { operation.finish() }
        completionHandler(dbManager.isForCurrentDAVAccount() && operation.beginDelivery() ? currentAnchor : nil)
    }
}
