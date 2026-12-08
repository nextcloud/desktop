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
/// these entitlements"; anything else misses and is signed normally. For bundles the key also
/// covers the nested signatures, so a re-signed child always invalidates its parent's entry.
///
/// The final `codesign --verify --deep --strict` pass over the bundle remains a tripwire against
/// corrupt cache entries; it cannot catch a self-consistent stale bundle, which is why the keys
/// above cover nested signatures.
///
actor SignedFileCache {
    private let directory: URL
    private var usedKeys: Set<String> = []
    private var hashMemo: [String: [UInt8]] = [:]

    init(directory: URL) {
        self.directory = directory
    }

    ///
    /// The cache key for a sign target: the hash of its content plus the signing
    /// identity and the entitlements manifest, so a different identity or entitlements never
    /// reuse a cached signature. The target's own `_CodeSignature` directory is excluded — a
    /// freshly installed file still carries the previous build's signature, which must not
    /// change the key — but for bundles the nested `_CodeSignature` directories are included:
    /// a parent bundle is keyed only after its children were signed or restored, and its seal
    /// covers their effective signatures. Excluding them would let a parent cache hit restore
    /// a stale nested signature over a freshly signed child.
    ///
    func cacheKey(for location: URL, codeSignIdentity: String, entitlements: URL?) throws -> String {
        var hasher = SHA256()
        hasher.update(data: Data("mac-crafter-signed-file-cache-v2".utf8))
        hasher.update(data: Data(codeSignIdentity.utf8))

        if let entitlements {
            hasher.update(data: try Data(contentsOf: entitlements))
        }

        if (try location.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true {
            // Fresh memo per bundle: bundle hashes include nested _CodeSignature content,
            // plain file hashes do not, so the two must not share memoized subtrees.
            var memo: [String: [UInt8]] = [:]
            hasher.update(data: try Self.subtreeHash(of: location, relativeTo: nil, memo: &memo, includeNestedCodeSignatures: true))
        } else {
            hasher.update(data: try subtreeHash(of: location, relativeTo: nil))
        }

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

        // Stage the copy beside the destination and replace the target only after staging
        // succeeded: a failed copy must leave the existing target in place to sign.
        let staged = directory.appendingPathComponent(".staged-\(key)")
        try? FileManager.default.removeItem(at: staged)
        try cloneOrCopy(entry, to: staged)

        if FileManager.default.fileExists(atPath: location.path) {
            try FileManager.default.removeItem(at: location)
        }

        do {
            try FileManager.default.moveItem(at: staged, to: location)
        } catch {
            // The cache and the image can live on different volumes.
            try FileManager.default.copyItem(at: staged, to: location)
            try? FileManager.default.removeItem(at: staged)
        }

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
    /// on its own. With `includeNestedCodeSignatures`, `_CodeSignature` directories below the
    /// root are hashed as well; only the root's own `_CodeSignature` stays excluded.
    ///
    private func subtreeHash(of url: URL, relativeTo base: URL?) throws -> [UInt8] {
        try Self.subtreeHash(of: url, relativeTo: base, memo: &hashMemo)
    }

    private static func subtreeHash(of url: URL, relativeTo base: URL?, memo: inout [String: [UInt8]], includeNestedCodeSignatures: Bool = false, depth: Int = 0) throws -> [UInt8] {
        if let memoized = memo[url.path] {
            return memoized
        }

        // The root bundle's own _CodeSignature (at the bundle root or in its Contents/) is
        // excluded: a fresh install still carries the previous build's signature there. Nested
        // ones are included when asked for, because a parent's seal covers the children's
        // signatures. Depth is counted from the root, not via path strings, because enumerated
        // child paths need not share the root's path prefix (/var vs /private/var).
        if url.lastPathComponent == "_CodeSignature",
           includeNestedCodeSignatures == false || depth <= 2 {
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
                hasher.update(data: try subtreeHash(of: child, relativeTo: base ?? url, memo: &memo, includeNestedCodeSignatures: includeNestedCodeSignatures, depth: depth + 1))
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
