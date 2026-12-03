// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import mac_crafter

struct CraftMasterConfigurationTests {
    private let target = "macos-clang-arm64"
    private let kdeBlueprints = "https://github.com/nextcloud/craft-blueprints-kde.git"
    private let clientBlueprints = "https://github.com/nextcloud/desktop-client-blueprints.git"

    private var repositoryVariables: String {
        """
        [Variables]
        KDEBlueprintsURL = \(kdeBlueprints)
        NextcloudBlueprintsURL = \(clientBlueprints)
        """
    }

    private func withConfiguration(
        _ contents: String,
        fixtureSuffix: String = "",
        validate: (URL, URL) throws -> Void
    ) throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("mac-crafter test \(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: directory) }

        let craftMasterDirectory = directory.appendingPathComponent("craftmaster")
        try fileManager.createDirectory(at: craftMasterDirectory, withIntermediateDirectories: true)
        let fixture = try #require(Bundle.module.url(forResource: "Config", withExtension: "py"))
        let parser = try String(contentsOf: fixture, encoding: .utf8) + fixtureSuffix
        try parser.write(to: craftMasterDirectory.appendingPathComponent("Config.py"), atomically: true, encoding: .utf8)

        let file = directory.appendingPathComponent("craftmaster.ini")
        try contents.write(to: file, atomically: true, encoding: .utf8)
        try validate(file, craftMasterDirectory)
    }

    @Test
    func readsCraftMasterSettingsWithoutWritingConfigDump() throws {
        let contents = """
        [DEFAULT]
        craft/craft-blueprints-kde.revision = ${Variables:KdeRevision}

        [General]
        DumpConfig = True

        \(repositoryVariables)
        KdeRevision = stable-kde
        ClientRevision = stable-client

        [BlueprintSettings]
        craft/craft-blueprints-nextcloud.branch : ${Variables:ClientRevision}

        [macos-64-clang-BlueprintSettings]
        craft/craft-blueprints-nextcloud.branch = next-intel
        """

        try withConfiguration(contents) { file, craftMasterDirectory in
            let arm = try CraftMasterConfiguration(at: file, target: target, craftMasterDirectory: craftMasterDirectory)
            let intel = try CraftMasterConfiguration(at: file, target: "macos-64-clang", craftMasterDirectory: craftMasterDirectory)

            #expect(arm.kdeBlueprintsRepository == "\(kdeBlueprints)|stable-kde|")
            #expect(arm.clientBlueprintsRepository == "\(clientBlueprints)|stable-client|")
            #expect(intel.clientBlueprintsRepository == "\(clientBlueprints)|next-intel|")
            #expect(!FileManager.default.fileExists(atPath: file.appendingPathExtension("dump").path))
        }
    }

    @Test
    func readsSettingsWhenCraftMasterWritesDiagnostics() throws {
        let diagnostics = """

        import sys
        print("CraftMaster fixture stdout diagnostic")
        print("CraftMaster fixture stderr diagnostic", file=sys.stderr)

        """

        let contents = "\(repositoryVariables)\n[BlueprintSettings]\ncraft/craft-blueprints-kde.branch = testing\n"
        try withConfiguration(contents, fixtureSuffix: diagnostics) { file, craftMasterDirectory in
            let settings = try CraftMasterConfiguration(at: file, target: target, craftMasterDirectory: craftMasterDirectory)

            #expect(settings.kdeBlueprintsRepository == "\(kdeBlueprints)|testing|")
        }
    }

