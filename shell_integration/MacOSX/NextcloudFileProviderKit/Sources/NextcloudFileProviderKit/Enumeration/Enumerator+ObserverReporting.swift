//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import NextcloudKit

///
/// Translating derived metadata into the `NSFileProviderEnumerationObserver` /
/// `NSFileProviderChangeObserver` callbacks the framework expects, plus the shared recovery used
/// when an item's parent identifier is not yet known locally.
///
extension Enumerator {
    ///
    /// Report one page of items to the enumeration observer and finish on the given continuation page.
    ///
    /// Callers paginate: each invocation passes a single page's worth of `itemMetadatas` together with the
    /// already-encoded `nextPage` to continue from (`nil` ends the enumeration). Keeping each page under
    /// the framework's per-page limit is the caller's responsibility — see ``effectiveBatchSize(suggested:)``.
    ///
    /// Right before the observer takes the page, every item of it is marked as reported, including the rows
    /// the conversion leaves out on purpose, which are never handed over at all. A parent recovered for
    /// the page is not marked: it is not a child of the enumerated container. When the mark cannot be
    /// written, the page is not handed over and the enumeration finishes with `cannotSynchronize`. A page for
    /// an invalidated enumerator may never be ingested, so it is handed over without marking the rows it
    /// delivers in their stored state, also when the invalidation lands while the marks are written. Rows it
    /// delivers in another state are still repaired, as the system may take the page all the same.
    ///
    /// - Parameter expectedParentIdentifier: The parent every reported item must have. A missing or different parent expires the page.
    /// - Parameter isCancelled: Returns `true` when a cancelled or superseded request should finish with `.pageExpired`.
    func completeEnumerationObserver(
        _ observer: NSFileProviderEnumerationObserver,
        nextPage: NSFileProviderPage?,
        itemMetadatas: [SendableItemMetadata],
        handleInvalidParent: Bool = true,
        recoveredParentOcId: String? = nil,
        expectedParentIdentifier: NSFileProviderItemIdentifier? = nil,
        isCancelled: @Sendable @escaping () -> Bool = { Task.isCancelled }
    ) {
        Task {
            guard !isCancelled() else {
                observer.finishEnumeratingWithError(NSFileProviderError(.pageExpired))
                return
            }
            let signposter = EnumerationSignposter.signposter
            let toItemsState = signposter.beginInterval(
                "ToFileProviderItems",
                id: signposter.makeSignpostID(),
                "count=\(itemMetadatas.count)"
            )
            do {
                let items = try await itemMetadatas.toFileProviderItems(
                    account: account, remoteInterface: remoteInterface, dbManager: dbManager, log: self.logger.log
                )
                signposter.endInterval("ToFileProviderItems", toItemsState)

                await MainActor.run {
                    let hasDifferentParent = expectedParentIdentifier.map { parent in
                        items.contains { $0.parentItemIdentifier != parent }
                    } ?? false
                    guard !isCancelled(), !hasDifferentParent else {
                        observer.finishEnumeratingWithError(NSFileProviderError(.pageExpired))
                        return
                    }
                    // Marked on the main actor together with the hand-over, so the marks follow the order in which pages and replies reach the system.
                    if !dbManager.markReported(itemMetadatas.filter { $0.ocId != recoveredParentOcId }, unless: { invalidation.isSet }) {
                        logger.error("Not handing over the page because its reported state could not be recorded.", [.item: enumeratedItemIdentifier])
                        observer.finishEnumeratingWithError(NSFileProviderError(.cannotSynchronize))
                        return
                    }

                    // Begin/end stay in this MainActor scope; both observer calls are synchronous.
                    let reportState = signposter.beginInterval(
                        "ObserverReport", id: signposter.makeSignpostID(), "items=\(items.count)"
                    )
                    observer.didEnumerate(items)
                    logger.info("Did enumerate \(items.count) items. Next page is nil: \(nextPage == nil)")
                    observer.finishEnumerating(upTo: nextPage)
                    signposter.endInterval("ObserverReport", reportState)
                }
            } catch let error as NSError {
                signposter.endInterval("ToFileProviderItems", toItemsState)
                let missingExpectedParent = expectedParentIdentifier != nil
                    && error.domain == FilesDatabaseManager.errorDomain
                    && error.code == FilesDatabaseManager.ErrorCode.parentMetadataNotFound.rawValue
                guard !isCancelled(), !missingExpectedParent else {
                    observer.finishEnumeratingWithError(NSFileProviderError(.pageExpired))
                    return
                }
                guard handleInvalidParent else {
                    logger.info("Not handling invalid parent in enumeration.")
                    observer.finishEnumeratingWithError(error)
                    return
                }

                do {
                    let metadata = try await attemptInvalidParentRecovery(
                        error: error,
                        itemMetadatas: itemMetadatas,
                        account: account,
                        remoteInterface: remoteInterface,
                        dbManager: dbManager,
                        isCancelled: isCancelled
                    )

                    completeEnumerationObserver(
                        observer,
                        nextPage: nextPage,
                        itemMetadatas: [metadata] + itemMetadatas,
                        handleInvalidParent: false,
                        recoveredParentOcId: metadata.ocId,
                        expectedParentIdentifier: expectedParentIdentifier,
                        isCancelled: isCancelled
                    )
                } catch {
                    observer.finishEnumeratingWithError(isCancelled() ? NSFileProviderError(.pageExpired) : error)
                }
            }
        }
    }

