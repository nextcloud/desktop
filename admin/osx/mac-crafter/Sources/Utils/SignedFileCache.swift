// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import CryptoKit
import Foundation

///
/// Cache of signed build outputs, keyed by the hash of the unsigned content.
///
/// Every build reinstalls the build outputs into the app image, which destroys the signatures of
/// the previous build, so signatures cannot simply be verified and skipped. This cache keeps a
/// signed copy of every sign target and restores it when the unsigned content is byte-identical to
/// what was signed before, which is the case for everything a warm build did not recompile. A cache
/// hit is therefore equivalent to "this exact content was already signed with this identity and
/// these entitlements"; anything else misses and is signed normally.
///
/// The final `codesign --verify --deep --strict` pass over the bundle remains the tripwire: a
/// stale or corrupt cache entry cannot produce a bundle that passes it.
///
actor SignedFileCache {
    private let directory: URL
    private var usedKeys: Set<String> = []
    private var hashMemo: [String: [UInt8]] = [:]

    init(directory: URL) {
        self.directory = directory
    }

    ///
    /// The cache key for a sign target: the hash of its unsigned content plus the signing
    /// identity and the entitlements manifest, so a different identity or entitlements never
    /// reuse a cached signature. `_CodeSignature` directories are excluded, matching what
    /// `codesign` itself seals; a freshly installed file still carries the previous build's
    /// `_CodeSignature`, which must not change the key.
    ///
    func cacheKey(for location: URL, codeSignIdentity: String, entitlements: URL?) throws -> String {
        var hasher = SHA256()
        hasher.update(data: Data("mac-crafter-signed-file-cache-v1".utf8))
        hasher.update(data: Data(codeSignIdentity.utf8))

        if let entitlements {
            hasher.update(data: try Data(contentsOf: entitlements))
        }

        hasher.update(data: try subtreeHash(of: location, relativeTo: nil))

        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    ///
    /// Copy the cached signed copy for `key` over `location`.
    ///
    /// - Returns: `true` on a cache hit, `false` when no entry exists for `key`.
    ///
    func restore(key: String, to location: URL) throws -> Bool {
        let entry = directory.appendingPathComponent(key)

        guard FileManager.default.fileExists(atPath: entry.path) else {
            return false
        }

        if FileManager.default.fileExists(atPath: location.path) {
            try FileManager.default.removeItem(at: location)
        }

        try cloneOrCopy(entry, to: location)
        usedKeys.insert(key)

        return true
    }

    ///
    /// Store the signed item at `location` under `key`.
    ///
    func store(key: String, from location: URL) throws {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let entry = directory.appendingPathComponent(key)
        try? FileManager.default.removeItem(at: entry)
        try cloneOrCopy(location, to: entry)
        usedKeys.insert(key)
    }

    ///
    /// Delete all cache entries that were not used in this run.
    ///
    func pruneUnused() {
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return
        }

        for item in items where !usedKeys.contains(item) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(item))
        }
    }

    // MARK: - Private

    ///
    /// Clone `source` onto `destination` with APFS copy-on-write, which is effectively instant for
    /// whole bundles, and fall back to a regular copy when cloning is not possible (symlinks,
    /// cross-device). The clone shares blocks with the cache entry until either side is modified,
    /// which is fine: signing the restored file copy-on-writes, and the cache entry stays intact.
    ///
    private func cloneOrCopy(_ source: URL, to destination: URL) throws {
        let resourceValues = try source.resourceValues(forKeys: [.isSymbolicLinkKey])

        if resourceValues.isSymbolicLink != true,
           clonefile(source.path, destination.path, 0) == 0 {
            return
        }

        try FileManager.default.copyItem(at: source, to: destination)
    }

    ///
    /// SHA-256 hex digest of everything below `url`, relative to `url` itself. `_CodeSignature`
    /// directories are excluded, matching what `codesign` itself seals.
    ///
    static func subtreeDigest(of url: URL) throws -> String {
        var memo: [String: [UInt8]] = [:]
        var hasher = SHA256()
        hasher.update(data: try subtreeHash(of: url, relativeTo: nil, memo: &memo))

        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    ///
    /// Hash of everything below `url`, relative to `base`. Subtree hashes are memoized per path,
    /// so hashing the app bundle does not re-read every nested framework that was already hashed
    /// on its own.
    ///
    private func subtreeHash(of url: URL, relativeTo base: URL?) throws -> [UInt8] {
        try Self.subtreeHash(of: url, relativeTo: base, memo: &hashMemo)
    }

    private static func subtreeHash(of url: URL, relativeTo base: URL?, memo: inout [String: [UInt8]]) throws -> [UInt8] {
        if let memoized = memo[url.path] {
            return memoized
        }

        if url.lastPathComponent == "_CodeSignature" {
            return []
        }

        let fileManager = FileManager.default
        let resourceKeys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]

        var hasher = SHA256()
        hasher.update(data: Data(relativePath(of: url, base: base).utf8))

        let resourceValues = try url.resourceValues(forKeys: Set(resourceKeys))

        if resourceValues.isSymbolicLink == true {
            hasher.update(data: Data("symlink".utf8))
            hasher.update(data: Data(try fileManager.destinationOfSymbolicLink(atPath: url.path).utf8))
        } else if resourceValues.isDirectory == true {
            hasher.update(data: Data("directory".utf8))

            let children = try fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: resourceKeys)
                .sorted { $0.lastPathComponent < $1.lastPathComponent }

            for child in children {
                hasher.update(data: try subtreeHash(of: child, relativeTo: base ?? url, memo: &memo))
            }
        } else {
            hasher.update(data: Data("file".utf8))

            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }

            while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
        }

        let digest = Array(hasher.finalize())
        memo[url.path] = digest

        return digest
    }

    private static func relativePath(of url: URL, base: URL?) -> String {
        if let base {
            return String(url.path.dropFirst(base.path.count + 1))
        }

        return url.lastPathComponent
    }
}
