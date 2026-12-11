//  SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit
import os
import OSLog

extension FileProviderExtension: NSFileProviderThumbnailing {
    public func fetchThumbnails(
        for itemIdentifiers: [NSFileProviderItemIdentifier],
        requestedSize size: CGSize,
        perThumbnailCompletionHandler: @escaping (
            NSFileProviderItemIdentifier,
            Data?,
            Error?
        ) -> Void,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        guard let session = currentSession() else {
            completionHandler(NSFileProviderError(.notAuthenticated))
            return Progress()
        }
        let cancellation = OSAllocatedUnfairLock(initialState: (progress: Progress?.none, cancelled: false))
        guard let operation = session.begin(cancellation: {
            let progress = cancellation.withLock { state in
                state.cancelled = true
                return state.progress
            }
            progress?.cancel()
        }) else {
            completionHandler(NSFileProviderError(.serverUnreachable))
            return Progress()
        }

        // The protocol's completion handlers are not declared `@Sendable`, but
        // `NextcloudFileProviderKit.fetchThumbnails` (which is async-task-based) requires them
        // to be. These boxes allow forwarding the framework callbacks to the thumbnail workers.
        let perItemBox = ThumbnailingUncheckedSendable(value: perThumbnailCompletionHandler)
        let finalBox = ThumbnailingUncheckedSendable(value: completionHandler)

        let progress = thumbnailFetcher(
            itemIdentifiers,
            size,
            session.account,
            ncKit,
            session.dbManager,
            domain,
            { id, data, error in perItemBox.value(id, data, error) },
            log,
            { error in
                defer { operation.finish() }
                finalBox.value(error)
            }
        )
        let stopped = cancellation.withLock { state in
            state.progress = progress
            return state.cancelled
        }
        if stopped {
            progress.cancel()
        }
        return progress
    }
}

private struct ThumbnailingUncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
}
