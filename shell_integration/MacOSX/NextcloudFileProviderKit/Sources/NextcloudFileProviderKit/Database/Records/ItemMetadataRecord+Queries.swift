//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB

///
/// Predicates over the `itemMetadata` table which every lookup composes.
///
/// Locations are compared on the normalized key columns, so callers pass raw strings and the normalization happens here, once. Dates are bound as the stored number, never as a `Date`, because a `Date` would be bound as text and never compare equal to a `REAL` column.
///
extension ItemMetadataRecord {
    typealias Columns = CodingKeys

    /// The row occupying a logical address.
    static func hasLocation(serverUrl: String, fileName: String) -> SQLExpression {
        Columns.normalizedFileName == fileName.precomposedStringWithCanonicalMapping
            && Columns.normalizedServerUrl == serverUrl.precomposedStringWithCanonicalMapping
    }

    /// Rows in a directory, optionally including everything beneath it.
    static func hasServerUrl(equalTo serverUrl: String, includingDescendants: Bool) -> SQLExpression {
        let canonicalServerUrl = serverUrl.precomposedStringWithCanonicalMapping

        guard includingDescendants else {
            return Columns.normalizedServerUrl == canonicalServerUrl
        }

        return Columns.normalizedServerUrl == canonicalServerUrl || hasServerUrl(below: serverUrl)
    }

    /// Rows in the subdirectories of a directory, at any depth.
    ///
    /// Matched with a half-open range over the indexed key: every key starting with `<directory>/` sorts between `<directory>/` and `<directory>0`, as `0` is the code point after `/`. The comparison is byte-wise, so it is case-sensitive and needs no pattern escaping.
    ///
    static func hasServerUrl(below serverUrl: String) -> SQLExpression {
        let canonicalServerUrl = serverUrl.precomposedStringWithCanonicalMapping

        return Columns.normalizedServerUrl >= canonicalServerUrl + "/" && Columns.normalizedServerUrl < canonicalServerUrl + "0"
    }

    /// Rows synchronized after the given moment.
    static func syncedAfter(_ date: Date) -> SQLExpression {
        Columns.syncTime > date.timeIntervalSinceReferenceDate
    }

    static func syncedBefore(_ date: Date) -> SQLExpression {
        Columns.syncTime < date.timeIntervalSinceReferenceDate
    }

    /// The revision of the row's current state, raised by a trigger on every write of a record column. Not part of the record.
    static let revisionColumn = Column("revision")

    /// The revision of the row state last handed to the system. Not part of the record, see `FilesDatabaseManager.markReported(_:unless:)`.
    static let reportedRevisionColumn = Column("reportedRevision")

    /// The mark of a row the system holds other state of than the database. Below every revision, as revisions start at 1.
    static let otherStateReportedRevision: Int64 = 0

    /// The remote state at which the working-set scan last reconciled a directory's materialized subtree. Not part of the record, see `FilesDatabaseManager.recordScannedRemoteStates(_:forgetting:)`.
    static let scannedRemoteStateColumn = Column("scannedRemoteState")

    /// Rows whose current state the system has not received yet.
    static var hasUnreportedState: SQLExpression {
        reportedRevisionColumn == nil || revisionColumn > reportedRevisionColumn
    }

    /// Rows the system holds some state of, but not the current one.
    static var hasOutdatedReportedState: SQLExpression {
        reportedRevisionColumn != nil && revisionColumn > reportedRevisionColumn
    }

    static let uploadErrorStatuses = [
        Status.uploadError.rawValue,
        Status.uploadAwaitingReconciliation.rawValue,
        Status.uploadConflictCopy.rawValue
    ]

    static var hasPendingUpload: SQLExpression {
        Columns.deleted == false
            && (Columns.status == Status.inUpload.rawValue
                || Columns.status == Status.uploading.rawValue
                || (uploadErrorStatuses.contains(Columns.status) && Columns.uploaded == false))
    }

    static var retainsLocalUpload: SQLExpression {
        hasPendingUpload || (Columns.deleted == false && Columns.status == Status.uploadError.rawValue)
    }

    /// Rows which the file provider has materialized: visited directories and downloaded files.
    static var isMaterialised: SQLExpression {
        (Columns.directory == true && Columns.visitedDirectory == true)
            || (Columns.directory == false && Columns.downloaded == true)
    }

    /// Downloaded, live files that are neither pinned nor local conflict copies.
    static var isEvictableFile: SQLExpression {
        Columns.directory == false
            && Columns.downloaded == true
            && Columns.deleted == false
            && Columns.keepDownloaded == false
            && Columns.status != Status.uploadConflictCopy.rawValue
    }

    /// Rows whose raw file name ends with the suffix, compared byte-wise.
    static func fileNameEnds(with suffix: String) -> SQL {
        "substr(\(Columns.fileName), -length(\(suffix))) = \(suffix)"
    }
}
