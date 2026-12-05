//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// A pending identity and local attempt for which the working set is checking the DAV hierarchy.
struct WorkingSetPendingUploadSearchKey: Hashable, Sendable {
    let ocId: String
    let path: String
    let session: String?
    let syncTime: Date
    let sourceParentId: String?

    init(_ upload: SendableItemMetadata, sourceParentId: String? = nil) {
        ocId = upload.uploadRecovery?.conflictCopyReceipt?.ocId ?? upload.ocId
        path = upload.remotePath()
        session = upload.session
        syncTime = upload.syncTime
        self.sourceParentId = sourceParentId
    }
}
