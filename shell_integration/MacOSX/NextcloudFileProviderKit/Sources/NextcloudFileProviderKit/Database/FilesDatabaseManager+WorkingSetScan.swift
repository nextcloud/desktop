//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB

///
/// What the working-set scan remembers between passes and asks while it walks.
///
/// `scannedRemoteState` is the etag and permissions of a directory, as its parent's listing reports them, at the moment the scan had reconciled everything materialized below it. The parent's listing is the view the walk decides by, and it is not the directory's own: the server rewrites a mount point's permissions in the parent's listing (`View::getDirectoryContent()` adds or removes update and delete for mount points), so a state taken from the directory's own listing never matches for shares, group folders and app mounts. The state is written by the scan, and by the item enumeration of a directory below which nothing is left for the scan to descend into; every other writer of a directory's etag (item pages of its parent, action replies, the materialized-item mirror) stores the etag without looking below the directory, so the stored etag cannot stand in for "subtree reconciled". A listing which fails forgets the state of the directory and its ancestors, so the next pass descends there again, and so does the first visit of a directory which its own listing does not reconcile, for its ancestors.
///
extension FilesDatabaseManager {
    /// The mount types the server reports for every item on an external storage; one whose credentials are kept in the session reports `external-session`.
    static let externalMountTypes: Set<String> = ["external", "external-session"]

    /// The remote state the working-set scan compares a directory against, built from what its parent's listing reports.
    static func scanRemoteState(of metadata: SendableItemMetadata) -> String {
        "\(metadata.etag)|\(metadata.permissions)"
    }

    /// The remembered states of the given directories, keyed by identifier and leaving out the ones never reconciled, or `nil` when the read fails.
    func scannedRemoteStates(ocIds: [String]) -> [String: String]? {
        read("Could not read which of the directories the working-set scan reconciled.") { db in
            var states: [String: String] = [:]
            for chunk in ocIds.chunked(into: Self.inClauseChunkSize) {
                let rows = try Row.fetchCursor(
                    db,
                    ItemMetadataRecord
                        .select(ItemMetadataRecord.Columns.ocId, ItemMetadataRecord.scannedRemoteStateColumn)
                        .filter(chunk.contains(ItemMetadataRecord.Columns.ocId) && ItemMetadataRecord.scannedRemoteStateColumn != nil)
                )
                while let row = try rows.next() {
                    states[row[0]] = row[1]
                }
            }
            return states
        }
    }

    /// The remembered states of every directory the scan reconciled, keyed by identifier, or `nil` when the read fails.
    func scannedRemoteStates() -> [String: String]? {
        read("Could not read which directories the working-set scan reconciled.") { db in
            var states: [String: String] = [:]
            let rows = try Row.fetchCursor(
                db,
                sql: "SELECT ocId, scannedRemoteState FROM itemMetadata WHERE directory = 1 AND scannedRemoteState IS NOT NULL"
            )

            while let row = try rows.next() {
                states[row[0]] = row[1]
            }

            return states
        }
    }

    ///
    /// Remember the directories a pass reconciled and forget the ones whose listing failed, in one relaxed write.
    ///
    /// A lost write costs one extra pass over those directories, never state, so the write is relaxed.
    ///
    func recordScannedRemoteStates(_ states: [String: String], forgetting forgottenOcIds: Set<String>) {
        guard !states.isEmpty || !forgottenOcIds.isEmpty else {
            return
        }

        write("Could not record which directories the working-set scan reconciled.", durability: .relaxed) { db in
            for chunk in Array(forgottenOcIds).chunked(into: Self.inClauseChunkSize) {
                try ItemMetadataRecord
                    .filter(chunk.contains(ItemMetadataRecord.Columns.ocId))
                    .updateAll(db, ItemMetadataRecord.scannedRemoteStateColumn.set(to: nil))
            }

            let statement = try db.cachedStatement(sql: "UPDATE itemMetadata SET scannedRemoteState = ? WHERE ocId = ?")
            for (ocId, state) in states where !forgottenOcIds.contains(ocId) {
                try statement.execute(arguments: [state, ocId])
            }
        }
    }

    ///
    /// Remember the enumerated state when no descendant visit or direct child upload needs reconciliation.
    ///
    /// The enumeration decides by reads made before this write, and the first visit of a directory below forgets the states of its ancestors only after the visit is stored. A visit stored in between is found here, so the state is not recorded after that forgetting.
    ///
    /// - Returns: Whether the state was recorded.
    ///
    func recordEnumeratedDirectoryState(_ state: String, of directory: SendableItemMetadata) -> Bool {
        // The scan never lists a package or what lies inside it, so their visits are never reconciled and do not count.
        let isPackageOrInsideOne = insidePackageTest(includingPackages: true)

        return write("Could not record which directory an item enumeration reconciled.", [.item: directory.ocId], durability: .relaxed) { db in
            let serverUrl = directory.remotePath()
            let unreconciledVisits = try Row.fetchCursor(db, ItemMetadataRecord.filter(
                ItemMetadataRecord.hasServerUrl(equalTo: serverUrl, includingDescendants: true)
                    && ItemMetadataRecord.Columns.directory == true
                    && ItemMetadataRecord.Columns.visitedDirectory == true
                    && ItemMetadataRecord.Columns.deleted == false
                    && ItemMetadataRecord.scannedRemoteStateColumn == nil
            ))
            var holdsUnreconciledVisit = false

            while !holdsUnreconciledVisit, let row = try unreconciledVisits.next() {
                holdsUnreconciledVisit = (ItemMetadataRecord.decode(row, logger: logger)?.metadata).map { !isPackageOrInsideOne($0) } ?? true
            }

            guard !holdsUnreconciledVisit else {
                return false
            }

            // Earlier pages may have left these children at their pre-upload version.
            let uploadStatuses = [
                Status.inUpload.rawValue,
                Status.uploading.rawValue,
                Status.uploadError.rawValue
            ]
            let uploadsReconciled = try ItemMetadataRecord
                .filter(
                    ItemMetadataRecord.hasServerUrl(equalTo: serverUrl, includingDescendants: false)
                        && ItemMetadataRecord.Columns.account == directory.account
                        && ItemMetadataRecord.Columns.deleted == false
                        && uploadStatuses.contains(ItemMetadataRecord.Columns.status)
                )
                .isEmpty(db)
            guard uploadsReconciled else {
                return false
            }

            try ItemMetadataRecord
                .filter(key: directory.ocId)
                .updateAll(db, ItemMetadataRecord.scannedRemoteStateColumn.set(to: state))
            return true
        } ?? false
    }

