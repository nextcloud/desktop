//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
@testable import ShareExtCore
import Testing
import UniformTypeIdentifiers

struct ShareAttachmentTests {
    @Test(arguments: [false, true])
    func stagesAConcreteJPEGRepresentation(fileURLUnavailable: Bool) async throws {
        let bytes = Data([0xff, 0xd8, 0xff, 0xd9])
        let provider = NSItemProvider()
        provider.suggestedName = "Photo.jpg"
        if fileURLUnavailable {
            provider.registerItem(forTypeIdentifier: UTType.fileURL.identifier) { reply, _, _ in
                reply?(nil, CocoaError(.fileReadUnknown))
            }
        }
        provider.registerDataRepresentation(forTypeIdentifier: UTType.jpeg.identifier, visibility: .all) { reply in
            reply(bytes, nil)
            return nil
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let attachment = try await ShareAttachment.stage(provider, in: directory)
        #expect(attachment.fileName == "Photo.jpg")
        #expect(try Data(contentsOf: attachment.fileURL) == bytes)
    }

    @Test func rejectsAnItemWithoutAFileRepresentation() async {
        let provider = NSItemProvider()
        await #expect(throws: ShareAttachment.Failure.self) {
            try await ShareAttachment.stage(provider, in: FileManager.default.temporaryDirectory)
        }
    }

    @Test func cancellingAProviderLoadDoesNotReturnAnAttachment() async throws {
        let (requests, continuation) = AsyncStream<Void>.makeStream()
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.jpeg.identifier, visibility: .all) { reply in
            let progress = Progress(totalUnitCount: 1)
            progress.cancellationHandler = { reply(nil, CocoaError(.userCancelled)) }
            continuation.yield()
            continuation.finish()
            return progress
        }

        let staging = Task { try await ShareAttachment.stage(provider, in: FileManager.default.temporaryDirectory) }
        var requestsIterator = requests.makeAsyncIterator()
        _ = await requestsIterator.next()
        staging.cancel()
        await #expect(throws: CancellationError.self) { try await staging.value }
    }
}