    @Test(arguments: [
        ([], "RelWithDebInfo"),
        (["--dev"], "Debug"),
        (["--build-type", "Release"], "Release"),
        (["--dev", "--build-type", "Release"], "Release"),
    ])
    func selectsClientBuildType(_ arguments: [String], expected: String) throws {
        let fixtureEnvironment = """

        import os
        os.environ["MAC_CRAFTER_TEST_BUILD_TYPE"] = " RelWithDebInfo "

        """
        let contents = """
        \(repositoryVariables)
        BuildType = ${Env:MAC_CRAFTER_TEST_BUILD_TYPE}
        DeveloperBuildType = Debug
        """

        try withConfiguration(contents, fixtureSuffix: fixtureEnvironment) { file, craftMasterDirectory in
            let build = try Build.parse(arguments)
            let settings = try build.readBuildSettings(at: file, target: target, craftMasterDirectory: craftMasterDirectory)

            #expect(settings.buildType == expected)
        }
    }

    @Test(arguments: [
        ([], "BuildType"),
        (["--dev"], "DeveloperBuildType"),
    ])
    func rejectsMissingSelectedBuildType(_ arguments: [String], variable: String) throws {
        try withConfiguration(repositoryVariables) { file, craftMasterDirectory in
            let build = try Build.parse(arguments)
            let error = #expect(throws: MacCrafterError.self) {
                try build.readBuildSettings(at: file, target: target, craftMasterDirectory: craftMasterDirectory)
            }

            #expect(error?.description.contains("[Variables] \(variable)") == true)
        }
    }

    @Test
    func leavesUnusedDeveloperBuildTypeUnresolved() throws {
        let contents = """
        \(repositoryVariables)
        BuildType = RelWithDebInfo
        DeveloperBuildType = ${Variables:MissingDeveloperType}
        """

        try withConfiguration(contents) { file, craftMasterDirectory in
            let ordinary = try Build.parse([])
            let explicit = try Build.parse(["--dev", "--build-type", "Release"])
            let ordinarySettings = try ordinary.readBuildSettings(at: file, target: target, craftMasterDirectory: craftMasterDirectory)
            let explicitSettings = try explicit.readBuildSettings(at: file, target: target, craftMasterDirectory: craftMasterDirectory)

            #expect(ordinarySettings.buildType == "RelWithDebInfo")
            #expect(explicitSettings.buildType == "Release")
        }
    }

    @Test
    func loadsCustomCraftMasterModuleWithDataclasses() throws {
        let customModule = """

        from dataclasses import dataclass
        from pickle import dumps, loads

        @dataclass
        class RecipeOption:
            build_type: "str"

        assert loads(dumps(RecipeOption("Debug"))).build_type == "Debug"
        """

        try withConfiguration(
            "\(repositoryVariables)\n[BlueprintSettings]\ncraft/craft-blueprints-kde.branch = testing\n",
            fixtureSuffix: customModule
        ) { file, craftMasterDirectory in
            let settings = try CraftMasterConfiguration(at: file, target: target, craftMasterDirectory: craftMasterDirectory)

            #expect(settings.kdeBlueprintsRepository == "\(kdeBlueprints)|testing|")
        }
    }

    @Test
    func usesTargetSpecificBlueprintPin() throws {
        let contents = """
        \(repositoryVariables)

        [BlueprintSettings]
        craft/craft-blueprints-kde.revision = stable-kde
        craft/craft-blueprints-nextcloud.revision = stable-client

        [macos-clang-arm64-BlueprintSettings]
        craft/craft-blueprints-nextcloud.revision = 6e684481b778f177944642f588e6e6f3ed95f558
        """

        try withConfiguration(contents) { file, craftMasterDirectory in
            let settings = try CraftMasterConfiguration(at: file, target: target, craftMasterDirectory: craftMasterDirectory)

            #expect(settings.kdeBlueprintsRepository == "\(kdeBlueprints)|stable-kde|")
            #expect(settings.clientBlueprintsRepository == "\(clientBlueprints)||6e684481b778f177944642f588e6e6f3ed95f558")
        }
    }

    @Test(arguments: [
        "https://github.com/nextcloud/craft-blueprints-nextcloud.git",
        "https://github.com/nextcloud/desktop-client-blueprints.git",
        "http://github.com/nextcloud/craft-blueprints-nextcloud/",
        "https://github.com/nextcloud/desktop-client-blueprints.git/",
    ])
    func preservesConfiguredRepositoryURLs(_ clientURL: String) throws {
        let kdeURL = "[git]http://github.com/nextcloud/craft-blueprints-kde/"
        let contents = """
        [Variables]
        KDEBlueprintsURL = \(kdeURL)
        NextcloudBlueprintsURL = \(clientURL)

        [BlueprintSettings]
        craft/craft-blueprints-kde.branch = stable-kde
        craft/craft-blueprints-nextcloud.branch = stable-client
        """

        try withConfiguration(contents) { file, craftMasterDirectory in
            let settings = try CraftMasterConfiguration(at: file, target: target, craftMasterDirectory: craftMasterDirectory)

            #expect(settings.kdeBlueprintsRepository == "\(kdeURL)|stable-kde|")
            #expect(settings.clientBlueprintsRepository == "\(clientURL)|stable-client|")
        }
    }

    @Test
    func pairsConfiguredForksWithTheirRefs() throws {
        let kdeFork = "https://github.com/fork/craft-blueprints-kde.git"
        let mirror = "git@example.test:nextcloud"
        let clientFork = "\(mirror)/craft-blueprints-nextcloud.git"
        let contents = """
        [Variables]
        KDEBlueprintsURL = \(kdeFork)
        Mirror = \(mirror)
        NextcloudBlueprintsURL = ${Variables:Mirror}/craft-blueprints-nextcloud.git

        [BlueprintSettings]
        craft/craft-blueprints-kde.revision = refs/tags/fork-release
        craft/craft-blueprints-nextcloud.branch = fork-client
        """

        try withConfiguration(contents) { file, craftMasterDirectory in
            let settings = try CraftMasterConfiguration(at: file, target: target, craftMasterDirectory: craftMasterDirectory)

            #expect(settings.kdeBlueprintsRepository == "\(kdeFork)||refs/tags/fork-release")
            #expect(settings.clientBlueprintsRepository == "\(clientFork)|fork-client|")
        }
    }

    @Test
    func leavesRefSelectionToCraftWithoutConfiguredRefs() throws {
        try withConfiguration(repositoryVariables) { file, craftMasterDirectory in
            let settings = try CraftMasterConfiguration(at: file, target: target, craftMasterDirectory: craftMasterDirectory)

            #expect(settings.kdeBlueprintsRepository == kdeBlueprints)
            #expect(settings.clientBlueprintsRepository == clientBlueprints)
        }
    }

    @Test(arguments: [
        ("NextcloudBlueprintsURL = https://example.test/client.git", "KDEBlueprintsURL"),
        ("KDEBlueprintsURL = https://example.test/kde.git\nNextcloudBlueprintsURL =", "NextcloudBlueprintsURL"),
    ])
    func rejectsMissingOrBlankRepositoryURL(_ variables: String, key: String) throws {
        try withConfiguration("[Variables]\n\(variables)\n") { file, craftMasterDirectory in
            let error = #expect(throws: MacCrafterError.self) {
                try CraftMasterConfiguration(at: file, target: target, craftMasterDirectory: craftMasterDirectory)
            }

            #expect(error?.description.contains("[Variables] \(key) must specify a blueprint repository URL") == true)
        }
    }

    @Test(arguments: [
        ("Compile/BuildType = Debug\n", "MissingSectionHeaderError"),
        ("[BlueprintSettings]\ncraft/craft-blueprints-kde.revision = ${Variables:Missing}\n", "InterpolationMissingOptionError"),
    ])
    func rejectsMalformedConfiguration(_ contents: String, diagnostic: String) throws {
        try withConfiguration("\(contents)\n\(repositoryVariables)\n") { file, craftMasterDirectory in
            let error = #expect(throws: MacCrafterError.self) {
                try CraftMasterConfiguration(at: file, target: target, craftMasterDirectory: craftMasterDirectory)
            }

            #expect(error?.description.contains(diagnostic) == true)
        }
    }
}
