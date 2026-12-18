//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB

///
/// Which row state the system has already received.
///
/// Every row carries a `revision`, which a trigger raises on every write of a record column, and the revision of the state last handed to the File Provider framework in `reportedRevision`. The working-set derivation reports a row only while its `revision` is newer than that mark, so state the system received through an item enumeration page or an action reply is not reported again as a working-set change.
///
/// A hand-over is compared with the stored row instead of trusting its own stamp, because `syncTime` is stamped when a value is built and some writers store a value built earlier. When the handed state is the stored state, the mark is the row's current revision. Otherwise the system holds something else than the database, so the mark is set below every revision and the row is stamped with the current time. The working-set derivation reports such a row whatever its location, so the repair does not depend on a parent changed after the anchor.
///
extension FilesDatabaseManager {
    /// The stored state of one row together with its revision.
    static let storedStateSQL = "SELECT * FROM \(ItemMetadataRecord.databaseTableName) WHERE ocId = ?"

    /// Marks one row as reported at the given revision.
    static let markReportedSQL = "UPDATE \(ItemMetadataRecord.databaseTableName) SET reportedRevision = ? WHERE ocId = ?"

    /// Marks one row as holding other state in the system than in the database, and stamps it no earlier than the given time.
    static let markUnreportedSQL = "UPDATE \(ItemMetadataRecord.databaseTableName) SET reportedRevision = ?, syncTime = MAX(syncTime, ?) WHERE ocId = ?"

    ///
    /// Record that the system received the state carried by `metadatas`.
    ///
    /// Callers mark in the order the states reach the system, because the system holds the state it received last. Rows which are unknown are left alone. The write is relaxed: a mark lost to a crash costs one redundant report, never state.
    ///
    /// - Parameter abandoned: Whether the hand-over was abandoned, checked right before the marks commit. When it returns `true`, the marks of rows handed over in their stored state are rolled back. Repairs of rows handed over in another state commit regardless, as the system may still take that state, and a repair costs at most one redundant report.
    ///
    /// - Returns: `false` when the write failed, so no row is known to be marked or repaired.
    ///
    @discardableResult
    public func markReported(_ metadatas: [SendableItemMetadata], unless abandoned: () -> Bool = { false }) -> Bool {
        guard !metadatas.isEmpty else {
            return true
        }

        let marked: Void? = write("Could not record the reported item state.", [.name: "\(metadatas.count) item(s)"], durability: .relaxed) { db in
            let now = Date().timeIntervalSinceReferenceDate
            var storedStateMarks: [(revision: Int64, ocId: String)] = []

            for metadata in metadatas {
                guard let row = try Row.fetchOne(db, sql: Self.storedStateSQL, arguments: [metadata.ocId]),
                      let stored = ItemMetadataRecord.decode(row, logger: logger)
                else {
                    continue
                }

                if metadata.deliversSameState(as: stored) {
                    storedStateMarks.append((row["revision"], metadata.ocId))
                } else {
                    try db.cachedStatement(sql: Self.markUnreportedSQL).execute(arguments: [ItemMetadataRecord.otherStateReportedRevision, now, metadata.ocId])
                }
            }

            guard !storedStateMarks.isEmpty else {
                return
            }

            try db.inSavepoint {
                for mark in storedStateMarks {
                    try db.cachedStatement(sql: Self.markReportedSQL).execute(arguments: [mark.revision, mark.ocId])
                }

                // shortcut: a hand-over abandoned after this check keeps its marks, make abandoning wait for the commit and the hand-over if that window matters.
                guard !abandoned() else {
                    logger.debug("Not marking the stored item state as reported because the hand-over was abandoned.", [.name: "\(storedStateMarks.count) item(s)"])
                    return .rollback
                }

                return .commit
            }
        }

        return marked != nil
    }

    /// Moves a mark which covered the row's previous revision up to the current one.
    private static let carryReportedMarkSQL = """
    UPDATE \(ItemMetadataRecord.databaseTableName)
    SET reportedRevision = revision
    WHERE ocId = ? AND reportedRevision = ?
    """

    /// The current revision of one row.
    func revision(ocId: String, in db: Database) throws -> Int64? {
        try Int64.fetchOne(db, sql: "SELECT revision FROM \(ItemMetadataRecord.databaseTableName) WHERE ocId = ?", arguments: [ocId])
    }

