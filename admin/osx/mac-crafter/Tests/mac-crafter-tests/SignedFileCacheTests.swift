// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import mac_crafter

struct SignedFileCacheTests {
    private let identity = "Apple Development: Iva Horn (U949586L5B)"

    private func makeCache() -> SignedFileCache {
        SignedFileCache(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString))
    }

    private func makeItem(_ name: String, contents: String, in directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func makeBundle(_ name: String, files: [String: String], in directory: URL) throws -> URL {
        let bundle = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)

        for (relativePath, contents) in files {
            let file = bundle.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try contents.write(to: file, atomically: true, encoding: .utf8)
        }

        return bundle
    }

    // MARK: - cacheKey

    @Test
    func cacheKeyIsStableForIdenticalContent() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)

        let item = try makeItem("lib.dylib", contents: "binary-content", in: directory)
        let key1 = try await makeCache().cacheKey(for: item, codeSignIdentity: identity, entitlements: nil)
        let key2 = try await makeCache().cacheKey(for: item, codeSignIdentity: identity, entitlements: nil)

        #expect(key1 == key2)
    }

    @Test
    func cacheKeyChangesWithContent() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)

        let item = try makeItem("lib.dylib", contents: "binary-content", in: directory)
        let key1 = try await makeCache().cacheKey(for: item, codeSignIdentity: identity, entitlements: nil)

        try "changed-content".write(to: item, atomically: true, encoding: .utf8)
        let key2 = try await makeCache().cacheKey(for: item, codeSignIdentity: identity, entitlements: nil)

        #expect(key1 != key2)
    }

    @Test
    func cacheKeyChangesWithIdentityAndEntitlements() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)

        let item = try makeItem("lib.dylib", contents: "binary-content", in: directory)
        let entitlements = try makeItem("app.entitlements", contents: "<plist/>", in: directory)

        let base = try await makeCache().cacheKey(for: item, codeSignIdentity: identity, entitlements: nil)
        let otherIdentity = try await makeCache().cacheKey(
            for: item,
            codeSignIdentity: "Developer ID Application: Nextcloud GmbH (NKUJUXUJ3B)",
            entitlements: nil
        )
        let withEntitlements = try await makeCache().cacheKey(for: item, codeSignIdentity: identity, entitlements: entitlements)

        #expect(base != otherIdentity)
        #expect(base != withEntitlements)

        try "<plist>changed</plist>".write(to: entitlements, atomically: true, encoding: .utf8)
        let changedEntitlements = try await makeCache().cacheKey(for: item, codeSignIdentity: identity, entitlements: entitlements)

        #expect(withEntitlements != changedEntitlements)
    }

    @Test
    func cacheKeyIgnoresCodeSignatureDirectories() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)

        var files = ["Contents/MacOS/Binary": "binary-content"]
        let bundle = try makeBundle("Ext.appex", files: files, in: directory)

        let key1 = try await makeCache().cacheKey(for: bundle, codeSignIdentity: identity, entitlements: nil)

        // A fresh install leaves the previous build's signature behind; it must not change the key.
        files["Contents/_CodeSignature/CodeResources"] = "stale-signature"
        let resignable = try makeBundle("Ext.appex", files: files, in: directory)
        let key2 = try await makeCache().cacheKey(for: resignable, codeSignIdentity: identity, entitlements: nil)

        #expect(key1 == key2)
    }

    @Test
    func cacheKeyCoversNestedBundleContent() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)

        let bundle = try makeBundle("Ext.appex", files: ["Contents/MacOS/Binary": "one"], in: directory)
        let key1 = try await makeCache().cacheKey(for: bundle, codeSignIdentity: identity, entitlements: nil)

        try "two".write(
            to: bundle.appendingPathComponent("Contents/MacOS/Binary"),
            atomically: true,
            encoding: .utf8
        )
        let key2 = try await makeCache().cacheKey(for: bundle, codeSignIdentity: identity, entitlements: nil)

        #expect(key1 != key2)
    }

    @Test
    func cacheKeyOfBundleCoversNestedSignaturesButNotOwn() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)

        // App bundle with a nested extension that carries a signature.
        let app = try makeBundle("App.app", files: [
            "Contents/MacOS/App": "app-binary",
            "Contents/PlugIns/Ext.appex/Contents/MacOS/Ext": "ext-binary",
            "Contents/PlugIns/Ext.appex/Contents/_CodeSignature/CodeResources": "signature-v1"
        ], in: directory)

        let cache = makeCache()
        let key1 = try await cache.cacheKey(for: app, codeSignIdentity: identity, entitlements: nil)

        // The app's own stale _CodeSignature (left behind by a fresh install) must not
        // change the key...
        try makeBundle("App.app", files: [
            "Contents/MacOS/App": "app-binary",
            "Contents/PlugIns/Ext.appex/Contents/MacOS/Ext": "ext-binary",
            "Contents/PlugIns/Ext.appex/Contents/_CodeSignature/CodeResources": "signature-v1",
            "Contents/_CodeSignature/CodeResources": "stale-app-signature"
        ], in: directory)
        let key2 = try await cache.cacheKey(for: app, codeSignIdentity: identity, entitlements: nil)

        #expect(key1 == key2)

        // ...but a re-signed nested extension must: the parent's seal covers it, and a parent
        // cache hit must not restore the old nested signature over the fresh one.
        try "signature-v2".write(
            to: app.appendingPathComponent("Contents/PlugIns/Ext.appex/Contents/_CodeSignature/CodeResources"),
            atomically: true,
            encoding: .utf8
        )
        let key3 = try await cache.cacheKey(for: app, codeSignIdentity: identity, entitlements: nil)

        #expect(key1 != key3)
    }

    // MARK: - store / restore / prune

    @Test
    func restoreReturnsFalseForUnknownKey() async throws {
        let cache = SignedFileCache(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString))
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("lib.dylib")

        #expect(try await cache.restore(key: "nonexistent", to: target) == false)
    }

    @Test
    func storeThenRestoreRoundTripsSignedCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cacheDirectory = root.appendingPathComponent("cache")
        let cache = SignedFileCache(directory: cacheDirectory)

        let unsigned = try makeItem("lib.dylib", contents: "unsigned", in: root)
        let key = try await makeCache().cacheKey(for: unsigned, codeSignIdentity: identity, entitlements: nil)

        // Simulate signing, then store the signed copy.
        try "signed".write(to: unsigned, atomically: true, encoding: .utf8)
        try await cache.store(key: key, from: unsigned)

        // Next build installs the unsigned content again.
        try "unsigned".write(to: unsigned, atomically: true, encoding: .utf8)
        #expect(try await cache.restore(key: key, to: unsigned) == true)
        #expect(try String(contentsOf: unsigned, encoding: .utf8) == "signed")
    }

    @Test
    func pruneUnusedDeletesOnlyStaleEntries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cacheDirectory = root.appendingPathComponent("cache")
        let cache = SignedFileCache(directory: cacheDirectory)

        let item = try makeItem("lib.dylib", contents: "content", in: root)
        let usedKey = try await makeCache().cacheKey(for: item, codeSignIdentity: identity, entitlements: nil)
        try await cache.store(key: usedKey, from: item)

        let stale = root.appendingPathComponent("stale.dylib")
        try "stale".write(to: stale, atomically: true, encoding: .utf8)
        let staleKey = try await makeCache().cacheKey(for: stale, codeSignIdentity: identity, entitlements: nil)
        try await cache.store(key: staleKey, from: stale)

        // Next build: a fresh cache over the same directory only touches the used entry.
        let nextRun = SignedFileCache(directory: cacheDirectory)
        try await nextRun.restore(key: usedKey, to: item)
        await nextRun.pruneUnused()

        #expect(FileManager.default.fileExists(atPath: cacheDirectory.appendingPathComponent(usedKey).path))
        #expect(FileManager.default.fileExists(atPath: cacheDirectory.appendingPathComponent(staleKey).path) == false)
    }

    @Test
    func restoreLeavesTargetIntactWhenCopyFails() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cacheDirectory = root.appendingPathComponent("cache")
        let cache = SignedFileCache(directory: cacheDirectory)

        let target = try makeItem("lib.dylib", contents: "original", in: root)
        let key = "broken-entry"

        // A cache entry that cannot be copied: the cache directory is read-only, so staging
        // the copy beside the destination fails.
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try "cached".write(to: cacheDirectory.appendingPathComponent(key), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: cacheDirectory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cacheDirectory.path) }

        var threw = false

        do {
            _ = try await cache.restore(key: key, to: target)
        } catch {
            threw = true
        }

        #expect(threw)
        #expect(try String(contentsOf: target, encoding: .utf8) == "original")
    }

    // MARK: - Warm-run benchmark over a bundle tree

    @Test
    func warmRunRestoresEveryUnchangedTargetFromCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cacheDirectory = root.appendingPathComponent(".signed-file-cache")

        // A realistic sign-target tree: app bundle, one extension with a framework, and
        // a batch of standalone dylibs, as signMainBundle would process them inside-out.
        var targets: [URL] = []
        targets.append(try makeBundle("Ext.appex", files: [
            "Contents/MacOS/Ext": "ext-binary",
            "Contents/Frameworks/Realm.framework/Realm": "realm-binary"
        ], in: root.appendingPathComponent("App.app/Contents/PlugIns")))
        targets.append(try makeBundle("App.app", files: [
            "Contents/MacOS/App": "app-binary",
            "Contents/PlugIns/Ext.appex/Contents/MacOS/Ext": "ext-binary",
            "Contents/PlugIns/Ext.appex/Contents/Frameworks/Realm.framework/Realm": "realm-binary"
        ], in: root))

        let dylibDir = root.appendingPathComponent("MacOS")
        for i in 0..<50 {
            targets.append(try makeItem("lib\(i).dylib", contents: "dylib-\(i)", in: dylibDir))
        }

        // Cold run: every target misses, gets "signed", and is stored.
        let cold = SignedFileCache(directory: cacheDirectory)
        var keys: [URL: String] = [:]

        for target in targets {
            let key = try await cold.cacheKey(for: target, codeSignIdentity: identity, entitlements: nil)
            keys[target] = key
            try await cold.store(key: key, from: target)
        }

        // Warm run over a fresh install: same content, fresh cache instance over the same
        // directory. Every target must hit, and pruning must keep exactly the used entries.
        let warm = SignedFileCache(directory: cacheDirectory)
        var hits = 0

        for target in targets {
            if try await warm.restore(key: keys[target]!, to: target) {
                hits += 1
            }
        }

        await warm.pruneUnused()

        #expect(hits == targets.count)
        #expect(try FileManager.default.contentsOfDirectory(atPath: cacheDirectory.path).count == targets.count)
    }

    @Test
    func cacheKeyOfSymlinkDependsOnLinkTargetNotFileContent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let target = try makeItem("lib.35.0.50.dylib", contents: "binary", in: root)
        let link = root.appendingPathComponent("lib.dylib")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "lib.35.0.50.dylib")

        let key1 = try await makeCache().cacheKey(for: link, codeSignIdentity: identity, entitlements: nil)

        try "changed".write(to: target, atomically: true, encoding: .utf8)
        let key2 = try await makeCache().cacheKey(for: link, codeSignIdentity: identity, entitlements: nil)

        #expect(key1 == key2)
    }
}