    ///
    /// Run a lookup of the stored change-delivery state.
    ///
    /// When the state cannot be read, the enumeration is finished with `cannotSynchronize` and `nil` is returned. Nothing is reset or acknowledged, so the framework asks again from the same anchor and the stored changes are neither re-derived nor discarded.
    ///
    func readDeliveryState<T>(reportingTo observer: NSFileProviderChangeObserver, _ lookup: () throws -> T) -> T? {
        do {
            return try lookup()
        } catch {
            logger.error("Could not read the stored change delivery session. Finishing the enumeration with an error.", [.item: enumeratedItemIdentifier, .error: error])
            observer.finishEnumeratingWithError(NSFileProviderError(.cannotSynchronize))
            return nil
        }
    }

    ///
    /// Pop the next batch from ``changeBuffer`` and report it.
    ///
    /// Intermediate batches (`moreComing == true`) return a durable continuation anchor. Only the final
    /// batch returns the buffered `finalAnchor` (the working set advances to ``currentAnchor``; a regular
    /// container preserves its incoming anchor).
    ///
    func drainChangeBuffer(
        for observer: NSFileProviderChangeObserver,
        finalAnchor: NSFileProviderSyncAnchor,
        suggested: Int?
    ) {
        guard let batch = changeBuffer.prepareChangeDeliveryBatch(maxItems: effectiveBatchSize(suggested: suggested)) else {
            // The stored changes stay put; the framework asks again later with the same anchor.
            logger.error("Could not prepare the next change batch. Finishing the enumeration with an error.", [.item: enumeratedItemIdentifier])
            observer.finishEnumeratingWithError(NSFileProviderError(.cannotSynchronize))
            return
        }

        let reportedAnchor = if let continuationAnchorRawValue = batch.continuationAnchorRawValue {
            NSFileProviderSyncAnchor(rawValue: continuationAnchorRawValue)
        } else if let finalAnchorRawValue = batch.finalAnchorRawValue {
            NSFileProviderSyncAnchor(rawValue: finalAnchorRawValue)
        } else {
            finalAnchor
        }
        logger.info(
            "Reporting change batch. updated: \(batch.updated.count), deleted: \(batch.deleted.count), moreComing: \(batch.moreComing)",
            [.item: enumeratedItemIdentifier]
        )
        completeChangesBatch(
            observer,
            updated: batch.updated,
            deleted: batch.deleted,
            anchor: reportedAnchor,
            moreComing: batch.moreComing,
            acknowledgement: batch.acknowledgement,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager
        )
    }

