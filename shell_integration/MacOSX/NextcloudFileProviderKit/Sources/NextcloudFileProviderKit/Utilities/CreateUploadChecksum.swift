// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: LGPL-3.0-or-later

import CryptoKit
import Foundation
import NextcloudKit

struct CreateUploadChecksum {
    let checksums: [String]
    let size: Int64?
    let modificationDate: Date?

    func contains(digest: String) -> Bool {
        guard let header = Self.header(forBase64Digest: digest) else { return false }
        return checksums.contains(header.lowercased())
    }

    /// Nextcloud reports the DAV modification time to whole seconds.
    func matchesMetadata(size: Int64, modifiedAt date: Date?, savedDate: Date? = nil) -> Bool {
        guard self.size == size,
              let date,
              date.timeIntervalSince1970 > 0,
              let seconds = modificationDate?.timeIntervalSince1970,
              seconds == date.timeIntervalSince1970.rounded(.towardZero)
        else { return false }
        guard let savedDate else { return true }
        return seconds > 0 && seconds == savedDate.timeIntervalSince1970.rounded(.towardZero)
    }

    private static let readBufferSize = 1024 * 1024

    static func header(forFileAt path: String, cancellation: NetworkOperationCancellation) throws -> String {
        let (digest, _) = try digest(forFileAt: URL(fileURLWithPath: path)) {
            try cancellation.checkCancellation()
            try Task.checkCancellation()
        }
        return header(for: digest)
    }

    static func header(forBase64Digest digest: String) -> String? {
        guard let bytes = Data(base64Encoded: digest), bytes.count == SHA256.Digest.byteCount else { return nil }
        return header(for: bytes)
    }

    private static func header(for digest: Data) -> String {
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "SHA256:\(hex)"
    }

    /// Read a file once to get its SHA-256 digest and the size of the same bytes.
    ///
    /// - Parameters:
    ///   - url: The local file to read.
    ///   - checkCancellation: A check that may throw before each read.
    /// - Returns: The raw digest and the number of bytes hashed.
    /// - Throws: A file error or an error from `checkCancellation`.
    static func digest(forFileAt url: URL, checkCancellation: () throws -> Void) throws -> (digest: Data, size: Int64) {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }

        var hash = SHA256()
        var size: Int64 = 0
        while true {
            let byteCount = try autoreleasepool {
                try checkCancellation()
                guard let bytes = try file.read(upToCount: readBufferSize), !bytes.isEmpty else { return 0 }
                hash.update(data: bytes)
                return bytes.count
            }
            guard byteCount > 0 else { break }
            size += Int64(byteCount)
        }
        return (Data(hash.finalize()), size)
    }

    static func listed(
        metadata: SendableItemMetadata,
        responseBody: Data?
    ) -> Self? {
        guard let responseBody else {
            let checksums = metadata.checksums.split(whereSeparator: \.isWhitespace)
                .map { $0.lowercased() }
            return Self(checksums: checksums, size: nil, modificationDate: nil)
        }

        // NextcloudKit currently reads the checksum container's text and misses its child elements.
        let dav = "DAV:"
        let ownCloud = "http://owncloud.org/ns"
        guard !responseBody.isEmpty,
              let document = try? XMLDocument(data: responseBody, options: [.nodeLoadExternalEntitiesNever]),
              let responses = document.rootElement()?.elements(forLocalName: "response", uri: dav),
              responses.count == 1,
              let response = responses.first
        else {
            return nil
        }

        let properties = response.elements(forLocalName: "propstat", uri: dav).compactMap { propstat -> XMLElement? in
            let status = propstat.elements(forLocalName: "status", uri: dav).first?.stringValue
            guard status?.split(separator: " ").dropFirst().first == "200" else { return nil }
            return propstat.elements(forLocalName: "prop", uri: dav).first
        }
        guard properties.contains(where: { $0.elements(forLocalName: "id", uri: ownCloud).first?.stringValue == metadata.ocId }) else {
            return nil
        }

        let checksums = properties
            .flatMap { $0.elements(forLocalName: "checksums", uri: ownCloud) }
            .flatMap { $0.elements(forLocalName: "checksum", uri: ownCloud) }
            .compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        // NextcloudKit supplies defaults when DAV omits these properties.
        let size = properties.lazy.compactMap {
            $0.elements(forLocalName: "getcontentlength", uri: dav).first?.stringValue.flatMap { Int64($0) }
        }.first
        let modificationDate = properties.lazy.compactMap {
            $0.elements(forLocalName: "getlastmodified", uri: dav).first?.stringValue?
                .parsedDate(using: "EEE, dd MMM y HH:mm:ss zzz")
        }.first
        return Self(checksums: checksums, size: size, modificationDate: modificationDate)
    }
}
