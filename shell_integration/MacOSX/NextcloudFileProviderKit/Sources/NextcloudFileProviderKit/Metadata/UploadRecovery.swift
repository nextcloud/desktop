//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

/// Saved in the item's database `session` field so upload retries can resume safely after an error or restart.
enum UploadRecovery: Sendable {
    /// An ordinary edit may have reached the server. Its database row identifies the original file.
    /// While delivery is uncertain, the base ETag identifies the write's original version, including a lock's ETag.
    case editVerification(digest: String, destination: String, baseETag: String?)

    /// A new conflict copy is being prepared. An interrupted upload can start again while this state is saved,
    /// because the client clears it before sending any request that could create the copy at its destination.
    case conflictCopyStaging

    /// A write to the conflict copy may have reached the server. Check the copy before completing the upload
    /// or sending another edit.
    ///
    /// `ocId` is the server-assigned file ID of the copy. `digest` is the SHA-256 checksum of the last
    /// accepted or verified contents. `attemptedDigest` is saved before sending a newer edit, so a retry
    /// can also recognise those contents if the response was lost.
    /// Automatic verification requires both `ocId` and `digest`. If the checksum is missing, the user must
    /// save their edits in a local folder that isn't synced and check whether the server already has a copy.
    case conflictCopyVerification(digest: String?, ocId: String?, attemptedDigest: String? = nil)

    /// An edit was rejected because the original file changed on the server. With `needsRefresh` set,
    /// wait for a fresh listing of the same file. Once cleared, retry only when File Provider supplies
    /// the refreshed content version as the base for the edit.
    case conflict(needsRefresh: Bool)

    private static let editVerificationPrefix = "verify-edit"
    private static let conflictCopyVerificationPrefix = "verify-conflict-copy"
    private static let conflictCopyStagingPrefix = "stage-conflict-copy"
    private static let conflictPrefix = "guard-upload"

    /// Decode saved upload recovery state. Ordinary upload sessions and unrecognised formats return `nil`.
    init?(session: String?) {
        guard let session else { return nil }
        let fields = session.split(separator: ":", omittingEmptySubsequences: false)
        guard let prefix = fields.first else { return nil }

        switch String(prefix) {
            case Self.editVerificationPrefix where fields.count == 4 || fields.count == 5:
                guard !fields[1].isEmpty,
                      let payload = Data(base64Encoded: String(fields[2])),
                      let destination = String(data: payload, encoding: .utf8)
                else { return nil }
                let baseETag: String? = if fields.count == 5, let data = Data(base64Encoded: String(fields[3])) {
                    String(data: data, encoding: .utf8)
                } else {
                    nil
                }
                self = .editVerification(digest: String(fields[1]), destination: destination, baseETag: baseETag)
            case Self.conflictCopyStagingPrefix where fields.count == 2:
                self = .conflictCopyStaging
            case Self.conflictCopyVerificationPrefix where fields.count == 4 || fields.count == 5:
                guard let payload = Data(base64Encoded: String(fields[2])),
                      let ocId = String(data: payload, encoding: .utf8)
                else { return nil }
                self = .conflictCopyVerification(
                    digest: fields[1].isEmpty ? nil : String(fields[1]),
                    ocId: ocId.isEmpty ? nil : ocId,
                    attemptedDigest: fields.count == 5 && !fields[3].isEmpty ? String(fields[3]) : nil
                )
            case Self.conflictPrefix where fields.count == 3:
                self = .conflict(needsRefresh: fields[1] == "refresh")
            default:
                return nil
        }
    }

    /// Encode the recovery state with a fresh identifier to distinguish it from earlier upload attempts.
    func makeSessionIdentifier() -> String {
        let fields: [String] = switch self {
            case let .editVerification(digest, destination, baseETag):
                [
                    Self.editVerificationPrefix,
                    digest,
                    Data(destination.utf8).base64EncodedString()
                ] + (baseETag.map { [Data($0.utf8).base64EncodedString()] } ?? [])
            case .conflictCopyStaging:
                [Self.conflictCopyStagingPrefix]
            case let .conflictCopyVerification(digest, ocId, attemptedDigest):
                [
                    Self.conflictCopyVerificationPrefix,
                    digest ?? "",
                    Data((ocId ?? "").utf8).base64EncodedString()
                ] + (attemptedDigest.map { [$0] } ?? [])
            case let .conflict(needsRefresh):
                [Self.conflictPrefix, needsRefresh ? "refresh" : "guarded"]
        }
        return (fields + [UUID().uuidString]).joined(separator: ":")
    }

    var editReceipt: (digest: String, destination: String, baseETag: String?)? {
        guard case let .editVerification(digest, destination, baseETag) = self else { return nil }
        return (digest, destination, baseETag)
    }

    var isConflictCopyStaging: Bool {
        if case .conflictCopyStaging = self {
            return true
        }
        return false
    }

    var conflictCopyReceipt: (digest: String?, ocId: String?, attemptedDigest: String?)? {
        guard case let .conflictCopyVerification(digest, ocId, attemptedDigest) = self else { return nil }
        return (digest, ocId, attemptedDigest)
    }

    var conflictNeedsRefresh: Bool? {
        guard case let .conflict(needsRefresh) = self else { return nil }
        return needsRefresh
    }
}
