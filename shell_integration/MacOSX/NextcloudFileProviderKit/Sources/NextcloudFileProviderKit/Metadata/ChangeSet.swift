//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

///
/// A set of item changes derived by comparing a fresh server listing against the local database.
///
/// Produced when the database reconciles a directory listing and carried through the enumerator
/// to the file-provider change observer. Replaces the three
/// parallel `newMetadatas` / `updatedMetadatas` / `deletedMetadatas` arrays that used to be passed
/// around as a positional tuple.
///
public struct ChangeSet: Sendable {
    ///
    /// Items that did not previously exist in the local database.
    ///
    public var created: [SendableItemMetadata]

    ///
    /// Items already known locally whose remotely-stored state changed.
    ///
    public var updated: [SendableItemMetadata]

    ///
    /// Items that were present locally but are gone from the server listing.
    ///
    public var deleted: [SendableItemMetadata]

    ///
    /// The item identifiers of the ``deleted`` items whose rows were tombstones before the listing: their deletion was concluded earlier and is reported again until a delivered batch acknowledges it.
    ///
    public var alreadyDeletedItemIdentifiers: Set<String>

    /// Moves that must be reported before a related pending upload can take a vacated name, as item identifiers keyed by the item identifier waiting for them.
    var pendingMovePredecessors: [String: Set<String>] = [:]

    /// This listing could not apply all listed changes while an upload was pending.
    var hasDeferredRemoteChanges = false

    public init(
        created: [SendableItemMetadata] = [],
        updated: [SendableItemMetadata] = [],
        deleted: [SendableItemMetadata] = [],
        alreadyDeletedItemIdentifiers: Set<String> = []
    ) {
        self.created = created
        self.updated = updated
        self.deleted = deleted
        self.alreadyDeletedItemIdentifiers = alreadyDeletedItemIdentifiers
    }

    ///
    /// Combine update and deletion lists gathered from several sources into one de-duplicated report.
    ///
    /// Used by the working-set change enumeration to fold the changes discovered directly against the
    /// server together with the pending local changes re-derived from the database. Deletions take
    /// precedence: any item identifier present in a deletion list is never also reported as an update.
    /// Within the updates and within the deletions, the first occurrence of each item identifier wins.
    /// The resulting ``created`` list is always empty — every surviving item is reported as an update.
    ///
    /// - Parameters:
    ///   - updatedLists: Update contributions, in priority order (earlier lists win on item identifier ties).
    ///   - deletedLists: Deletion contributions, in priority order.
    ///
    public init(mergingUpdated updatedLists: [[SendableItemMetadata]], deleted deletedLists: [[SendableItemMetadata]]) {
        let deletedById = Dictionary(
            deletedLists.flatMap(\.self).map { ($0.itemIdentifier, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var seenUpdates = Set<String>()
        let mergedUpdates = updatedLists.flatMap(\.self).filter { metadata in
            guard deletedById[metadata.itemIdentifier] == nil else { return false }
            return seenUpdates.insert(metadata.itemIdentifier).inserted
        }
        self.init(created: [], updated: mergedUpdates, deleted: Array(deletedById.values))
    }

    ///
    /// Whether no change of any kind was found.
    ///
    public var isEmpty: Bool {
        created.isEmpty && updated.isEmpty && deleted.isEmpty
    }

    ///
    /// Creations and updates combined, creations first.
    ///
    /// The file-provider change observer does not distinguish newly-created from modified items —
    /// both are reported through `didUpdate(_:)` — so reporting code consumes this combined view.
    ///
    public var createdAndUpdated: [SendableItemMetadata] {
        created + updated
    }
}
