//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// A directory listing whose remote changes still need to be merged.
struct WorkingSetPendingListing: Sendable {
    let serverUrl: String
    let metadatas: [SendableItemMetadata]
    let readStartedAt: Date
    let listedWithoutStoredRow: Set<String>
    let storedAtListingStart: (time: Date, paths: [String: String])?
    let unresolvedMountOcIds: Set<String>
    let stoppedAtMountProbeDeadline: Bool
    let verifiedSiblingRenameOcIds: Set<String>
    let confirmedSiblingMountOcIds: Set<String>

    init(
        serverUrl: String,
        metadatas: [SendableItemMetadata],
        readStartedAt: Date,
        listedWithoutStoredRow: Set<String> = [],
        storedAtListingStart: (time: Date, paths: [String: String])? = nil,
        unresolvedMountOcIds: Set<String> = [],
        stoppedAtMountProbeDeadline: Bool = false,
        verifiedSiblingRenameOcIds: Set<String> = [],
        confirmedSiblingMountOcIds: Set<String> = []
    ) {
        self.serverUrl = serverUrl
        self.metadatas = metadatas
        self.readStartedAt = readStartedAt
        self.listedWithoutStoredRow = listedWithoutStoredRow
        self.storedAtListingStart = storedAtListingStart
        self.unresolvedMountOcIds = unresolvedMountOcIds
        self.stoppedAtMountProbeDeadline = stoppedAtMountProbeDeadline
        self.verifiedSiblingRenameOcIds = verifiedSiblingRenameOcIds
        self.confirmedSiblingMountOcIds = confirmedSiblingMountOcIds
    }
}