    /// Report one batch of changes and acknowledge it after the observer finishes.
    /// The caller keeps the batch within the framework's size limit and orders updates parents-first.
    /// Deletions remain available for replay until acknowledgement. A `nil` acknowledgement means the batch was not
    /// prepared from the change buffer and has nothing to acknowledge.
    func completeChangesBatch(
        _ observer: NSFileProviderChangeObserver,
        updated: [SendableItemMetadata],
        deleted: [SendableItemMetadata],
        anchor: NSFileProviderSyncAnchor,
        moreComing: Bool,
        acknowledgement: (sessionId: String, endSequence: Int)?,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager
    ) {
        let atStoredLocations = dbManager.atStoredLocations(updated)
        // What lies inside a package is no item of the system, so a change there is reported as a deletion: the system may know the item from before it moved into the package, and deleting an item the system does not know has no effect.
        let isInsidePackage = dbManager.insidePackageTest()
        let insidePackage = atStoredLocations.filter(isInsidePackage)
        let updated = atStoredLocations.filter { !isInsidePackage($0) }

        // Per-item trace so a debug archive can reconstruct exactly which items each batch carried.
        for metadata in updated {
            logger.debug("Reporting updated item in change batch.", [.item: metadata.ocId, .name: metadata.fileName])
        }

        for metadata in deleted + insidePackage {
            logger.debug("Reporting deleted item in change batch.", [.item: metadata.ocId, .name: metadata.fileName])
        }

        reportBatchUpdates(
            observer,
            updated: updated,
            deleted: deleted,
            insidePackage: insidePackage,
            isInsidePackage: isInsidePackage,
            anchor: anchor,
            moreComing: moreComing,
            acknowledgement: acknowledgement,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager
        )
    }

    ///
    /// Convert updated items, report the deletions and the updates, finish the batch, then acknowledge it.
    /// If an update has a missing parent, recover the parent and retry once.
    ///
    /// A buffered snapshot which differs from the stored state of a row the system holds a state of is left
    /// out, so newer state is not overwritten, and so is a deletion whose row is live again. Batches are not
    /// marked as reported: the framework may ask again from the anchor this batch started at, and the
    /// advancing anchor already keeps delivered rows out of the next derivation.
    ///
    private func reportBatchUpdates(
        _ observer: NSFileProviderChangeObserver,
        updated: [SendableItemMetadata],
        deleted: [SendableItemMetadata],
        insidePackage: [SendableItemMetadata],
        isInsidePackage: @escaping @Sendable (SendableItemMetadata) -> Bool,
        anchor: NSFileProviderSyncAnchor,
        moreComing: Bool,
        acknowledgement: (sessionId: String, endSequence: Int)?,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        handleInvalidParent: Bool = true
    ) {
        Task { [updated, deleted, insidePackage] in
            do {
                // The same decision as for the deletions of this batch, so a bundle recorded meanwhile cannot drop a change from both.
                let convertedItems = try await updated.toFileProviderItems(account: account, remoteInterface: remoteInterface, dbManager: dbManager, isInsidePackage: isInsidePackage, log: self.logger.log)

                Task { @MainActor in
                    // Checked on the main actor right before the hand-over, so a page marked during the conversion is seen.
                    let updatedItems = dbManager.notYetReported(convertedItems, metadata: \.metadata)
                    if updatedItems.count < convertedItems.count {
                        logger.debug("Leaving buffered updates out of the batch because their rows hold newer state.", [.item: enumeratedItemIdentifier, .name: "\(convertedItems.count - updatedItems.count) item(s)"])
                    }

                    let storedDeletions = dbManager.itemMetadatas(ocIds: deleted.map(\.ocId))
                    let deletedIdentifiers = deleted.compactMap { metadata -> NSFileProviderItemIdentifier? in
                        guard !metadata.ocId.isEmpty else {
                            return nil
                        }

                        guard storedDeletions?[metadata.ocId]?.deleted != false else {
                            logger.debug("Leaving a buffered deletion out of the batch because the item is live again.", [.item: metadata.ocId])
                            return nil
                        }

                        return NSFileProviderItemIdentifier(metadata.ocId)
                    } + insidePackage.compactMap { metadata in
                        // A live row inside a package is still no item of the system.
                        metadata.ocId.isEmpty ? nil : NSFileProviderItemIdentifier(metadata.ocId)
                    }

                    if !deletedIdentifiers.isEmpty {
                        observer.didDeleteItems(withIdentifiers: deletedIdentifiers)
                    }

                    if !updatedItems.isEmpty {
                        observer.didUpdate(updatedItems)
                    }

                    observer.finishEnumeratingChanges(upTo: anchor, moreComing: moreComing)
                    changeBuffer.acknowledgeBatch(acknowledgement)

                    // The enumeration is no longer outstanding from here on; a pass which stopped early asks for the next one now.
                    if !moreComing, enumeratedItemIdentifier == .workingSet, dbManager.workingSetResumeRequest.consume() {
                        resumeAfterDelay()
                    }
                }
            } catch let error as NSError { // This error can only mean a missing parent item identifier
                guard handleInvalidParent else {
                    logger.error("Not handling invalid parent in change enumeration!")
                    observer.finishEnumeratingWithError(error)
                    return
                }

                logger.info("Attempting handling invalid parent in change enumeration.")

                do {
                    let metadata = try await attemptInvalidParentRecovery(
                        error: error,
                        itemMetadatas: updated,
                        account: account,
                        remoteInterface: remoteInterface,
                        dbManager: dbManager
                    )

                    // Prepend the recovered parent so it keeps the parent-before-child ordering within
                    // this batch, then retry once with recovery disabled.
                    reportBatchUpdates(
                        observer,
                        updated: [metadata] + updated,
                        deleted: deleted,
                        insidePackage: insidePackage,
                        isInsidePackage: isInsidePackage,
                        anchor: anchor,
                        moreComing: moreComing,
                        acknowledgement: acknowledgement,
                        account: account,
                        remoteInterface: remoteInterface,
                        dbManager: dbManager,
                        handleInvalidParent: false
                    )
                } catch {
                    observer.finishEnumeratingWithError(error)
                }
            }
        }
    }

