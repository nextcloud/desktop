//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

/// Durable state for an edited upload. The last session field identifies the current attempt.
enum UploadRecovery: Sendable {
    struct Location: Codable, Sendable {
        let filename: String
        let parentIdentifier: String
        let changesFilename: Bool
        let changesParent: Bool
        var relocationIdentifier: UUID? = nil
    }

    case verification(digest: String, location: Location)
    case legacyVerification(digest: String)
    case conflict(needsRefresh: Bool)

    private static let verificationPrefix = "verify-upload"
    private static let conflictPrefix = "guard-upload"

    init?(session: String?) {
        guard let session else { return nil }
        let fields = session.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count >= 3 else { return nil }

        switch String(fields[0]) {
            case Self.verificationPrefix where fields.count == 3:
                self = .legacyVerification(digest: String(fields[1]))
            case Self.verificationPrefix where fields.count == 4:
                guard let payload = Data(base64Encoded: String(fields[2])),
                      let location = try? JSONDecoder().decode(Location.self, from: payload)
                else { return nil }
                self = .verification(digest: String(fields[1]), location: location)
            case Self.conflictPrefix where fields.count == 3:
                self = .conflict(needsRefresh: fields[1] == "refresh")
            default:
                return nil
        }
    }

    func makeSessionIdentifier() -> String {
        let fields: [String] = switch self {
            case let .verification(digest, location):
                if let payload = try? JSONEncoder().encode(location) {
                    [Self.verificationPrefix, digest, payload.base64EncodedString()]
                } else {
                    [Self.verificationPrefix, digest]
                }
            case let .legacyVerification(digest):
                [Self.verificationPrefix, digest]
            case let .conflict(needsRefresh):
                [Self.conflictPrefix, needsRefresh ? "refresh" : "guarded"]
        }
        return (fields + [UUID().uuidString]).joined(separator: ":")
    }

    var acceptedDigest: String? {
        switch self {
            case let .verification(digest, _), let .legacyVerification(digest): digest
            case .conflict: nil
        }
    }

    var acceptedLocation: Location? {
        guard case let .verification(_, location) = self else { return nil }
        return location
    }

    func sessionAfterRelocation(legacyLocation: Location? = nil) -> String? {
        guard let digest = acceptedDigest, var location = acceptedLocation ?? legacyLocation else { return nil }
        location.relocationIdentifier = UUID()
        return Self.verification(digest: digest, location: location).makeSessionIdentifier()
    }

    var conflictNeedsRefresh: Bool? {
        guard case let .conflict(needsRefresh) = self else { return nil }
        return needsRefresh
    }

    func includesLocationChange(_ requested: Location) -> Bool {
        guard requested.changesFilename || requested.changesParent, let accepted = acceptedLocation else { return false }
        return requested.filename == accepted.filename
            && requested.parentIdentifier == accepted.parentIdentifier
            && (!requested.changesFilename || accepted.changesFilename)
            && (!requested.changesParent || accepted.changesParent)
    }
}
