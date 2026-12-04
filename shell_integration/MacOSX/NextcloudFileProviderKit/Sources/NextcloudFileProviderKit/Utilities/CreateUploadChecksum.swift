// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: LGPL-3.0-or-later

import CryptoKit
import Foundation
import NextcloudKit

enum CreateUploadChecksum {
    private static let readBufferSize = 1024 * 1024

    static func header(forFileAt path: String, cancellation: NetworkOperationCancellation) throws -> String {
        let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? file.close() }

        var hash = SHA256()
        while true {
            let readBuffer = try autoreleasepool {
                try cancellation.checkCancellation()
                try Task.checkCancellation()
                guard let bytes = try file.read(upToCount: readBufferSize), !bytes.isEmpty else { return false }
                hash.update(data: bytes)
                return true
            }
            guard readBuffer else { break }
        }
        return header(forDigest: Data(hash.finalize()))
    }

    static func header(forDigest digest: Data) -> String {
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "SHA256:\(hex)"
    }

    static func listedSHA256(_ checksums: [String]) -> Data? {
        let prefix = "sha256:"
        let hexLength = SHA256.Digest.byteCount * 2
        let sha256 = Set(checksums.filter { $0.hasPrefix(prefix) })
        guard sha256.count == 1, let checksum = sha256.first else { return nil }
        let hex = checksum.dropFirst(prefix.count)
        guard hex.utf8.count == hexLength,
              hex.allSatisfy(\.isHexDigit)
        else { return nil }

        var digest = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let end = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index ..< end], radix: 16) else { return nil }
            digest.append(byte)
            index = end
        }
        return digest
    }

    static func listed(
        metadata: SendableItemMetadata,
        responseBody: Data?
    ) -> (checksums: [String], size: Int64?, modificationDate: Date?)? {
        guard let responseBody else {
            let checksums = metadata.checksums.split(whereSeparator: \.isWhitespace)
                .map { $0.lowercased() }
            return (checksums, nil, nil)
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
        return (checksums, size, modificationDate)
    }
}
