//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation

///
/// Collects what a search enumerator reports and hands it back once the enumeration finishes.
///
@available(macOS 26.0, *)
public final class MockSearchEnumerationObserver: NSObject, NSFileProviderSearchEnumerationObserver, @unchecked Sendable {
    public let maximumNumberOfResultsPerPage: Int
    public private(set) var nextPage: NSFileProviderPage?
    private let lock = NSLock()
    private var results: [any NSFileProviderSearchResult] = []
    private var continuation: CheckedContinuation<[any NSFileProviderSearchResult], any Error>?

    public init(maximumNumberOfResultsPerPage: Int = 100) {
        self.maximumNumberOfResultsPerPage = maximumNumberOfResultsPerPage
    }

    ///
    /// Enumerate the first page of `enumerator`.
    ///
    /// - Returns: The reported results, or throws the error the enumeration finished with.
    ///
    public func results(of enumerator: any NSFileProviderSearchEnumerator) async throws -> [any NSFileProviderSearchResult] {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock { self.continuation = continuation }
            enumerator.enumerateSearchResults(for: self, startingAt: nil)
        }
    }

    public func didEnumerate(_ searchResults: [any NSFileProviderSearchResult]) {
        lock.withLock { results.append(contentsOf: searchResults) }
    }

    public func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        let (continuation, results) = lock.withLock {
            self.nextPage = nextPage
            defer { self.continuation = nil }
            return (self.continuation, self.results)
        }
        continuation?.resume(returning: results)
    }

    public func finishEnumeratingWithError(_ error: any Error) {
        let continuation = lock.withLock {
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(throwing: error)
    }
}
