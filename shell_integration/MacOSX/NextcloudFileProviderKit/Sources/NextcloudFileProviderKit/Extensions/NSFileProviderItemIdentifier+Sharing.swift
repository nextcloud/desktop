//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import FileProvider
import Foundation

extension NSFileProviderItemIdentifier {
    /// Finder can supply a document ID. Resolve its visible URL back to the provider's database identifier.
    func resolveForSharing(
        in domain: NSFileProviderDomainIdentifier,
        visibleURL: (NSFileProviderItemIdentifier) async throws -> URL,
        identifierForURL: (URL) async throws -> (NSFileProviderItemIdentifier, NSFileProviderDomainIdentifier)
    ) async throws -> (URL, NSFileProviderItemIdentifier) {
        let url = try await visibleURL(self)
        let (identifier, resolvedDomain) = try await identifierForURL(url)
        guard resolvedDomain == domain else {
            throw NSFileProviderError(.noSuchItem)
        }
        return (url, identifier)
    }
}
