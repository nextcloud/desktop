//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider

///
/// Translating derived metadata into the `NSFileProviderEnumerationObserver` /
/// `NSFileProviderChangeObserver` callbacks the framework expects.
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
    /// the conversion leaves out on purpose, which are never handed over at all. An incomplete page is
    /// never marked or handed over. The system may discard a page from an invalidated enumerator,
    /// so it is handed over without marking the rows it delivers in their stored state. Rows it delivers
    /// in another state are still repaired, as the system may take the page all the same.
    ///
    /// - Parameter expectedParentIdentifier: The parent every reported item must have. A missing or different parent expires the page.
    /// - Parameter listedChildIds: Only a server listing can confirm a deferred child's parent.
    /// - Parameter isCancelled: Returns `true` when a cancelled or superseded request should finish with `.pageExpired`.
    func completeEnumerationObserver(
        _ observer: NSFileProviderEnumerationObserver,
        nextPage: NSFileProviderPage?,
        itemMetadatas: [SendableItemMetadata],
        expectedParentIdentifier: NSFileProviderItemIdentifier? = nil,
        listedChildIds: Set<String> = [],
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
                let (items, deferred) = try await itemMetadatas.toFileProviderItems(
                    account: account,
                    remoteInterface: remoteInterface,
                    dbManager: dbManager,
                    listedChildIds: listedChildIds,
                    log: logger.log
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
                    if !deferred.isEmpty {
                        guard let signal = dbManager.deferParentReconciliation(ocIds: deferred) else {
                            observer.finishEnumeratingWithError(NSFileProviderError(.cannotSynchronize))
                            return
                        }
                        let error = NSFileProviderError(expectedParentIdentifier == nil ? .cannotSynchronize : .pageExpired)
                        observer.finishEnumeratingWithError(error)
                        if signal {
                            changeNotificationInterface?.notifyChange()
                        }
                        return
                    }
                    // Marked on the main actor together with the hand-over, so the marks follow the order in which pages and replies reach the system.
                    if !dbManager.markReported(itemMetadatas, listedChildIds: listedChildIds, unless: { invalidation.isSet }) {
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
            } catch {
                signposter.endInterval("ToFileProviderItems", toItemsState)
                logger.error("Could not read pending parent reconciliations for an item page.", [.error: error])
                observer.finishEnumeratingWithError(NSFileProviderError(isCancelled() ? .pageExpired : .cannotSynchronize))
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
            acknowledgement: batch.acknowledgement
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
        acknowledgement: (sessionId: String, endSequence: Int)?
    ) {
        let updated = dbManager.atStoredLocations(updated)

        // Per-item trace so a debug archive can reconstruct exactly which items each batch carried.
        for metadata in updated {
            logger.debug("Reporting updated item in change batch.", [.item: metadata.ocId, .name: metadata.fileName])
        }

        for metadata in deleted {
            logger.debug("Reporting deleted item in change batch.", [.item: metadata.ocId, .name: metadata.fileName])
        }

        Task {
            do {
                let (convertedItems, deferred) = try await updated.toFileProviderItems(
                    account: account,
                    remoteInterface: remoteInterface,
                    dbManager: dbManager,
                    log: logger.log
                )
                guard let signal = dbManager.deferParentReconciliation(ocIds: deferred) else {
                    observer.finishEnumeratingWithError(NSFileProviderError(.cannotSynchronize))
                    return
                }

                await MainActor.run {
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
                    }

                    if !deletedIdentifiers.isEmpty {
                        observer.didDeleteItems(withIdentifiers: deletedIdentifiers)
                    }

                    if !updatedItems.isEmpty {
                        observer.didUpdate(updatedItems)
                    }

                    observer.finishEnumeratingChanges(upTo: anchor, moreComing: moreComing)
                    changeBuffer.acknowledgeBatch(acknowledgement)
                    if signal {
                        changeNotificationInterface?.notifyChange()
                    }

                    if !moreComing, enumeratedItemIdentifier == .workingSet {
                        dbManager.workingSetResumeRequest.consume(resumeAfterDelay)
                    }
                }
            } catch {
                logger.error("Could not read pending parent reconciliations for a change batch.", [.error: error])
                observer.finishEnumeratingWithError(NSFileProviderError(.cannotSynchronize))
            }
        }
    }
}
