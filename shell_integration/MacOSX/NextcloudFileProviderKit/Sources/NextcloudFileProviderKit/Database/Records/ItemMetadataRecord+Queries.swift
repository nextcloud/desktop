//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB

///
/// Query expressions for the `itemMetadata` table.
///
/// Locations are compared on the normalized key columns, so callers pass stored locations and normalization happens here. Dates are bound as the stored number, never as a `Date`, because a `Date` would be bound as text and never compare equal to a `REAL` column.
///
extension ItemMetadataRecord {
    typealias Columns = CodingKeys

    /// A root row shares the same parent URL as top-level items.
    static var isFilesRoot: SQLExpression {
        Columns.ocId == NSFileProviderItemIdentifier.rootContainer.rawValue
            || (Columns.directory == true && Columns.fileName == SendableItemMetadata.filesRootPlaceholderName)
    }

    /// Match the root, normalized parent path, and normalized filename together.
    static func matchesStoredParentLocationAndFileName(
        parent: DAVPath,
        fileName: String
    ) -> SQLExpression {
        matchesStoredParentLocation(parent, includingDescendants: false)
            && Columns.normalizedFileName == fileName.precomposedStringWithCanonicalMapping
    }

    /// Rows in a directory, optionally including everything beneath it.
    ///
    /// Descendants are matched with a half-open range over the indexed key: every key starting with `<directory>/` sorts between `<directory>/` and `<directory>0`, as `0` is the code point after `/`. The comparison is byte-wise, so it is case-sensitive and needs no pattern escaping.
    ///
    static func matchesStoredParentLocation(_ parent: DAVPath, includingDescendants: Bool) -> SQLExpression {
        let normalizedParentPath = parent.path.precomposedStringWithCanonicalMapping
        let matchesRoot = Columns.davRoot == parent.root.rawValue
        let matchesExactParent = Columns.normalizedParentPath == normalizedParentPath

        guard includingDescendants else {
            return matchesRoot && matchesExactParent
        }

        // Bound the combined lookup so SQLite can search both the DAV root and path in the index.
        let isInSubtreeScanRange = Columns.normalizedParentPath >= normalizedParentPath
            && Columns.normalizedParentPath < normalizedParentPath + "0"
        let isExactParentOrDescendant = matchesExactParent
            || Columns.normalizedParentPath >= normalizedParentPath + "/"

        return matchesRoot && isInSubtreeScanRange && isExactParentOrDescendant
    }

    /// Rows synchronized after the given moment.
    static func syncedAfter(_ date: Date) -> SQLExpression {
        Columns.syncTime > date.timeIntervalSinceReferenceDate
    }

    /// Rows which the file provider has materialized: visited directories and downloaded files.
    static var isMaterialised: SQLExpression {
        (Columns.directory == true && Columns.visitedDirectory == true)
            || (Columns.directory == false && Columns.downloaded == true)
    }

    static var hasPendingUpload: SQLExpression {
        Columns.deleted == false
            && (Columns.status == Status.inUpload.rawValue
                || isUploading
                || isUploadingConflictCopy
                || (uploadErrorStatuses.contains(Columns.status) && Columns.uploaded == false))
    }

    static let uploadErrorStatuses = [
        Status.uploadError.rawValue,
        Status.uploadAwaitingReconciliation.rawValue,
        Status.uploadConflictCopy.rawValue
    ]

    /// The transfers an account change can interrupt.
    static var hasActiveTransfer: SQLExpression {
        isDownloading || isUploading || isUploadingConflictCopy
    }

    /// Allow listings to refresh interrupted downloads and keep interrupted uploads pending.
    /// Clear the upload attempt ID so a result from the old attempt cannot complete it.
    static var interruptedTransferAssignments: [ColumnAssignment] {
        let status = SQL("""
        CASE
            WHEN \(isDownloading) THEN \(Status.normal.rawValue)
            WHEN \(isUploading) THEN \(Status.uploadError.rawValue)
            ELSE \(Columns.status)
        END
        """).sqlExpression
        let session = SQL("CASE WHEN \(isUploading || isUploadingConflictCopy) THEN '' ELSE \(Columns.session) END").sqlExpression
        return [
            Columns.status.set(to: status),
            Columns.session.set(to: session)
        ]
    }

    private static var isDownloading: SQLExpression {
        [Status.inDownload.rawValue, Status.downloading.rawValue].contains(Columns.status)
    }

    private static var isUploading: SQLExpression {
        Columns.status == Status.uploading.rawValue
    }

    private static var isUploadingConflictCopy: SQLExpression {
        Columns.status == Status.uploadConflictCopy.rawValue && Columns.session != ""
    }

    /// Files whose download may be removed: downloaded, live and not pinned.
    static var isEvictableFile: SQLExpression {
        Columns.directory == false
            && Columns.downloaded == true
            && Columns.deleted == false
            && Columns.keepDownloaded == false
    }

    /// Rows whose raw file name ends with the suffix, compared byte-wise.
    static func fileNameEnds(with suffix: String) -> SQL {
        "substr(\(Columns.fileName), -length(\(suffix))) = \(suffix)"
    }
}
