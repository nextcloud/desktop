//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import NextcloudKit

///
/// Remote change derivation for a regular directory container
/// (`NSFileProviderEnumerator.enumerateChanges`). The working set and trash are handled in
/// ``Enumerator`` (WorkingSetScan) and (Trash) respectively.
///
extension Enumerator {
    ///
    /// Read the container from the server, diff it against the local database and report the
    /// resulting creations, updates and deletions to the change observer.
    ///
    /// A 404 is treated as a deletion of the container itself (reported, not an error) when its
    /// parent can be read and no longer lists it; otherwise the enumeration finishes with no
    /// changes. A "no changed etags" reply finishes cleanly with no changes. A `nil` change set
    /// means the database write that derives the changes failed and is reported as an error.
    ///
    /// - Parameters:
    ///   - observer: Receives the ordered change batches or an enumeration error.
    ///   - anchor: The incoming sync anchor used to resume a buffered batch or begin a new enumeration.
    func enumerateContainerChanges(
        for observer: NSFileProviderChangeObserver, anchor: NSFileProviderSyncAnchor
    ) {
        logger.info("Enumerating changes in item.", [.url: serverUrl])

        let anchorKey = String(data: anchor.rawValue, encoding: .utf8) ?? ""

        // No matter what happens here we finish enumeration in some way, either from the error
        // handling below or from draining the change buffer.
        Task { [weak self] in
            guard let self else {
                return
            }

            // Continuation of an in-progress drain: serve the next buffered batch without re-reading
            // the container (the depth-1 read is destructive, so re-deriving would lose the remainder).
            let isPrimed = readDeliveryState(reportingTo: observer) {
                try changeBuffer.isPrimed(forKey: anchorKey)
            }

            guard let isPrimed else {
                return
            }

            if isPrimed {
                logger.debug("Container change buffer primed for anchor \(anchorKey); draining next batch without re-reading.", [.url: serverUrl])
                drainChangeBuffer(
                    for: observer,
                    finalAnchor: anchor,
                    suggested: observer.suggestedBatchSize
                )
                return
            }
            changeBuffer.reset()

            // A listing can have moved or parked the folder since this enumerator was created, so its row says where to read it now.
            let enumeratedOcId = enumeratedItemMetadata?.ocId
            let currentItem = await dbManager.perform { manager in
                enumeratedOcId.flatMap { manager.itemMetadata(ocId: $0) }
            }
            let readPath = currentItem?.remotePath() ?? serverUrl

            let readResult = await Self.readServerUrl(
                readPath,
                account: account,
                sourceMetadata: enumeratedItemMetadata,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                log: logger.log
            )
            let readError = readResult.error

            guard readError == nil else {
                if readError == .staleRemoteRead {
                    if let directory = currentItem ?? enumeratedItemMetadata,
                       directory.directory,
                       !directory.visitedDirectory
                    {
                        await dbManager.perform {
                            $0.setMaterializationStates([(ocId: directory.ocId, downloaded: nil, visitedDirectory: true)])
                        }
                    }
                    changeNotificationInterface?.notifyChange()
                }
                logger.error("Finished enumerating changes.", [.url: readPath, .error: readError])

                let error = readError?.fileProviderError(handlingNoSuchItemErrorUsingItemIdentifier: enumeratedItemIdentifier) ?? NSFileProviderError(.cannotSynchronize)

                if readError!.isNotFoundError {
                    guard let itemMetadata = currentItem ?? enumeratedItemMetadata else {
                        logger.error("Invalid enumeratedItemMetadata. Could not delete metadata nor report deletion.")
                        observer.finishEnumeratingWithError(error)
                        return
                    }

                    // A 404 alone cannot tell a deletion from a rename in place or a move of an ancestor, so the parent must be readable and no longer list the item, which a move to another parent also satisfies.
                    let (parentListing, parentError) = await Self.listedIdentifiers(at: itemMetadata.serverUrl, depth: .targetAndDirectChildren, account: account, remoteInterface: remoteInterface)

                    guard parentError == .success, !parentListing.contains(itemMetadata.ocId) else {
                        logger.info("Not deleting an item whose parent could not confirm the deletion.", [.item: itemMetadata.ocId, .url: readPath, .error: parentError])
                        observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
                        return
                    }

                    if itemMetadata.directory {
                        guard dbManager.deleteDirectoryAndSubdirectoriesMetadata(
                            ocId: itemMetadata.ocId,
                            preservingPendingUploadsFor: itemMetadata
                        ) != nil else {
                            observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
                            return
                        }
                    } else {
                        dbManager.deleteItemMetadata(ocId: itemMetadata.ocId)
                    }

                    // A single deletion — small enough to report directly without buffering.
                    completeChangesBatch(
                        observer,
                        updated: [],
                        deleted: [itemMetadata],
                        anchor: anchor,
                        moreComing: false,
                        acknowledgement: nil,
                        account: account,
                        remoteInterface: remoteInterface,
                        dbManager: dbManager
                    )
                    return
                } else if readError!.isNoChangesError { // All is well, just no changed etags
                    logger.info("Error was to say no changed files - not bad error. Finishing change enumeration.")
                    observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
                    return
                }

                observer.finishEnumeratingWithError(error)
                return
            }

            guard let changes = readResult.changes else {
                // The database write that derives the change set failed; report an error to the
                // framework, mirroring the previous nil-guard behavior of completeChangesObserver.
                let error = NSError.fileProviderErrorForNonExistentItem(withIdentifier: enumeratedItemIdentifier)
                logger.error("Received no change set for container. Finishing enumeration of changes with error.", [.error: error])
                observer.finishEnumeratingWithError(error)
                return
            }

            if changes.hasDeferredRemoteChanges {
                changeNotificationInterface?.notifyChange()
            }

            logger.info("Finished reading remote changes.", [.account: account.ncKitAccount, .url: readPath])

            // Keep parent and move dependencies in order across the framework's moreComing batches.
            let sortedUpdated = changes.createdAndUpdated
                .sorted { $0.remotePath().count < $1.remotePath().count }
            let orderedUpdates = orderUpdatesAfterMoves(sortedUpdated, after: changes.pendingMovePredecessors)
            changeBuffer.prime(
                key: anchorKey,
                finalAnchorRawValue: anchor.rawValue,
                updated: orderedUpdates,
                deleted: changes.deleted
            )

            drainChangeBuffer(
                for: observer,
                finalAnchor: anchor,
                suggested: observer.suggestedBatchSize
            )
        }
    }
}
