//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

///
/// Signing features.
///
protocol Signing {
    static func sign(at location: URL, with codeSignIdentity: String, entitlements: URL?, cache: SignedFileCache?) async throws
}

///
/// Used as a namespace for stateless signing methods.
///
enum Signer: Signing {
    
    // MARK: - Private
    
    private static func findDynamicLibraries(at url: URL) throws -> [URL] {
        Log.info("Looking for dynamic libraries in \(url.path)")

        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil) else {
            throw MacCrafterError.environmentError("Failed to get enumerator for: \(url.path)")
        }
        
        let dynamicLibaries: [URL] = enumerator.compactMap { element in
            guard let candidate = element as? URL else {
                return nil
            }
            
            guard candidate.path.contains(".appex/") == false else {
                return nil
            }
            
            guard candidate.pathExtension == "dylib" else {
                return nil
            }

            Log.info("Found dynamic library: \(candidate.path)")
            return candidate
        }

        return dynamicLibaries
    }
    
    ///
    /// Find all extension bundles in the bundle at the given location.
    ///
    /// This assumes the internal structure of the bundle at the given location to have `Contents/PlugIns`.
    ///
    private static func findExtensions(at url: URL) throws -> [URL] {
        let pluginsLocation = url
            .appendingPathComponent("Contents")
            .appendingPathComponent("PlugIns")

        guard FileManager.default.fileExists(atPath: pluginsLocation.path) else {
            Log.info("No PlugIns directory found, skipping extension signing")
            return []
        }

        Log.info("Looking for extensions in \(pluginsLocation.path)")
        var items = try FileManager.default.contentsOfDirectory(at: pluginsLocation, includingPropertiesForKeys: nil)
        
        items.removeAll { item in
            if item.path.hasSuffix(".appex") {
                Log.info("Found extension bundle: \(item.path)")
                return false
            } else {
                Log.info("Skipping item that is not an extension bundle: \(item.path)")
                return true
            }
        }
        
        return items
    }

    ///
    /// Find all Service Management login item bundles in the bundle at the given location.
    ///
    /// This assumes the internal structure of the bundle at the given location to have
    /// `Contents/Library/LoginItems`.
    ///
    /// Login items have to be discovered and signed explicitly. Signing the outer app bundle
    /// does not reach them, and the outer sign is deliberately not `--deep`, so without this
    /// the FinderSync broker would ship unsigned — which notarization would reject and which
    /// would in any case make the sandboxed peers refuse to talk to it.
    ///
    private static func findLoginItems(at url: URL) throws -> [URL] {
        let loginItemsLocation = url
            .appendingPathComponent("Contents")
            .appendingPathComponent("Library")
            .appendingPathComponent("LoginItems")

        guard FileManager.default.fileExists(atPath: loginItemsLocation.path) else {
            Log.info("No LoginItems directory found, skipping login item signing")
            return []
        }

        Log.info("Looking for login items in \(loginItemsLocation.path)")
        var items = try FileManager.default.contentsOfDirectory(at: loginItemsLocation, includingPropertiesForKeys: nil)

        items.removeAll { item in
            if item.pathExtension == "app" {
                Log.info("Found login item bundle: \(item.path)")
                return false
            } else {
                Log.info("Skipping item that is not a login item bundle: \(item.path)")
                return true
            }
        }

        return items
    }

    ///
    /// Fail the build if a login item's `CFBundleIdentifier` does not equal its wrapper filename.
    ///
    /// A Service Management login item is addressed by bundle identifier, and its wrapper has to
    /// be named after that identifier. When the two disagree, `SMAppService` cannot resolve the
    /// item: both `-status` and `-registerAndReturnError:` fail with EINVAL, the client logs
    /// "Unable to find service status … error: 22", no launchd job is ever created, and any
    /// extension then loops forever against a Mach service that does not exist.
    ///
    /// None of that is visible at build time.
    /// Checking the built bundle is the only place the disagreement is observable.
    ///
    private static func assertLoginItemIdentifierMatchesFilename(_ loginItem: URL) throws {
        let plist = loginItem
            .appendingPathComponent("Contents")
            .appendingPathComponent("Info.plist")

        guard let contents = NSDictionary(contentsOf: plist),
              let identifier = contents["CFBundleIdentifier"] as? String
        else {
            throw MacCrafterError.signing("Could not read CFBundleIdentifier from: \(plist.path)")
        }

        let expected = loginItem.deletingPathExtension().lastPathComponent

        guard identifier == expected else {
            throw MacCrafterError.signing("""
                Login item bundle identifier does not match its wrapper filename, so \
                SMAppService will not be able to register it: \
                CFBundleIdentifier is "\(identifier)" but the wrapper is "\(expected).app". \
                Check that the login item's Info.plist uses $(PRODUCT_BUNDLE_IDENTIFIER) rather \
                than spelling the identifier out.
                """)
        }

        Log.info("Login item identifier matches its wrapper filename: \(identifier)")
    }

    ///
    /// Find all framework bundles in the bundle at the given location.
    ///
    /// This assumes the internal structure of the bundle at the given location to have `Contents/Frameworks`.
    ///
    private static func findFrameworks(at url: URL) throws -> [URL] {
        let frameworksLocation = url
            .appendingPathComponent("Contents")
            .appendingPathComponent("Frameworks")

        Log.info("Looking for frameworks in \(frameworksLocation.path)")

        guard FileManager.default.fileExists(atPath: frameworksLocation.path) else {
            Log.info("No Frameworks directory found, skipping")
            return []
        }

        var items = try FileManager.default.contentsOfDirectory(at: frameworksLocation, includingPropertiesForKeys: nil)
        
        items.removeAll { item in
            if ["dylib", "framework"].contains(item.pathExtension) {
                Log.info("Found item to sign: \(item.path)")
                return false
            } else {
                Log.info("Skipping item due to invalid path extension: \(item.path)")
                return true
            }
        }
        
        return items
    }

    ///
    /// Check whether the given file is an native executable binary or not.
    ///
    private static func isExecutable(_ file: URL) async throws -> Bool {
        let outPipe = Pipe()
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/zsh")
        task.arguments = ["-c", "file \"\(file.path)\""]
        task.standardOutput = outPipe
        task.standardError = Pipe()

        try task.run()
        task.waitUntilExit()

        let outputData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: outputData, encoding: .utf8) ?? ""

        return output.contains("Mach-O 64-bit executable")
    }

    ///
    /// Find and sign the Sparkle downloader inside the Sparkle framework.
    ///
    /// This needs explicit treatment because codesign does not automatically sign it when signing the upstream framework bundle.
    ///
    private static func signSparkleDownloader(in bundle: URL, with codeSignIdentity: String, cache: SignedFileCache?) async throws {
        let location = bundle
            .appendingPathComponent("Contents")
            .appendingPathComponent("Frameworks")
            .appendingPathComponent("Sparkle.framework")
            .appendingPathComponent("Versions")
            .appendingPathComponent("B")
            .appendingPathComponent("XPCServices")
            .appendingPathComponent("Downloader")
            .appendingPathExtension("xpc")

        try await sign(at: location, with: codeSignIdentity, entitlements: nil, cache: cache)
    }

    ///
    /// Find and sign the Sparkle Installer inside the Sparkle framework.
    ///
    /// This needs explicit treatment because codesign does not automatically sign it when signing the upstream framework bundle.
    ///
    private static func signSparkleInstaller(in bundle: URL, with codeSignIdentity: String, cache: SignedFileCache?) async throws {
        let location = bundle
            .appendingPathComponent("Contents")
            .appendingPathComponent("Frameworks")
            .appendingPathComponent("Sparkle.framework")
            .appendingPathComponent("Versions")
            .appendingPathComponent("B")
            .appendingPathComponent("XPCServices")
            .appendingPathComponent("Installer")
            .appendingPathExtension("xpc")

        try await sign(at: location, with: codeSignIdentity, entitlements: nil, cache: cache)
    }
    
    ///
    /// Find and sign the Sparkle autoupdate inside the Sparkle framework.
    ///
    /// This needs explicit treatment because codesign does not automatically sign it when signing the upstream framework bundle.
    ///
    private static func signSparkleAutoupdate(in bundle: URL, with codeSignIdentity: String, cache: SignedFileCache?) async throws {
        let location = bundle
            .appendingPathComponent("Contents")
            .appendingPathComponent("Frameworks")
            .appendingPathComponent("Sparkle.framework")
            .appendingPathComponent("Versions")
            .appendingPathComponent("B")
            .appendingPathComponent("Autoupdate")

        try await sign(at: location, with: codeSignIdentity, entitlements: nil, cache: cache)
    }

    ///
    /// Find and sign the Sparkle updater app inside the Sparkle framework.
    ///
    /// This needs explicit treatment because codesign does not automatically sign it when signing the upstream framework bundle.
    ///
    private static func signSparkleUpdaterApp(in bundle: URL, with codeSignIdentity: String, cache: SignedFileCache?) async throws {
        let location = bundle
            .appendingPathComponent("Contents")
            .appendingPathComponent("Frameworks")
            .appendingPathComponent("Sparkle.framework")
            .appendingPathComponent("Versions")
            .appendingPathComponent("B")
            .appendingPathComponent("Updater")
            .appendingPathExtension("app")

        try await sign(at: location, with: codeSignIdentity, entitlements: nil, cache: cache)
    }

    ///
    /// There may be additional executables in the binaries directory which also need to be signed.
    ///
    private static func signAdditionalBinaries(in bundle: URL, with codeSignIdentity: String, cache: SignedFileCache?) async throws {
        let location = bundle
            .appendingPathComponent("Contents")
            .appendingPathComponent("MacOS")

        let candidates = try FileManager.default.contentsOfDirectory(at: location, includingPropertiesForKeys: nil)

        for candidate in candidates {
            if try await isExecutable(candidate) {
                try await sign(at: candidate, with: codeSignIdentity, entitlements: nil, cache: cache)
            }
        }
    }

    private static func verify(at location: URL, expectedTeamIdentifier: String?) async throws {
        Log.info("Verifying: \(location.path)")
        let code = await shell("codesign --verify --deep --strict --verbose=2 \"\(location.path)\"")

        if code > 0 {
            throw MacCrafterError.signing("Signing verification failed because the codesign command terminated with code \(code)")
        }

        try CodeSignatureVerifier.verify(at: location, expectedTeamIdentifier: expectedTeamIdentifier)
    }

    // MARK: - Public
    
    ///
    /// Entry point for signing a whole desktop client app bundle.
    ///
    static func signMainBundle(
        at location: URL,
        codeSignIdentity: String,
        entitlements: [String: URL],
        expectedTeamIdentifier: String? = nil,
        cacheDirectory: URL? = nil
    ) async throws {
        // Signing is inside-out: nested code first, the containing bundle last. Login items come
        // before the app for that reason, and the outer sign is deliberately not --deep.
        // Only the Craft build passes a cache directory: it knows a location that survives from
        // one build to the next (Craft wipes the image directory on every build, so the cache
        // lives next to it, in the client build directory). The standalone codesign command
        // passes none and must not create — let alone prune — a cache at a guessed location.
        let cache = cacheDirectory.map { SignedFileCache(directory: $0) }
        let loginItems = try findLoginItems(at: location)

        for loginItem in loginItems {
            guard let loginItemEntitlements = entitlements[loginItem.lastPathComponent] else {
                throw MacCrafterError.signing("No entitlements provided for: \(loginItem.path)")
            }

            try assertLoginItemIdentifierMatchesFilename(loginItem)

            try await sign(at: loginItem, with: codeSignIdentity, entitlements: loginItemEntitlements, cache: cache)
        }

        let extensions = try findExtensions(at: location)

        for extensionInMainBundle in extensions {
            let frameworksInsideExtension = try findFrameworks(at: extensionInMainBundle)

            try await withThrowingTaskGroup(of: Void.self) { group in
                for frameworkInExtension in frameworksInsideExtension {
                    group.addTask {
                        try await sign(at: frameworkInExtension, with: codeSignIdentity, entitlements: nil, cache: cache)
                    }
                }

                try await group.waitForAll()
            }

            guard let extensionEntitlements = entitlements[extensionInMainBundle.lastPathComponent] else {
                throw MacCrafterError.signing("No entitlements provided for: \(extensionInMainBundle.path)")
            }

            try await sign(at: extensionInMainBundle, with: codeSignIdentity, entitlements: extensionEntitlements, cache: cache)
        }

        try await signSparkleDownloader(in: location, with: codeSignIdentity, cache: cache)
        try await signSparkleUpdaterApp(in: location, with: codeSignIdentity, cache: cache)
        try await signSparkleInstaller(in: location, with: codeSignIdentity, cache: cache)
        try await signSparkleAutoupdate(in: location, with: codeSignIdentity, cache: cache)

        let frameworksInsideMainBundle = try findFrameworks(at: location)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for frameworkInMainBundle in frameworksInsideMainBundle {
                group.addTask {
                    try await sign(at: frameworkInMainBundle, with: codeSignIdentity, entitlements: nil, cache: cache)
                }
            }

            try await group.waitForAll()
        }

        var dynamicLibraries = [URL]()

        let binariesLocation = location
            .appendingPathComponent("Contents")
            .appendingPathComponent("MacOS")

        dynamicLibraries.append(contentsOf: try findDynamicLibraries(at: binariesLocation))

        let pluginsLocation = location
            .appendingPathComponent("Contents")
            .appendingPathComponent("PlugIns")

        dynamicLibraries.append(contentsOf: try findDynamicLibraries(at: pluginsLocation))

        for dynamicLibrary in dynamicLibraries {
            try await sign(at: dynamicLibrary, with: codeSignIdentity, entitlements: nil, cache: cache)
        }

        try await signAdditionalBinaries(in: location, with: codeSignIdentity, cache: cache)

        guard let mainAppEntitlements = entitlements[location.lastPathComponent] else {
            throw MacCrafterError.signing("No entitlements provided for: \(location.path)")
        }

        try await sign(at: location, with: codeSignIdentity, entitlements: mainAppEntitlements, cache: cache)
        await cache?.pruneUnused()
        try await verify(at: location, expectedTeamIdentifier: expectedTeamIdentifier)
    }
    
    ///
    /// Shell out to `codesign`.
    ///
    /// - Parameters:
    ///     - location: The top-level item to sign. Might be a bundle or file.
    ///     - codeSignIdentity: The common name of the certificate available in the keychain to use for signing.
    ///
    ///
    /// The `codesign` invocation for a component. Development identities ("Apple Development …")
    /// get no `--timestamp`: a timestamp is only needed for notarization, and each one costs a
    /// network round-trip to the timestamp server on every signing call.
    ///
    static func signCommand(for location: URL, codeSignIdentity: String, entitlements: URL?) -> String {
        var commandComponents = [
            "codesign",
            "\"\(location.path)\""
        ]

        if codeSignIdentity.starts(with: "Apple Development") == false {
            commandComponents.append("--timestamp")
        }

        commandComponents += [
            "--verbose=4",
            "--force",
            "--options=runtime",
            "--sign=\"\(codeSignIdentity)\""
        ]

        if let entitlements {
            commandComponents.append("--entitlements=\"\(entitlements.path)\"")
        } else {
            commandComponents.append("--preserve-metadata=entitlements")
        }

        return commandComponents.joined(separator: " ")
    }

    static func sign(at location: URL, with codeSignIdentity: String, entitlements: URL?, cache: SignedFileCache? = nil) async throws {
        // codesign follows symlinks, so signing a link path would re-sign (and change) the
        // target before its own turn, making the target's cache key unstable. The target is
        // signed when its own path is processed; the outer bundle seal covers the link itself.
        if (try? location.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            return
        }

        // Optional components (e.g. the Sparkle XPC services in a build with the auto-updater
        // disabled) are absent rather than broken; there is nothing to sign.
        guard FileManager.default.fileExists(atPath: location.path) else {
            Log.info("Skipping missing sign target: \(location.path)")
            return
        }

        var key: String?

        if let cache {
            key = try? await cache.cacheKey(for: location, codeSignIdentity: codeSignIdentity, entitlements: entitlements)

            if let key, await (try? cache.restore(key: key, to: location)) == true {
                Log.info("Restored signed copy from cache: \(location.path)")
                return
            }
        }

        Log.info("Signing: \(location.path)")

        let exitCode = await shell(Self.signCommand(for: location, codeSignIdentity: codeSignIdentity, entitlements: entitlements))

        // Publish the cache entry only after a successful sign: a failed codesign must not
        // poison the entry for the retry.
        guard exitCode == 0 else {
            throw MacCrafterError.signing("codesign failed for \(location.path) with exit code \(exitCode)")
        }

        if let cache, let key {
            try? await cache.store(key: key, from: location)
        }
    }
}