    /// Read the missing parent of the child named in the database error.
    ///
    /// - Parameter isCancelled: Returns `true` when the parent read should stop without updating the database.
    func attemptInvalidParentRecovery(
        error: NSError,
        itemMetadatas: [SendableItemMetadata],
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        isCancelled: @Sendable @escaping () -> Bool = { Task.isCancelled }
    ) async throws -> SendableItemMetadata {
        logger.info("Attempting recovery from invalid parent identifier.")
        let parentURLKey = FilesDatabaseManager.ErrorUserInfoKey.missingParentServerUrlAndFileName.rawValue
        guard let urlToEnumerate = error.userInfo[parentURLKey] as? String,
              let childIdentifier = error.userInfo[FilesDatabaseManager.missingParentChildIdentifierKey] as? String,
              let child = itemMetadatas.first(where: {
                  $0.ocId == childIdentifier && $0.serverUrl.utf8.elementsEqual(urlToEnumerate.utf8)
              })
        else {
            logger.error("Could not identify the child whose parent metadata is missing.")
            throw error
        }

        logger.info("Recovering from invalid parent identifier at \(urlToEnumerate)")

        let readResult = await Enumerator.readServerUrl(
            urlToEnumerate,
            account: account,
            sourceMetadata: child,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            depth: .target,
            isCancelled: isCancelled,
            log: logger.log
        )
        guard readResult.error == nil || readResult.error == .success,
              let metadata = readResult.metadatas?.first
        else {
            logger.error(
                """
                Problem retrieving parent for metadata.
                    Error: \(readResult.error?.errorDescription ?? "NONE")
                    Metadatas: \(readResult.metadatas?.count ?? -1)
                """
            )

            throw readResult.error?.fileProviderError ?? NSFileProviderError(.cannotSynchronize)
        }
        // Provide it to the caller method so it can ingest it into the database and fix future errs
        return metadata
    }
}
