//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

private let defaultChunkSize = 64

extension RandomAccessCollection {
    /// Chunks a collection into an array of its subsequences.
    /// - Parameter size: The size of each chunk.
    /// - Returns: An array of subsequences (e.g., ArraySlice).
    func chunked(into size: Int = defaultChunkSize) -> [SubSequence] {
        guard size > 0 else { return [] } // Avoid invalid chunk sizes
        var chunks: [SubSequence] = []
        chunks.reserveCapacity(Int(count) / size + 1)

        var currentIndex = startIndex
        while currentIndex < endIndex {
            let nextIndex = index(currentIndex, offsetBy: size, limitedBy: endIndex) ?? endIndex
            chunks.append(self[currentIndex ..< nextIndex])
            currentIndex = nextIndex
        }
        return chunks
    }

    /// Chunks the collection and applies a transformation to each element.
    func chunkedMap<T>(into size: Int = defaultChunkSize, transform: (Element) -> T) -> [[T]] {
        chunked(into: size).map { chunk in
            chunk.map(transform)
        }
    }

    /// Performs an asynchronous `forEach` operation on the collection in concurrent chunks.
    func concurrentChunkedForEach(into size: Int = defaultChunkSize, operation: @escaping @Sendable (Element) async -> Void) async where Element: Sendable {
        await withTaskGroup(of: Void.self) { group in
            for chunk in chunked(into: size) {
                let chunkArray = Array(chunk)
                group.addTask(operation: { @Sendable in
                    for element in chunkArray {
                        await operation(element)
                    }
                })
            }
        }
    }

    /// Performs an asynchronous `compactMap` operation on the collection in concurrent chunks.
    func concurrentChunkedCompactMap<T: Sendable>(into size: Int = defaultChunkSize, transform: @escaping @Sendable (Element) throws -> T?) async throws -> [T] where Element: Sendable {
        try await withThrowingTaskGroup(of: (Int, [T]).self) { group in
            let chunks = chunked(into: size)
            var results = Array(repeating: [T](), count: chunks.count)

            for (index, chunk) in chunks.enumerated() {
                let chunkArray = Array(chunk) // Convert to Array to ensure Sendable

                group.addTask(operation: { @Sendable in
                    let mapped = try chunkArray.compactMap(transform)
                    return (index, mapped)
                })
            }

            for try await (index, mapped) in group {
                results[index] = mapped
            }

            return results.flatMap(\.self)
        }
    }
}
