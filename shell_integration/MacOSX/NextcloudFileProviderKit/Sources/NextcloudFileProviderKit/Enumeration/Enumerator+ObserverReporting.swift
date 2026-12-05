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
    /// Convert and report one page of items, or finish the enumeration with an error.
    ///
    /// On the main actor, mark the supplied rows before reporting the page, including rows filtered
    /// during conversion. Invalidation can suppress marks for matching rows because File Provider may
    /// discard the page. A cancellation or parent mismatch expires the page, and a reported-state write
    /// failure ends it with `cannotSynchronize`.
    ///
    /// - Parameters:
    ///   - observer: The observer that receives the page and its completion.
    ///   - nextPage: The encoded continuation, or `nil` at the end of the enumeration.
    ///   - itemMetadatas: The metadata for one page within the framework's limit. See ``effectiveBatchSize(suggested:)``.
    ///   - handleInvalidParent: Whether to try one recovery when conversion cannot identify a parent.
    ///   - recoveredParentOcId: The ID of a recovered parent included in the page, which is excluded from the reported-state marks.
    ///   - expectedParentIdentifier: The parent all converted items must have, or `nil` when any parent is allowed.
    ///   - isCancelled: Whether this request has been cancelled or superseded.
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
        // Per-item trace so a debug archive can reconstruct exactly which items each batch carried.
        for metadata in updated {
            logger.debug("Reporting updated item in change batch.", [.item: metadata.ocId, .name: metadata.fileName])
        }

        for metadata in deleted {
            logger.debug("Reporting deleted item in change batch.", [.item: metadata.ocId, .name: metadata.fileName])
        }

        reportBatchUpdates(
            observer,
            updated: updated,
            deleted: deleted,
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
        anchor: NSFileProviderSyncAnchor,
        moreComing: Bool,
        acknowledgement: (sessionId: String, endSequence: Int)?,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        handleInvalidParent: Bool = true
    ) {
        Task { [updated, deleted] in
            do {
                let convertedItems = try await updated.toFileProviderItems(account: account, remoteInterface: remoteInterface, dbManager: dbManager, log: self.logger.log)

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
            recoveringParentDirectory: true,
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
