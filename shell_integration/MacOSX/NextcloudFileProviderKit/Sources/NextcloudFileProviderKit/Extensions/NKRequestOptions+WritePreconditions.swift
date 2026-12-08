//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import NextcloudKit

extension NKRequestOptions {
    ///
    /// A copy of these options with other custom headers and, optionally, another timeout.
    ///
    func replacingCustomHeader(_ customHeader: [String: String]?, timeout: TimeInterval? = nil) -> NKRequestOptions {
        NKRequestOptions(
            endpoint: endpoint,
            version: version,
            customHeader: customHeader,
            customUserAgent: customUserAgent,
            contentType: contentType,
            e2eToken: e2eToken,
            timeout: timeout ?? self.timeout,
            taskDescription: taskDescription,
            createProperties: createProperties,
            removeProperties: removeProperties,
            checkInterceptor: checkInterceptor,
            paginate: paginate,
            paginateToken: paginateToken,
            paginateOffset: paginateOffset,
            paginateCount: paginateCount,
            queue: queue
        )
    }

    ///
    /// A copy of these options without the `If-Match` and `If-None-Match` write preconditions, for a request other than the write they guard.
    ///
    var withoutWritePreconditions: NKRequestOptions {
        replacingCustomHeader(customHeader?.filter { $0.key != "If-Match" && $0.key != "If-None-Match" })
    }
}
