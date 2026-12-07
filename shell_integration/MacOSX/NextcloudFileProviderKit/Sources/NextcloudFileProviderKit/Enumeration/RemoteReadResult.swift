//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import NextcloudKit

/// The outcome of reading a remote path via ``Enumerator/readServerUrl``.
struct RemoteReadResult {
    ///
    /// The metadata ready for the caller. An unpaged depth-1 listing starts with the target directory.
    /// A paginated listing contains children only, and a failed read leaves this value `nil`.
    ///
    var metadatas: [SendableItemMetadata]?

    ///
    /// The changes derived from an unpaged read, or the deferred-change flag from a page.
    /// A page with nothing deferred and a failed write both leave this value `nil`.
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

    init(
        metadatas: [SendableItemMetadata]? = nil,
        changes: ChangeSet? = nil,
        nextPage: EnumeratorPageResponse? = nil,
        error: NKError? = nil,
        entriesListed: Int? = nil,
        listedRemoteState: String? = nil
    ) {
        self.metadatas = metadatas
        self.changes = changes
        self.nextPage = nextPage
        self.error = error
        self.entriesListed = entriesListed
        self.listedRemoteState = listedRemoteState
    }
}
