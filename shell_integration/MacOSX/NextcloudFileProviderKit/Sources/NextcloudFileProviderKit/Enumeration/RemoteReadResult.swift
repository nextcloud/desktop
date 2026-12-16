//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import NextcloudKit

///
/// The outcome of reading a remote path via ``Enumerator/readServerUrl(_:pageSettings:account:remoteInterface:dbManager:domain:enumeratedItemIdentifier:depth:log:)``.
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
    /// `nil` for paginated reads — which only report the items discovered on the page and do not
    /// diff against the database — and `nil` when the database write that derives the change set
    /// failed. A failed depth-1 database update also sets ``error`` so callers can retain their sync point.
    ///
    var changes: ChangeSet?

    ///
    /// The pagination continuation, present only when the server returned a page token.
    ///
    var nextPage: EnumeratorPageResponse?

    ///
    /// The error that ended the read, or `nil` on success.
    ///
    var error: NKError?

    ///
    /// How many entries the server's response held, before any was left out of ``metadatas``. Set for paginated reads, where it decides whether a page was full.
    ///
    var entriesListed: Int?

    ///
    /// The remote state of the directory read, its ETag and permissions as the server listed them, when the response carried the directory itself.
    ///
    var listedRemoteState: String?

    /// The server's children on a Finder page, before merging in locally retained items.
    var listedChildIds: Set<String>

    init(
        metadatas: [SendableItemMetadata]? = nil,
        changes: ChangeSet? = nil,
        nextPage: EnumeratorPageResponse? = nil,
        error: NKError? = nil,
        entriesListed: Int? = nil,
        listedRemoteState: String? = nil,
        listedChildIds: Set<String> = []
    ) {
        self.metadatas = metadatas
        self.changes = changes
        self.nextPage = nextPage
        self.error = error
        self.entriesListed = entriesListed
        self.listedRemoteState = listedRemoteState
        self.listedChildIds = listedChildIds
    }
}
