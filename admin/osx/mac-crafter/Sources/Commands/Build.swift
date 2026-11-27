// SPDX-FileCopyrightText: Nextcloud GmbH
// SPDX-FileCopyrightText: 2024 Claudio Cambra
// SPDX-FileCopyrightText: 2025 Iva Horn
// SPDX-License-Identifier: GPL-2.0-or-later

import ArgumentParser
import Foundation

struct Build: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Client building script")
    private static let defaultKDEBlueprintsURL = "https://github.com/nextcloud/craft-blueprints-kde.git"
    private static let defaultClientBlueprintsURL = "https://github.com/nextcloud/desktop-client-blueprints.git"

    @Argument(help: "Path to the root directory of the Nextcloud Desktop Client git repository.")
    var repoRootDir = "\(FileManager.default.currentDirectoryPath)/../../.."
    
    @Option(name: [.short, .long], help: "Code signing identity for desktop client and libs.")
    var codeSignIdentity: String?
    
    @Option(name: [.short, .long], help: "Path for build files to be written.")
    var buildPath = "\(FileManager.default.currentDirectoryPath)/build"
    
    @Option(name: [.short, .long], help: "Path for the final product to be put.")
    var productPath = "\(FileManager.default.currentDirectoryPath)/product"
    
    @Option(name: [.short, .long], help: "Architecture.")
    var arch = "arm64"
    
    @Option(name: [.long], help: "Brew installation script URL.")
    var brewInstallShUrl = "https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh"
    
    @Option(name: [.long], help: "CraftMaster Git URL.")
    var craftMasterGitUrl = "https://github.com/KDE/craftmaster.git"
    
    @Option(name: [.long], help: "KDE Craft blueprints Git URL.")
    var kdeBlueprintsGitUrl = Build.defaultKDEBlueprintsURL
    
    @Option(name: [.long], help: "Override the KDE Craft blueprint branch from craftmaster.ini.")
    var kdeBlueprintsGitRef: String?
    
    @Option(name: [.long], help: "Nextcloud Desktop Client craft blueprints Git URL.")
    var clientBlueprintsGitUrl = Build.defaultClientBlueprintsURL
    
    @Option(name: [.long], help: "Override the Nextcloud Desktop Client blueprint branch from craftmaster.ini.")
    var clientBlueprintsGitRef: String?
    
    @Option(name: [.long], help: "Nextcloud Desktop Client craft blueprint name.")
    var craftBlueprintName = "nextcloud-client"
    
    @Option(name: [.long], help: "Override the build type from craftmaster.ini (Release, RelWithDebInfo, MinSizeRel, Debug).")
    var buildType: String?
    
    @Option(name: [.long], help: "The application's branded name.")
    var appName = "Nextcloud"

    @Option(name: [.long], help: "Sparkle release.")
    var sparkleRelease = SparkleRepository.defaultRelease

    @Option(name: [.long], help: "Git clone command; include options such as depth.")
    var gitCloneCommand = "git clone --depth=1"
    
    @Option(name: [.long], help: "Apple ID, used for notarisation.")
    var appleId: String?
    
    @Option(name: [.long], help: "Apple ID password, used for notarisation.")
    var applePassword: String?
    
    @Option(name: [.long], help: "Apple Team ID, used for notarisation.")
    var appleTeamId: String?
    
    @Option(name: [.long], help: "Apple package signing ID.")
    var packageSigningId: String?
    
    @Option(name: [.long], help: "Sparkle package signing key.")
    var sparklePackageSignKey: String?
    
    @Option(name: [.long], help: "Override server URL.")
    var overrideServerUrl: String?
    
    @Flag(help: "Reconfigure KDE Craft.")
    var reconfigureCraft = false
    
    @Flag(help: "Run build offline (i.e. do not update craft)")
    var offline = false
    
    @Flag(inversion: .prefixedNo, help: "Override whether to build the test suite from craftmaster.ini.")
    var buildTests: Bool?
    
    @Flag(name: [.long], help: "Do not build App Bundle.")
    var disableAppBundle = false
    
    @Flag(help: "Build File Provider Module.")
    var buildFileProviderModule = false

    @Flag(help: "Build without Sparkle and the updater (BUILD_UPDATER=OFF).")
    var disableAutoUpdater = false
    
    @Flag(help: "Run a full rebuild.")
    var fullRebuild = false
    
    @Flag(help: "Force override server URL.")
    var forceOverrideServerUrl = false
    
    @Flag(help: "Create an installer package.")
    var package = false
    
    @Flag(help: "Build in developer mode.")
    var dev = false
    
    ///
    /// Download the Sparkle framework archive with URLSession.
    ///
    private func downloadSparkle() async throws -> URL {
        let url = await SparkleRepository.getDownloadAddress(for: sparkleRelease)
        let request = URLRequest(url: url)
        let (file, _) = try await URLSession.shared.download(for: request)
        
        return file
    }

    func craftSettings(
        at config: URL,
        target: String,
        craftMasterDirectory: URL,
        overrideFile: URL? = nil,
        configuringCraft: Bool = false,
        prepareCraft: Bool = false
    ) throws -> (
        kdeBlueprintsRevision: String?,
        clientBlueprintsRevision: String?,
        kdeBlueprintsProbeURL: String,
        clientBlueprintsProbeURL: String,
        blueprintDirectory: URL,
        compileBuildType: String,
        buildType: String,
        buildTests: Bool,
        workOffline: Bool
    ) {
        let kdeURL = craftGitURL(kdeBlueprintsGitUrl)
        let clientURL = craftGitURL(clientBlueprintsGitUrl)
        let useKDERevision = kdeURL == Self.defaultKDEBlueprintsURL
        let useClientRevision = clientURL == Self.defaultClientBlueprintsURL
        let readKDEMirror = configuringCraft && useKDERevision && kdeBlueprintsGitRef == nil
        let readClientMirror = configuringCraft && useClientRevision && clientBlueprintsGitRef == nil
        let configuration = try CraftMasterConfiguration(
            at: config,
            target: target,
            blueprint: craftBlueprintName,
            craftMasterDirectory: craftMasterDirectory,
            overrideFile: overrideFile,
            buildTestsOverride: buildTests,
            kdeBlueprintsURL: readKDEMirror ? kdeURL : nil,
            clientBlueprintsURL: readClientMirror ? clientURL : nil,
            prepareCraft: prepareCraft
        )

        let compileBuildType = buildType ?? configuration.compileBuildType ?? "RelWithDebInfo"
        return (
            kdeBlueprintsRevision: useKDERevision ? configuration.kdeBlueprintsRevision : nil,
            clientBlueprintsRevision: useClientRevision ? configuration.clientBlueprintsRevision : nil,
            kdeBlueprintsProbeURL: configuration.kdeBlueprintsProbeURL ?? kdeURL,
            clientBlueprintsProbeURL: configuration.clientBlueprintsProbeURL ?? clientURL,
            blueprintDirectory: configuration.blueprintDirectory,
            compileBuildType: compileBuildType,
            buildType: buildType ?? configuration.blueprintBuildType ?? compileBuildType,
            buildTests: configuration.buildTests ?? false,
            workOffline: configuration.workOffline ?? false
        )
    }

    func craftBlueprintRoot(
        at config: URL,
        target: String,
        craftMasterDirectory: URL,
        craftTargetURL: URL,
        prepareCraft: Bool = false
    ) throws -> URL {
        let defaultRoot = craftTargetURL.appendingPathComponent("etc/blueprints/locations")
        guard kdeBlueprintsGitRef != nil else { return defaultRoot }

        let configuration = try CraftMasterConfiguration(
            at: config,
            target: target,
            blueprint: craftBlueprintName,
            craftMasterDirectory: craftMasterDirectory,
            blueprintRootOnly: true,
            prepareCraft: prepareCraft
        )
        return configuration.blueprintDirectory
    }

    private func checkoutName(_ repositoryURL: String) -> String? {
        repositoryURL.firstMatch(of: #/.*[\/:]([^.:|\n\/]+)/#).map { String($0.1) }
    }

    func blueprintOverrides(target: String, blueprintRoot: URL, registeringBlueprints: Bool = false) throws -> String? {
        let kdeCheckout = checkoutName(kdeBlueprintsGitUrl)
        let legacyKDE = blueprintRoot.appendingPathComponent("craft-kde")
        let usesLegacyKDE = FileManager.default.fileExists(atPath: legacyKDE.path)
            || (registeringBlueprints && kdeCheckout == "craft-kde")
        let kdeRecipeCheckout = usesLegacyKDE ? "craft-kde" : "craft-blueprints-kde"
        let repositories = [
            (CraftMasterConfiguration.kdeBlueprintsRevisionKey, kdeBlueprintsGitRef, kdeCheckout == kdeRecipeCheckout),
            (CraftMasterConfiguration.clientBlueprintsRevisionKey, clientBlueprintsGitRef, checkoutName(clientBlueprintsGitUrl) == "craft-blueprints-nextcloud"),
        ]
        let overrides = try repositories.compactMap { revisionKey, branch, matchesCheckout -> String? in
            guard let branch else { return nil }
            guard !branch.contains(where: \.isNewline) else {
                throw ValidationError("Invalid blueprint branch for \(revisionKey).")
            }
            guard matchesCheckout else { return nil }

            let branchKey = revisionKey.replacingOccurrences(of: ".revision", with: ".branch")
            let escaped = branch.replacingOccurrences(of: "$", with: "$$")
            return "\(branchKey) = \(escaped)\n\(revisionKey) ="
        }
        guard !overrides.isEmpty else { return nil }

        // Apply the branch override wherever CraftMaster may read the original revision.
        let values = overrides.joined(separator: "\n")
        return "[BlueprintSettings]\n\(values)\n[\(target)-BlueprintSettings]\n\(values)\n"
    }
    
    ///
    /// Craft options which build the client with or without the updater.
    ///
    /// `BUILD_UPDATER` is passed in both cases because an incremental build reuses the CMake cache of the previous build.
    /// It is passed through the blueprint's `args` option, which replaces any `args` set for the blueprint in Craft's settings.
    ///
    /// - Parameters:
    ///   - blueprintName: The name of the client blueprint the options apply to.
    ///   - sparkleFrameworkPath: The unpacked `Sparkle.framework` to build the updater with, or `nil` to build without the updater.
    ///
    static func updaterCraftOptions(blueprintName: String, sparkleFrameworkPath: String?) -> [String] {
        guard let sparkleFrameworkPath else {
            return ["\(blueprintName).args=-DBUILD_UPDATER=OFF"]
        }

        return [
            "\(blueprintName).args=-DBUILD_UPDATER=ON",
            "\(blueprintName).sparkleLibPath=\(sparkleFrameworkPath)"
        ]
    }

    mutating func run() async throws {
        let stopwatch = Stopwatch()

        // MARK: Dependencies

        Log.info("Ensuring build dependencies are met...")
        stopwatch.record("Build Dependencies")

        if codeSignIdentity != nil {
            guard await commandExists("codesign") else {
                throw MacCrafterError.environmentError("codesign command not found, cannot proceed!")
            }
        }

        try await installIfMissing("git", "xcode-select --install")
        try await installIfMissing(
            "brew",
            "curl -fsSL \(brewInstallShUrl) | /bin/bash",
            installCommandEnv: ["NONINTERACTIVE": "1"]
        )
        try await installIfMissing("wget", "brew install wget")
        try await installIfMissing("inkscape", "brew install inkscape")
        try await installIfMissing("python3", "brew install pyenv && pyenv install 3.12.4")
        
        Log.info("Build dependencies are installed.")

        // MARK: KDE Craft

        let fm = FileManager.default
        let buildURL = URL(fileURLWithPath: buildPath).standardized
        let repoRootURL = URL(fileURLWithPath: repoRootDir).standardized
        let craftMasterDir = buildURL.appendingPathComponent("craftmaster")
        let craftMasterIni = repoRootURL.appendingPathComponent("craftmaster.ini")
        let craftMasterPy = craftMasterDir.appendingPathComponent("CraftMaster.py")
        let craftTarget = archToCraftTarget(arch)
        let craftTargetURL = buildURL.appendingPathComponent(craftTarget)
        let hasCraftMaster = fm.fileExists(atPath: craftMasterDir.path)
        let configureCraft = reconfigureCraft || !hasCraftMaster || !fm.fileExists(atPath: craftTargetURL.path)

        if configureCraft {
            stopwatch.record("KDE Craft Setup")

            if hasCraftMaster {
                Log.info("KDE Craft is already cloned.")
            } else {
                Log.info("Cloning KDE Craft...")
                guard await shell("\(gitCloneCommand) \(craftMasterGitUrl) \(craftMasterDir.path)") == 0 else {
                    throw MacCrafterError.gitError("The referenced CraftMaster repository could not be cloned from \(craftMasterGitUrl) to \(craftMasterDir.path)")
                }
            }
        }

        let blueprintRoot = try craftBlueprintRoot(
            at: craftMasterIni,
            target: craftTarget,
            craftMasterDirectory: craftMasterDir,
            craftTargetURL: craftTargetURL,
            prepareCraft: true
        )
        let overrideContent = try blueprintOverrides(
            target: craftTarget,
            blueprintRoot: blueprintRoot,
            registeringBlueprints: configureCraft
        )
        let overrideFile = overrideContent.map { _ in fm.temporaryDirectory.appendingPathComponent("mac-crafter-\(UUID()).ini") }
        defer {
            if let overrideFile {
                try? fm.removeItem(at: overrideFile)
            }
        }
        if let overrideContent, let overrideFile {
            try overrideContent.write(to: overrideFile, atomically: true, encoding: .utf8)
        }

        let settings = try craftSettings(
            at: craftMasterIni,
            target: craftTarget,
            craftMasterDirectory: craftMasterDir,
            overrideFile: overrideFile,
            configuringCraft: configureCraft,
            prepareCraft: true
        )
        let buildType = settings.buildType
        let buildTestsOption = "\(craftBlueprintName).buildTests=\(settings.buildTests ? "True" : "False")"
        var craftArguments = [
            "python3",
            craftMasterPy.path,
            "--config",
            craftMasterIni.path,
            "--target",
            craftTarget,
        ]

        if let overrideFile {
            craftArguments += ["--config-override", overrideFile.path]
        }
        craftArguments.append("-c")

        func craft(_ arguments: [String]) async -> Int32 {
            await mac_crafter.run("/usr/bin/env", craftArguments + arguments)
        }

        if configureCraft {
            Log.info("Configuring required KDE Craft blueprint repositories...")
            stopwatch.record("Craft Blueprints Configuration")

            let kdeCheckout = checkoutName(kdeBlueprintsGitUrl).map { settings.blueprintDirectory.appendingPathComponent($0) }
            let clientCheckout = checkoutName(clientBlueprintsGitUrl).map { settings.blueprintDirectory.appendingPathComponent($0) }
            let kdeRepository = try await craftBlueprintRepository(
                kdeBlueprintsGitUrl,
                branch: kdeBlueprintsGitRef,
                revision: settings.kdeBlueprintsRevision,
                offline: settings.workOffline,
                probeURL: settings.kdeBlueprintsProbeURL,
                checkout: kdeCheckout
            )
            let clientRepository = try await craftBlueprintRepository(
                clientBlueprintsGitUrl,
                branch: clientBlueprintsGitRef,
                revision: settings.clientBlueprintsRevision,
                offline: settings.workOffline,
                probeURL: settings.clientBlueprintsProbeURL,
                checkout: clientCheckout
            )
            guard await craft(["--add-blueprint-repository", kdeRepository]) == 0 else {
                throw MacCrafterError.craftError("Error adding KDE blueprint repository.")
            }

            guard await craft(["--add-blueprint-repository", clientRepository]) == 0 else {
                throw MacCrafterError.craftError("Error adding Nextcloud Client blueprint repository.")
            }
            
            Log.info("Crafting KDE Craft...")
            stopwatch.record("Craft Crafting")

            guard await craft(["craft"]) == 0 else {
                throw MacCrafterError.craftError("Error crafting KDE Craft.")
            }
            
            Log.info("Crafting Nextcloud Desktop Client dependencies...")
            stopwatch.record("Nextcloud Client Dependencies Crafting")

            guard await craft(["--install-deps", "--options", buildTestsOption, craftBlueprintName]) == 0 else {
                throw MacCrafterError.craftError("Error installing dependencies.")
            }
        } else {
            Log.info("Skipping KDE Craft configuration because it is already configured and no reconfiguration was requested.")
        }

        var craftOptions = [
            "\(craftBlueprintName).srcDir=\(repoRootURL.path)",
            "\(craftBlueprintName).osxArchs=\(arch)",
            buildTestsOption,
            "\(craftBlueprintName).buildMacOSBundle=\(disableAppBundle ? "False" : "True")",
            "\(craftBlueprintName).buildFileProviderModule=\(buildFileProviderModule ? "True" : "False")"
        ]

        if self.buildType != nil || buildType != settings.compileBuildType {
            craftOptions.append("\(craftBlueprintName).buildType=\(buildType)")
        }
        
        if let overrideServerUrl {
            craftOptions.append("\(craftBlueprintName).overrideServerUrl=\(overrideServerUrl)")
            craftOptions.append("\(craftBlueprintName).forceOverrideServerUrl=\(forceOverrideServerUrl ? "True" : "False")")
        }
        
        // Always pass devMode explicitly (like buildFileProviderModule above) so that
        // dropping --dev reliably overrides any value KDE Craft has persisted from a
        // previous build, keeping the app name in sync with what signing expects.
        craftOptions.append("\(craftBlueprintName).devMode=\(dev ? "True" : "False")")

        if dev {
            appName += "Dev"
        }
        
        var sparkleFrameworkPath: String?

        if disableAutoUpdater == false {
            Log.info("Configuring Sparkle auto-updater.")
            
            stopwatch.record("Sparkle Configuration")

            let downloadedArchive = try await downloadSparkle()
            let fm = FileManager.default
            
            let sparkleUnarchiveResult = await shell("tar -xvf \(downloadedArchive.path) -C \(buildPath)")
            
            guard fm.fileExists(atPath: "\(buildPath)/Sparkle.framework") || sparkleUnarchiveResult == 0 else {
                throw MacCrafterError.environmentError("Error unpacking sparkle.")
            }
            
            sparkleFrameworkPath = "\(buildPath)/Sparkle.framework"
        }

        craftOptions += Self.updaterCraftOptions(blueprintName: craftBlueprintName, sparkleFrameworkPath: sparkleFrameworkPath)
        
        let clientBuildURL = craftTargetURL
            .appendingPathComponent("build")
            .appendingPathComponent(craftBlueprintName)

        // MARK: Client Crafting

        Log.info("Crafting \(appName) Desktop Client...")
        stopwatch.record("Desktop Client Crafting")

        if fullRebuild {
            if fm.fileExists(atPath: clientBuildURL.path) {
                Log.info("Removing existing client build directory at: \(clientBuildURL.path)")

                do {
                    try fm.removeItem(atPath: clientBuildURL.path)
                } catch {
                    throw MacCrafterError.craftError("Failed to remove existing build directory at: \(clientBuildURL.path)")
                }
            }
        } else {
            // HACK: When building the client we often run into issues with the shell integration
            // component -- particularly the FileProviderExt part. So we wipe out the build
            // artifacts so this part gets build first. Let's first check if we have an existing
            // build in the folder we expect
            let shellIntegrationURL = clientBuildURL
                .appendingPathComponent("work")
                .appendingPathComponent("build")
                .appendingPathComponent("shell_integration")
                .appendingPathComponent("MacOSX")

            if fm.fileExists(atPath: shellIntegrationURL.path) {
                Log.info("Removing existing shell integration build artifacts...")
                do {
                    try fm.removeItem(atPath: shellIntegrationURL.path)
                } catch let error {
                    Log.error("Failed to remove shell integration build directory: \(error)")
                    throw MacCrafterError.craftError("Failed to remove existing shell integration build directory!")
                }
            }
        }
        
        let buildMode = fullRebuild ? ["-i"] : disableAppBundle ? ["--compile"] : ["--compile", "--install"]
        let offlineMode = offline ? ["--offline"] : []
        let options = craftOptions.flatMap { ["--options", $0] }
        let buildArguments = ["--buildtype", settings.compileBuildType] + buildMode + offlineMode + options + [craftBlueprintName]

        guard await craft(buildArguments) == 0 else {
            // Troubleshooting: This can happen because a CraftMaster repository was cloned which does not contain the commit defined in craftmaster.ini of this project due to use of customized forks.
            throw MacCrafterError.craftError("Error crafting Nextcloud Desktop Client.")
        }

        // MARK: Debug Symbols

        let clientAppURL = clientBuildURL
            .appendingPathComponent("image-\(buildType)-master")
            .appendingPathComponent("\(appName).app")

        // When building in dev mode, copy dSYM bundles into the build directory
        // so that Xcode/LLDB can resolve breakpoints via Spotlight UUID lookup.
        //
        // Background: KDE Craft's __internalPostInstallHandleSymbols() moves
        // every .dSYM bundle out of the main image directory into a separate
        // -dbg image directory whose contents have epoch (1970) timestamps and a
        // double-nested DWARF structure — both of which prevent Spotlight from
        // indexing them.  Copying and flattening the bundles into the build
        // directory (which Spotlight does index) makes them discoverable.
        //
        // Placing the dSYMs in the build directory keeps /Applications clean and
        // lets the entire build tree be discarded in one step.

        if dev {
            let dSYM = clientBuildURL
                .appendingPathComponent("image-\(buildType)-master-dbg")
                .appendingPathComponent("\(appName).app.dSYM")

            let dSYMDestination = buildURL.appendingPathComponent("\(appName).app.dSYM")

            Log.info("Copying main dSYM bundle to \"\(dSYMDestination.path)\"...")

            if fm.fileExists(atPath: dSYMDestination.path) {
                Log.info("Removing already existing main dSYM bundle at \"\(dSYMDestination.path)\"...")
                try fm.removeItem(at: dSYMDestination)
            }

            try fm.copyItem(at: dSYM, to: dSYMDestination)

            // KDE Craft's __internalPostInstallHandleSymbols() packs each
            // library's complete .dSYM bundle as a subdirectory under
            // Contents/Resources/DWARF/ instead of placing the bare DWARF binary
            // there.  Flatten it back to the standard layout so that Spotlight
            // can extract UUIDs and LLDB can resolve breakpoints.
            try flattenDSYMBundle(at: dSYMDestination)

            Log.info("Copying extension dSYM bundles to \"\(buildURL.path)\"...")

            let shellIntegrationBuildDir = clientBuildURL
                .appendingPathComponent("work")
                .appendingPathComponent("build")
                .appendingPathComponent("shell_integration")
                .appendingPathComponent("MacOSX")
                .appendingPathComponent(buildType)

            guard fm.fileExists(atPath: shellIntegrationBuildDir.path) else {
                Log.info("Shell integration build directory not found, skipping extension dSYM copy: \(shellIntegrationBuildDir.path)")
                return
            }

            let entries = try fm.contentsOfDirectory(at: shellIntegrationBuildDir, includingPropertiesForKeys: [.isDirectoryKey])
            let dSYMBundles = entries.filter { $0.pathExtension.lowercased() == "dsym" }

            for dSYM in dSYMBundles {
                let destination = buildURL.appendingPathComponent(dSYM.lastPathComponent)

                if fm.fileExists(atPath: destination.path) {
                    Log.info("Removing already existing extension dSYM bundle at \"\(destination.path)\"...")
                    try fm.removeItem(at: destination)
                }

                try fm.copyItem(at: dSYM, to: destination)
                Log.info("Copied \(dSYM.path) to \(destination.path)")
            }

            if dSYMBundles.isEmpty {
                Log.info("No dSYM bundles found in \(shellIntegrationBuildDir.path)")
            }
        }

        // MARK: Signing

        if let codeSignIdentity {
            Log.info("Signing Nextcloud Desktop Client libraries and frameworks...")
            stopwatch.record("Code Signing")

            let appEntitlements = clientBuildURL
                .appendingPathComponent("work")
                .appendingPathComponent("build")
                .appendingPathComponent("admin")
                .appendingPathComponent("osx")
                .appendingPathComponent("macosx.entitlements")

            let entitlementsDirectory = clientBuildURL
                .appendingPathComponent("work")
                .appendingPathComponent("build")
                .appendingPathComponent("shell_integration")
                .appendingPathComponent("MacOSX")

            var entitlements: [String: URL] = [
                "\(appName).app": appEntitlements,
                "FinderSyncExt.appex": entitlementsDirectory.appendingPathComponent("FinderSyncExt.entitlements"),
            ]

            // The FinderSync broker login item. Its wrapper filename has to equal its bundle
            // identifier, which carries the branded reverse domain -- and that is not something
            // mac-crafter is told, so the dictionary key cannot be constructed here. Discover it
            // from the built bundle instead; there is exactly one manifest for login items.
            let loginItemsLocation = clientAppURL
                .appendingPathComponent("Contents")
                .appendingPathComponent("Library")
                .appendingPathComponent("LoginItems")

            if let loginItems = try? FileManager.default.contentsOfDirectory(
                at: loginItemsLocation, includingPropertiesForKeys: nil
            ) {
                let loginItemEntitlements = entitlementsDirectory
                    .appendingPathComponent("FinderSyncBroker.entitlements")

                for loginItem in loginItems where loginItem.pathExtension == "app" {
                    entitlements[loginItem.lastPathComponent] = loginItemEntitlements
                }
            } else {
                Log.info("No LoginItems directory in the built bundle; skipping login item entitlements.")
            }

            // The File Provider extension and its UI extension -- and their entitlement
            // manifests -- are only produced by CMake when BUILD_FILE_PROVIDER_MODULE is
            // enabled (see shell_integration/MacOSX/CMakeLists.txt). Reference them only
            // when the manifests are present, so a build without --build-file-provider-module
            // does not reference non-existent files.
            let fileProviderEntitlements = [
                "FileProviderExt.appex": entitlementsDirectory.appendingPathComponent("FileProviderExt.entitlements"),
                "FileProviderUIExt.appex": entitlementsDirectory.appendingPathComponent("FileProviderUIExt.entitlements"),
            ]

            for (bundleName, manifest) in fileProviderEntitlements {
                if FileManager.default.fileExists(atPath: manifest.path) {
                    entitlements[bundleName] = manifest
                } else {
                    Log.info("Skipping \(bundleName): entitlement manifest not present (File Provider module not built).")
                }
            }

            for file in entitlements.values {
                if FileManager.default.fileExists(atPath: file.path) {
                    Log.info("Using entitlement manifest: \(file.path)")
                } else {
                    Log.error("Entitlement manifest does not exist: \(file.path)")
                }
            }

            try await Signer.signMainBundle(
                at: clientAppURL,
                codeSignIdentity: codeSignIdentity,
                entitlements: entitlements,
                expectedTeamIdentifier: try CMakeConfiguration.developmentTeamIdentifier(
                    at: repoRootURL.appendingPathComponent("NEXTCLOUD.cmake")
                )
            )
        }
        
        Log.info("Placing Nextcloud Desktop Client in \(productPath)...")

        if !fm.fileExists(atPath: productPath) {
            try fm.createDirectory(atPath: productPath, withIntermediateDirectories: true, attributes: nil)
        }

        if fm.fileExists(atPath: "\(productPath)/\(appName).app") {
            try fm.removeItem(atPath: "\(productPath)/\(appName).app")
        }

        try fm.copyItem(atPath: clientAppURL.path, toPath: "\(productPath)/\(appName).app")

        // MARK: Packaging

        if package {
            stopwatch.record("Packaging App Bundle")

            try await packageAppBundle(
                productPath: productPath,
                buildPath: buildPath,
                craftTarget: craftTarget,
                craftBlueprintName: craftBlueprintName,
                appName: appName,
                packageSigningId: packageSigningId,
                appleId: appleId,
                applePassword: applePassword,
                appleTeamId: appleTeamId,
                sparklePackageSignKey: sparklePackageSignKey
            )
        }
        
        Log.info("Done!")
        Log.info(stopwatch.report())
    }

    /// Flatten a dSYM bundle whose `Contents/Resources/DWARF/` entries are
    /// nested dSYM bundles (directories) instead of bare Mach-O DWARF files.
    ///
    /// KDE Craft's symbol handling can produce this layout:
    /// ```
    /// Foo.app.dSYM/Contents/Resources/DWARF/Foo/Contents/Resources/DWARF/Foo   ← actual DWARF binary
    /// Foo.app.dSYM/Contents/Resources/DWARF/libBar.dylib/Contents/…/libBar.dylib
    /// ```
    /// This function rewrites it to the standard layout expected by Spotlight
    /// and LLDB:
    /// ```
    /// Foo.app.dSYM/Contents/Info.plist
    /// Foo.app.dSYM/Contents/Resources/DWARF/Foo          ← bare binary
    /// Foo.app.dSYM/Contents/Resources/DWARF/libBar.dylib ← bare binary
    /// ```
    private func flattenDSYMBundle(at bundle: URL) throws {
        let fm = FileManager.default

        let dwarfDir = bundle
            .appendingPathComponent("Contents")
            .appendingPathComponent("Resources")
            .appendingPathComponent("DWARF")

        guard fm.fileExists(atPath: dwarfDir.path) else {
            return
        }

        let entries = try fm.contentsOfDirectory(at: dwarfDir, includingPropertiesForKeys: [.isDirectoryKey])

        // Determine the main binary name from the dSYM bundle name (e.g.
        // "NextcloudDev.app.dSYM" → "NextcloudDev").
        var dSYMName = bundle.deletingPathExtension().lastPathComponent  // strip .dSYM

        if dSYMName.hasSuffix(".app") {
            dSYMName = String(dSYMName.dropLast(4))  // strip .app
        }

        var promotedInfoPlist = false

        for entry in entries {
            let values = try entry.resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory == true else {
                continue
            }

            // Look for the inner DWARF binary.
            let innerDWARF = entry
                .appendingPathComponent("Contents")
                .appendingPathComponent("Resources")
                .appendingPathComponent("DWARF")
                .appendingPathComponent(entry.lastPathComponent)

            guard fm.fileExists(atPath: innerDWARF.path) else {
                Log.info("Skipping unexpected directory in DWARF/: \(entry.lastPathComponent)")
                continue
            }

            // Promote the inner Info.plist to the top-level bundle for the
            // main binary so that Spotlight can index the dSYM by UUID.
            if !promotedInfoPlist && entry.lastPathComponent == dSYMName {
                let innerPlist = entry
                    .appendingPathComponent("Contents")
                    .appendingPathComponent("Info.plist")

                let outerPlist = bundle
                    .appendingPathComponent("Contents")
                    .appendingPathComponent("Info.plist")

                if fm.fileExists(atPath: innerPlist.path) {
                    if fm.fileExists(atPath: outerPlist.path) {
                        try fm.removeItem(at: outerPlist)
                    }
                    
                    try fm.copyItem(at: innerPlist, to: outerPlist)
                    promotedInfoPlist = true
                    Log.info("Promoted Info.plist from inner dSYM to top-level bundle.")
                }
            }

            // Replace the nested directory with the bare DWARF binary.
            let flatTarget = dwarfDir.appendingPathComponent(entry.lastPathComponent + ".tmp")
            try fm.copyItem(at: innerDWARF, to: flatTarget)
            try fm.removeItem(at: entry)
            try fm.moveItem(at: flatTarget, to: entry)

            Log.info("Flattened DWARF entry: \(entry.lastPathComponent)")
        }
    }
}
