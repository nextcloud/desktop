// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing
import TestInterface

struct CreateUploadChecksumTests {
    private static let fileID = "00000027instanceid"
    private static let expectedChecksum = "SHA256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    private let metadata = SendableItemMetadata(
        ocId: CreateUploadChecksumTests.fileID,
        fileName: "document.txt",
        account: Account(user: "tester", id: "tester", serverUrl: "https://example.invalid", password: "")
    )

    @Test
    func hashesEveryBufferIncludingPartialFinalRead() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var contents = Data(repeating: 0, count: 2 * 1024 * 1024)
        contents.append(contentsOf: "abc".utf8)
        try contents.write(to: url)
        let cancellation = NetworkOperationCancellation(log: FileProviderLogMock())

        let checksum = try CreateUploadChecksum.header(forFileAt: url.path, cancellation: cancellation)

        #expect(checksum == "SHA256:05e2cd266f51e241ce44af973299bedf0e786c9498ae49f0068e1194b3f55f2e")

        cancellation.cancel()
        #expect(throws: CocoaError(.userCancelled)) {
            try CreateUploadChecksum.header(forFileAt: url.path, cancellation: cancellation)
        }
    }

    @Test
    func matchesNestedChecksumWithSameFileID() {
        let body = response(checksum: Self.expectedChecksum)

        #expect(CreateUploadChecksum.listed(metadata: metadata, responseBody: body)?.checksums == [Self.expectedChecksum.lowercased()])
    }

    @Test
    func ignoresMatchingChecksumForAnotherFileID() {
        let body = response(checksum: Self.expectedChecksum, fileID: "00000028instanceid")

        #expect(CreateUploadChecksum.listed(metadata: metadata, responseBody: body) == nil)
    }

    @Test
    func ignoresMatchingChecksumInFailedProperties() {
        let body = response(checksum: Self.expectedChecksum, status: "HTTP/1.1 404 Not Found")
        var metadata = metadata
        metadata.checksums = Self.expectedChecksum

        #expect(CreateUploadChecksum.listed(metadata: metadata, responseBody: body) == nil)
    }

    @Test
    func distinguishesMissingChecksumFromInvalidResponse() {
        #expect(CreateUploadChecksum.listed(metadata: metadata, responseBody: response(checksum: nil))?.checksums == [])
        #expect(CreateUploadChecksum.listed(metadata: metadata, responseBody: Data()) == nil)
    }

    private func response(checksum: String?, fileID: String = CreateUploadChecksumTests.fileID, status: String = "HTTP/1.1 200 OK") -> Data {
        let checksums = checksum.map { "<oc:checksums><oc:checksum>\($0)</oc:checksum></oc:checksums>" } ?? ""
        return Data("""
        <?xml version="1.0"?>
        <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
            <d:response>
                <d:href>/remote.php/dav/files/tester/document.txt</d:href>
                <d:propstat>
                    <d:prop>
                        <oc:id>\(fileID)</oc:id>
                        \(checksums)
                    </d:prop>
                    <d:status>\(status)</d:status>
                </d:propstat>
            </d:response>
        </d:multistatus>
        """.utf8)
    }
}
