//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

/// Durable state for an edited upload. The last session field identifies the current attempt.
enum UploadRecovery: Sendable {
    case conflictCopyStaging
    case conflictCopyVerification(digest: String?, ocId: String?, attemptedDigest: String? = nil)
    case conflict(needsRefresh: Bool)

    private static let conflictCopyVerificationPrefix = "verify-conflict-copy"
    private static let conflictCopyStagingPrefix = "stage-conflict-copy"
    private static let conflictPrefix = "guard-upload"

    init?(session: String?) {
        guard let session else { return nil }
        let fields = session.split(separator: ":", omittingEmptySubsequences: false)
        guard let prefix = fields.first else { return nil }

        switch String(prefix) {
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

    func makeSessionIdentifier() -> String {
        let fields: [String] = switch self {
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