    ///
    /// Keep a row reported across a rewrite which changed nothing the system sees.
    ///
    /// `unchangedSince` is the revision of the previous row state. When the system had that state, it has the rewritten one too, so the mark follows the new revision. A row the system never had, or had only in an older state, stays pending.
    ///
    func carryReportedMark(ocId: String, unchangedSince: Int64, in db: Database) throws {
        try db.cachedStatement(sql: Self.carryReportedMarkSQL).execute(arguments: [ocId, unchangedSince])
    }

    /// A move can change both the child's path and the occupant at its old path. Read both from one snapshot.
    /// Folder pages keep the server's listing, which may be newer than a retained local transfer.
    func resolveLocations(
        _ snapshots: [SendableItemMetadata],
        useStoredLocations: Bool
    ) throws -> (metadatas: [SendableItemMetadata], parents: [String: NSFileProviderItemIdentifier]) {
        try writer.read { db in
            let metadatas = useStoredLocations ? try atStoredLocations(snapshots, in: db) : snapshots
            var parents: [String: NSFileProviderItemIdentifier] = [:]
            for metadata in metadatas where parents[metadata.serverUrl] == nil {
                parents[metadata.serverUrl] = try parentItemIdentifierFromMetadata(metadata, requireLiveParent: true, in: db)
            }
            return (metadatas, parents)
        }
    }

    private func atStoredLocations(_ snapshots: [SendableItemMetadata], in db: Database) throws -> [SendableItemMetadata] {
        let stored = try itemMetadatas(ocIds: snapshots.map(\.ocId), in: db)
        var moved = false
        let current = snapshots.compactMap { snapshot -> SendableItemMetadata? in
            guard let row = stored[snapshot.ocId], !row.deleted else {
                return nil
            }

            guard row.hasSameLocation(as: snapshot) else {
                moved = true
                return row.metadata
            }

            return snapshot
        }

        return moved ? current.sorted { $0.remotePath().count < $1.remotePath().count } : current
    }

    ///
    /// The subset of `elements` which does not hand over an older state than the stored one of a row the system holds a state of.
    ///
    /// Used right before a buffered change batch is handed over, on the actor which hands it over, so no mark can be written between the check and the hand-over. A snapshot was the stored state when its batch was derived, so a stored state which differs from it now is newer. A snapshot is dropped when its row carries a mark and the snapshot does not deliver the stored state. When the system received the stored state, the snapshot would overwrite it. When it did not, the row carries a mark below its revision, so the working-set derivation reports the stored state once its `syncTime` is after the anchor, as a listing or a repair stamps it. A snapshot of a row without a mark is kept. When the read fails, everything is kept.
    ///
    func notYetReported<Element>(_ elements: [Element], metadata: KeyPath<Element, SendableItemMetadata>) -> [Element] {
        guard !elements.isEmpty else {
            return elements
        }

        let marked: [String: ItemMetadataRecord]? = read("Could not read the reported item state.", [.name: "\(elements.count) item(s)"]) { db in
            var marked: [String: ItemMetadataRecord] = [:]

            for chunk in elements.map({ $0[keyPath: metadata].ocId }).chunked(into: Self.inClauseChunkSize) {
                let records = try ItemMetadataRecord
                    .filter(chunk.contains(ItemMetadataRecord.Columns.ocId) && ItemMetadataRecord.reportedRevisionColumn != nil)
                    .fetchRecords(db, logger: logger)

                for record in records {
                    marked[record.ocId] = record
                }
            }

            return marked
        }

        guard let marked else {
            return elements
        }

        return elements.filter { element in
            let snapshot = element[keyPath: metadata]

            guard let stored = marked[snapshot.ocId] else {
                return true
            }

            return snapshot.deliversSameState(as: stored)
        }
    }
}

extension ItemMetadata {
    /// Whether handing this value to the system delivers the state of `stored`, as far as the system can see it.
    func deliversSameState(as stored: any ItemMetadata) -> Bool {
        // The system receives the type derived from the raw one, which a MIME type leaves to the file name.
        guard contentType == stored.contentType || Item.contentType(for: self) == Item.contentType(for: stored) else {
            return false
        }

        return hasSameLocation(as: stored)
            && isInSameDatabaseStoreableRemoteState(stored)
            && e2eEncrypted == stored.e2eEncrypted
            && downloaded == stored.downloaded
            && keepDownloaded == stored.keepDownloaded
            && lockToken == stored.lockToken
            && status == stored.status
            && uploaded == stored.uploaded
    }
}
