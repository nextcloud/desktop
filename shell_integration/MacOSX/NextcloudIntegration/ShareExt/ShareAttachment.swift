//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import UniformTypeIdentifiers

struct ShareAttachment: Sendable {
    let fileURL: URL
    let fileName: String

    enum Failure: LocalizedError {
        case cannotRead
        case notAFile(String)

        var errorDescription: String? {
            switch self {
            case .cannotRead:
                String(localized: "Could not read the shared attachment.")
            case .notAFile(let name):
                //: The placeholder is the name of the shared item, for example a folder.
                String(localized: "“\(name)” is not a regular file. Only files can be uploaded.")
            }
        }
    }

    static func stage(_ provider: NSItemProvider, in directory: URL) async throws -> ShareAttachment {
        let fileURLType = UTType.fileURL.identifier
        let suggestedName = provider.suggestedName
        var lastError: any Error = Failure.cannotRead
        if provider.hasItemConformingToTypeIdentifier(fileURLType) {
            do {
                return try await load { complete in
                    provider.loadItem(forTypeIdentifier: fileURLType) { item, error in
                        complete(Result {
                            if let error { throw error }
                            let url = (item as? URL) ?? (item as? Data).flatMap {
                                URL(dataRepresentation: $0, relativeTo: nil)
                            }
                            return try copy(url, to: directory)
                        })
                    }
                    return nil
                }
            } catch let failure as Failure {
                if case .notAFile = failure { throw failure }
                lastError = failure
            } catch {
                try Task.checkCancellation()
                lastError = error
            }
        }

        // Item providers can offer a concrete representation such as JPEG without offering public.data.
        let types = provider.registeredTypeIdentifiers.filter {
            $0 != fileURLType && UTType($0)?.conforms(to: .data) == true
        }
        for type in types {
            do {
                return try await load { complete in
                    provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                        complete(Result {
                            if let error { throw error }
                            // The file representation is only valid until this callback returns.
                            return try copy(url, to: directory, suggestedName: suggestedName)
                        })
                    }
                }
            } catch {
                try Task.checkCancellation()
                lastError = error
            }
        }
        throw lastError
    }

    private static func copy(
        _ source: URL?,
        to directory: URL,
        suggestedName: String? = nil
    ) throws -> ShareAttachment {
        guard let source, source.isFileURL else { throw Failure.cannotRead }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw Failure.notAFile(source.lastPathComponent)
        }

        let fileURL = directory.appendingPathComponent(source.lastPathComponent, isDirectory: false)
        try FileManager.default.copyItem(at: source, to: fileURL)

        let fileName: String
        if let suggestedName,
           !suggestedName.isEmpty,
           suggestedName != ".",
           suggestedName != "..",
           !suggestedName.contains("/"),
           !suggestedName.contains("\0") {
            fileName = (suggestedName as NSString).pathExtension.isEmpty && !source.pathExtension.isEmpty
                ? suggestedName + "." + source.pathExtension
                : suggestedName
        } else {
            fileName = source.lastPathComponent
        }
        return ShareAttachment(fileURL: fileURL, fileName: fileName)
    }

    private static func load(
        _ start: (@escaping @Sendable (Result<ShareAttachment, any Error>) -> Void) -> Progress?
    ) async throws -> ShareAttachment {
        try Task.checkCancellation()
        let (stream, continuation) = AsyncThrowingStream<ShareAttachment, Error>.makeStream()
        let progress = start { result in
            continuation.yield(with: result)
            continuation.finish()
        }

        return try await withTaskCancellationHandler {
            var iterator = stream.makeAsyncIterator()
            guard let attachment = try await iterator.next() else { throw CancellationError() }
            try Task.checkCancellation()
            return attachment
        } onCancel: {
            continuation.finish()
            progress?.cancel()
        }
    }
}
