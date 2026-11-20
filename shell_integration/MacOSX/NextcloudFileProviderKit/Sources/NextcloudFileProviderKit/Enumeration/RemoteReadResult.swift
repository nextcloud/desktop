//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import NextcloudKit

///
/// The outcome of reading a remote path via ``Enumerator/readServerUrl``.
///
/// Replaces the positional six-element tuple that callers used to destructure as
/// `(_, _, _, _, _, error)`. Field access (`result.metadatas`, `result.error`, …) documents at
/// each call site which parts of the read it actually consumes.
///
struct RemoteReadResult {
    ///
    /// The items read from the server. For depth-1 reads the target directory is the first element.
    /// `nil` when the read failed (see ``error``).
    ///
    var metadatas: [SendableItemMetadata]?

    ///
    /// What changed relative to the local database.
    ///
    /// Working-set folder reads defer change detection until all listings are available.
    ///
    var changes: ChangeSet?

    /// When a working-set folder read began.
    var readStartedAt: Date?

    ///
    /// The error that ended the read, or `nil` on success.
    ///
    var error: NKError?

    init(
        metadatas: [SendableItemMetadata]? = nil,
        changes: ChangeSet? = nil,
        readStartedAt: Date? = nil,
        error: NKError? = nil
    ) {
        self.metadatas = metadatas
        self.changes = changes
        self.readStartedAt = readStartedAt
        self.error = error
    }
}
