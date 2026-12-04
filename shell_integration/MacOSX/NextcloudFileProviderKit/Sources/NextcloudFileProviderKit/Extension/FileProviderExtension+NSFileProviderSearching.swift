//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider

///
/// Lets Spotlight and the Finder search field find items on the server which were not enumerated yet.
///
/// The system only asks when the containing app registered the domain with `supportsStringSearchRequest`.
///
@available(macOS 26.0, *)
extension FileProviderExtension: NSFileProviderSearching {
    public func searchEnumerator(for request: NSFileProviderStringSearchRequest) -> any NSFileProviderSearchEnumerator {
        logger.debug("System requested search enumerator.")

        guard !blockSync else {
            logger.info("Not searching because synchronization is blocked.")
            return RefusedSearchEnumerator(error: NSFileProviderError(.serverUnreachable))
        }

        guard let ncAccount else {
            logger.debug("Not searching because account is not set up yet.")
            return RefusedSearchEnumerator(error: NSFileProviderError(.notAuthenticated))
        }

        guard let dbManager else {
            logger.debug("Not searching because database is unavailable.")
            return RefusedSearchEnumerator(error: NSFileProviderError(.cannotSynchronize))
        }

        return SearchEnumerator(
            query: request.query,
            desiredNumberOfResults: request.desiredNumberOfResults,
            account: ncAccount,
            remoteInterface: ncKit,
            dbManager: dbManager,
            log: log
        )
    }
}

///
/// Ends every search with the reason the extension cannot search.
///
@available(macOS 26.0, *)
final class RefusedSearchEnumerator: NSObject, NSFileProviderSearchEnumerator {
    let error: NSFileProviderError

    init(error: NSFileProviderError) {
        self.error = error
    }

    func invalidate() {}

    func enumerateSearchResults(for observer: NSFileProviderSearchEnumerationObserver, startingAt _: NSFileProviderPage?) {
        observer.finishEnumeratingWithError(error)
    }
}
