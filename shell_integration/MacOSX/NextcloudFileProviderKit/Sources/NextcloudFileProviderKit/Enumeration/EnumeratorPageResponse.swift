//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
import Foundation

struct EnumeratorPageResponse: Codable {
    let token: String? // Required by server to serve the next page of items
    let index: Int // Needed to calculate the offset for the next paginated request
    var total: Int? // Total item count, provided in the first non-offset paginated response
    /// When the listing's first page was requested. Carried through the pages, so a page cut from the result set the server cached for the first one can tell which stored rows are newer, and the last page can tell which stored children no page returned.
    var startedAt: Date?
    /// When the page the server last listed the directory again for was requested, or requested again without the token after a status 500, if it did so between pages. The pages which follow are cut from the result set the server cached for that listing, so they tell which stored rows are newer by this time instead of `startedAt`.
    var listedAgainAt: Date?
    /// The directory's state, etag and permissions, as its first page reported it. Carried through the pages, so the last one records the directory as reconciled at the state its pages came from, not at whatever another listing stored meanwhile.
    var remoteState: String?
    var generation: UUID?
    var hasDeferredRemoteChanges: Bool?
    /// The ``FilesDatabaseManager/syncTimeCorrection`` read before the listing's first page was requested. Carried through the pages, so the last one can tell whether the store set stamps back since.
    var syncTimeCorrection: UUID?
    var conflictCopyListingStartedAt: Date?
    /// The last ID delivered in the local pages preceding the first DAV page.
    var conflictCopiesAfter: String?
    var conflictCopyScope: Data?

    /// Create a continuation for the local conflict-copy pages ahead of the first DAV page.
    ///
    /// - Parameter conflictCopiesAfter: Resume after this local item ID. Pass `nil` to request the first DAV page next.
    /// - Parameter scope: A hash of the directory ID and path used to reject continuations from another directory.
    /// - Parameter listingStartedAt: The start of the local listing, used to reject pages if a live copy changed since then.
    /// - Parameter generation: The listing this continuation belongs to. Starting a new listing expires older continuations.
    init(conflictCopiesAfter: String?, scope: Data, listingStartedAt: Date, generation: UUID) {
        token = nil
        index = 0
        self.conflictCopiesAfter = conflictCopiesAfter
        conflictCopyScope = scope
        conflictCopyListingStartedAt = listingStartedAt
        self.generation = generation
    }

    /// `fallbackToken`: the server answers follow-up pages from its cache without re-sending the token header.
    init?(nkResponseData: AFDataResponse<Data>?, index: Int, fallbackToken: String? = nil, log _: any FileProviderLogging) {
        guard let headers = nkResponseData?.response?.allHeaderFields as? [String: String] else {
            return nil
        }

        let normalisedHeaders =
            Dictionary(uniqueKeysWithValues: headers.map { ($0.key.lowercased(), $0.value) })
        guard Bool(normalisedHeaders["x-nc-paginate"]?.lowercased() ?? "false") == true,
              let responsePaginateToken = normalisedHeaders["x-nc-paginate-token"] ?? fallbackToken
        else {
            return nil
        }

        self.index = index
        token = responsePaginateToken

        if let responsePaginateTotal = normalisedHeaders["x-nc-paginate-total"] {
            total = Int(responsePaginateTotal)
        } else {
            total = nil
        }
    }
}