    ///
    /// Undo the tombstones a pass wrote for the given items, so a pass which stopped early does not report as deleted what may have moved into a part it did not reach.
    ///
    /// A row the system had right before its tombstone keeps its mark across the revive, so the derivation does not report it again.
    ///
    /// - Returns: Whether the write succeeded.
    ///
    func reviveTombstones(ocIds: [String]) -> Bool {
        guard !ocIds.isEmpty else {
            return true
        }

        return write("Could not revive the tombstones of a pass which stopped early.", durability: .relaxed) { db in
            for chunk in ocIds.chunked(into: Self.inClauseChunkSize) {
                try ItemMetadataRecord
                    .filter(chunk.contains(ItemMetadataRecord.Columns.ocId) && ItemMetadataRecord.Columns.deleted == true)
                    .updateAll(db, ItemMetadataRecord.Columns.deleted.set(to: false))

                // The tombstone and the revive are the only revisions since the row was reported.
                try ItemMetadataRecord
                    .filter(chunk.contains(ItemMetadataRecord.Columns.ocId) && ItemMetadataRecord.reportedRevisionColumn == ItemMetadataRecord.revisionColumn - 2)
                    .updateAll(db, ItemMetadataRecord.reportedRevisionColumn.set(to: ItemMetadataRecord.revisionColumn))
            }
            return true
        } ?? false
    }

    /// Whether a live materialized item is stored anywhere below the directory at `remotePath`, or `nil` when the read fails.
    func hasMaterialisedItem(below remotePath: String) -> Bool? {
        read("Could not look for materialized items below a directory.", [.url: remotePath]) { db in
            try ItemMetadataRecord
                .filter(
                    ItemMetadataRecord.hasServerUrl(equalTo: remotePath, includingDescendants: true)
                        && ItemMetadataRecord.isMaterialised
                        && ItemMetadataRecord.Columns.deleted == false
                )
                .limit(1)
                .fetchCount(db) > 0
        }
    }

    /// Whether a live materialized item of `account` is stored outside its trash, or `nil` when the read fails. Rows are matched by the account they came from, not by its files root, because a row can carry the DAV base as the response parser normalized it.
    func hasMaterialisedItem(of account: Account) -> Bool? {
        read("Could not look for materialized items.", [.url: account.davFilesUrl]) { db in
            try ItemMetadataRecord
                .filter(
                    ItemMetadataRecord.Columns.urlBase == account.serverUrl
                        && ItemMetadataRecord.Columns.userId == account.id
                        && !ItemMetadataRecord.hasServerUrl(equalTo: account.trashUrl, includingDescendants: true)
                        && ItemMetadataRecord.isMaterialised
                        && ItemMetadataRecord.Columns.deleted == false
                )
                .limit(1)
                .fetchCount(db) > 0
        }
    }

    /// Whether a live row of an external storage is stored anywhere below the directory at `remotePath`, or `nil` when the read fails. Every item inside such a mount carries the mount type, so a visited directory or a downloaded file inside one is found.
    func hasExternalStorage(below remotePath: String) -> Bool? {
        read("Could not look for external storages below a directory.", [.url: remotePath]) { db in
            try ItemMetadataRecord
                .filter(
                    ItemMetadataRecord.hasServerUrl(equalTo: remotePath, includingDescendants: true)
                        && Self.externalMountTypes.contains(ItemMetadataRecord.Columns.mountType)
                        && ItemMetadataRecord.Columns.deleted == false
                )
                .limit(1)
                .fetchCount(db) > 0
        }
    }

    /// Whether a live directory with another identifier occupies the logical address, as after a delete and re-create under the same name, or `nil` when the read fails.
    func liveDirectoryOccupies(serverUrl: String, fileName: String, otherThan ocId: String) -> Bool? {
        liveItemOccupies(serverUrl: serverUrl, fileName: fileName, otherThan: ocId, directoriesOnly: true)
    }

    /// Whether a live item with another identifier occupies the logical address, a file as well as a directory unless `directoriesOnly`, or `nil` when the read fails.
    func liveItemOccupies(serverUrl: String, fileName: String, otherThan ocId: String, directoriesOnly: Bool = false) -> Bool? {
        read("Could not look up the occupant of a logical address.", [.url: serverUrl, .name: fileName]) { db in
            try liveItemOccupies(serverUrl: serverUrl, fileName: fileName, otherThan: ocId, directoriesOnly: directoriesOnly, in: db)
        }
    }
}
