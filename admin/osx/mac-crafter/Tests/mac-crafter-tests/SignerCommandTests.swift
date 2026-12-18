// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import mac_crafter

struct SignerCommandTests {
    private let location = URL(fileURLWithPath: "/build/NextcloudDev.app")

    @Test
    func omitsTimestampForDevelopmentIdentity() {
        let command = Signer.signCommand(
            for: location,
            codeSignIdentity: "Apple Development: Iva Horn (U949586L5B)",
            entitlements: nil
        )

        #expect(command.contains("--timestamp") == false)
        #expect(command.contains("--force"))
        #expect(command.contains("--options=runtime"))
        #expect(command.contains("--sign=\"Apple Development: Iva Horn (U949586L5B)\""))
        #expect(command.contains("--preserve-metadata=entitlements"))
    }

    @Test
    func keepsTimestampForDeveloperIDIdentity() {
        let command = Signer.signCommand(
            for: location,
            codeSignIdentity: "Developer ID Application: Nextcloud GmbH (NKUJUXUJ3B)",
            entitlements: nil
        )

        #expect(command.contains("--timestamp"))
    }

    @Test
    func usesEntitlementsWhenProvided() {
        let entitlements = URL(fileURLWithPath: "/build/macosx.entitlements")
        let command = Signer.signCommand(
            for: location,
            codeSignIdentity: "Apple Development: Iva Horn (U949586L5B)",
            entitlements: entitlements
        )

        #expect(command.contains("--entitlements=\"/build/macosx.entitlements\""))
        #expect(command.contains("--preserve-metadata") == false)
    }

    @Test
    func signSkipsSymlinkLocations() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let target = root.appendingPathComponent("lib.35.0.50.dylib")
        try "binary".write(to: target, atomically: true, encoding: .utf8)

        let link = root.appendingPathComponent("lib.dylib")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "lib.35.0.50.dylib")

        // Signing a link must not touch the target: codesign would follow the link and
        // re-sign the target under a different path, changing its bytes and cache key.
        try await Signer.sign(at: link, with: "Apple Development: Iva Horn (U949586L5B)", entitlements: nil)

        #expect(try String(contentsOf: target, encoding: .utf8) == "binary")
    }

    @Test
    func signSkipsMissingLocations() async throws {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("Downloader.xpc")

        // Must not throw: the target is absent, not failed.
        try await Signer.sign(at: missing, with: "No Such Signing Identity", entitlements: nil)
    }

    @Test
    func failedSignThrowsAndDoesNotPoisonCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let target = root.appendingPathComponent("lib.dylib")
        try "binary".write(to: target, atomically: true, encoding: .utf8)

        let cacheDirectory = root.appendingPathComponent("cache")
        let cache = SignedFileCache(directory: cacheDirectory)

        var threw = false

        do {
            try await Signer.sign(at: target, with: "No Such Signing Identity", entitlements: nil, cache: cache)
        } catch {
            threw = true
        }

        #expect(threw)

        // The failed signing must not have published a cache entry for the retry.
        let entries = try? FileManager.default.contentsOfDirectory(atPath: cacheDirectory.path)
        #expect(entries?.isEmpty ?? true)
    }
}
