//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import NextcloudKit

///
/// Answers a query typed into Spotlight or the Finder search field with the account's files and folders whose name contains it.
///
/// The server is searched rather than the database, so items in folders which were never opened on this device are found too.
/// A match the database does not know yet is read and stored like any other single item, so that the system can look it up and download it when it is opened.
///
@available(macOS 26.0, *)
final class SearchEnumerator: NSObject, NSFileProviderSearchEnumerator, Sendable {
    /// Shorter queries match too much of the server to be useful.
    static let minimumQueryLength = 3

    static let maximumResultCount = 10

    /// The system asks again whenever the query changes, so only a query which stays unchanged this long reaches the server.
    static let defaultDebounceInterval = Duration.milliseconds(300)

    let query: String
    let desiredNumberOfResults: Int
    let account: Account
    let remoteInterface: RemoteInterface
    let dbManager: FilesDatabaseManager
    let debounceInterval: Duration
    let log: any FileProviderLogging
    let logger: FileProviderLogger
    private let progress = Progress()

    init(
        query: String,
        desiredNumberOfResults: Int,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        debounceInterval: Duration = defaultDebounceInterval,
        log: any FileProviderLogging
    ) {
        self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        self.desiredNumberOfResults = desiredNumberOfResults
        self.account = account
        self.remoteInterface = remoteInterface
        self.dbManager = dbManager
        self.debounceInterval = debounceInterval
        self.log = log
        logger = FileProviderLogger(category: "SearchEnumerator", log: log)
    }

    func invalidate() {
        progress.cancel()
    }

    func enumerateSearchResults(for observer: NSFileProviderSearchEnumerationObserver, startingAt _: NSFileProviderPage?) {
        let limit = resultLimit(maximumNumberOfResultsPerPage: observer.maximumNumberOfResultsPerPage)

        Task {
            let outcome = await NetworkOperationCancellation(log: log).run(progress: progress) { cancellation in
                await self.search(limit: limit, cancellation: cancellation)
            }

            switch outcome {
                case let .success(matches):
                    observer.didEnumerate(matches.map(SearchResult.init))
                    observer.finishEnumerating(upTo: nil)
                case let .failure(error):
                    observer.finishEnumeratingWithError(error)
            }
        }
    }

    ///
    /// The number of matches to ask the server for: the system's wish and the page size it allows, but never more than ``maximumResultCount``.
    ///
    func resultLimit(maximumNumberOfResultsPerPage: Int) -> Int {
        [desiredNumberOfResults, maximumNumberOfResultsPerPage]
            .filter { $0 > 0 }
            .reduce(Self.maximumResultCount, min)
    }

    ///
    /// - Returns: The stored metadata of the matches in the order the server returned them, without those deleted or trashed on this device and those which could not be read.
    ///
    func search(limit: Int, cancellation: NetworkOperationCancellation) async -> Result<[SendableItemMetadata], any Error> {
        guard query.count >= Self.minimumQueryLength else {
            return .success([])
        }

        do {
            try await Task.sleep(for: debounceInterval)
        } catch {
            return .failure(CocoaError(.userCancelled))
        }

        let (_, files, error) = await remoteInterface.searchFiles(
            nameContaining: query,
            limit: limit,
            account: account,
            options: .init(),
            taskHandler: { cancellation.register(task: $0) }
        )

        guard !cancellation.isCancelled else {
            return .failure(CocoaError(.userCancelled))
        }

        guard error == .success else {
            logger.error("Could not search the server.", [.account: account, .error: error])
            return .failure(error.fileProviderError ?? NSFileProviderError(.cannotSynchronize))
        }

        let found = files.prefix(limit).map { $0.toItemMetadata() }

        guard let stored = await dbManager.perform({ $0.itemMetadatas(ocIds: found.map(\.ocId)) }) else {
            return .failure(NSFileProviderError(.cannotSynchronize))
        }

        let matches = await withTaskGroup(of: (Int, SendableItemMetadata?).self) { group in
            for (index, metadata) in found.enumerated() {
                group.addTask {
                    if let storedMetadata = stored[metadata.ocId] {
                        return (index, storedMetadata.deleted || storedMetadata.isTrashed ? nil : storedMetadata)
                    }

                    return await (index, self.readAndStore(metadata, cancellation: cancellation))
                }
            }

            var matches = [SendableItemMetadata?](repeating: nil, count: found.count)
            for await (index, metadata) in group {
                matches[index] = metadata
            }
            return matches.compactMap(\.self)
        }

        guard !cancellation.isCancelled else {
            return .failure(CocoaError(.userCancelled))
        }

        return .success(matches)
    }

    private func readAndStore(_ metadata: SendableItemMetadata, cancellation: NetworkOperationCancellation) async -> SendableItemMetadata? {
        let result = await Enumerator.readServerUrl(
            metadata.remotePath(),
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            depth: .target,
            isCancelled: { cancellation.isCancelled },
            log: log
        )

        guard result.error == nil, let storedMetadata = result.metadatas?.first else {
            logger.error("Could not read a search match.", [.item: metadata.ocId, .error: result.error])
            return nil
        }

        return storedMetadata
    }
}
