// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import mac_crafter

struct CraftMasterConfigurationTests {
    private let target = "macos-clang-arm64"
    private let kdeBlueprints = "https://github.com/nextcloud/craft-blueprints-kde.git"
    private let clientBlueprints = "https://github.com/nextcloud/desktop-client-blueprints.git"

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

        [Variables]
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

            #expect(arm.kdeBlueprintsRevision == "stable-kde")
            #expect(arm.clientBlueprintsRevision == nil)
            #expect(arm.clientBlueprintsBranch == "stable-client")
            #expect(intel.clientBlueprintsBranch == "next-intel")
            #expect(!FileManager.default.fileExists(atPath: file.appendingPathExtension("dump").path))
        }
    }

    @Test
    func readsSettingsWhenCraftMasterWritesDiagnostics() throws {
        let diagnostic = "\nimport sys\nprint('CraftMaster fixture diagnostic', file=sys.stderr)\n"

        try withConfiguration("[BlueprintSettings]\ncraft/craft-blueprints-kde.branch = testing\n", fixtureSuffix: diagnostic) { file, craftMasterDirectory in
            let settings = try CraftMasterConfiguration(at: file, target: target, craftMasterDirectory: craftMasterDirectory)

            #expect(settings.kdeBlueprintsBranch == "testing")
        }
    }

    @Test
    func resolvesConfiguredTargetRoot() throws {
        let workRoot = FileManager.default.temporaryDirectory.appendingPathComponent("mac-crafter work \(UUID())")
        let contents = """
        [Variables]
        Root = \(workRoot.path)
        TargetFolder = selected target

        [Settings]
        Root = default target

        [\(target)-Settings]
        Root = ${Variables:TargetFolder}
        """

        try withConfiguration(contents) { file, craftMasterDirectory in
            let settings = try CraftMasterConfiguration(at: file, target: target, craftMasterDirectory: craftMasterDirectory)
            let expectedPath = workRoot.appendingPathComponent("selected target").path

            #expect(settings.craftRoot == expectedPath)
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
            "[BlueprintSettings]\ncraft/craft-blueprints-kde.branch = testing\n",
            fixtureSuffix: customModule
        ) { file, craftMasterDirectory in
            let settings = try CraftMasterConfiguration(at: file, target: target, craftMasterDirectory: craftMasterDirectory)

            #expect(settings.kdeBlueprintsBranch == "testing")
        }
    }

    @Test
    func buildUsesConfiguredDefaults() throws {
        let contents = """
        [GeneralSettings]
        Compile/BuildType = Release

        [BlueprintSettings]
        craft/craft-blueprints-kde.revision = stable-kde
        craft/craft-blueprints-nextcloud.revision = stable-client
        nextcloud-client.buildTests = False

        [macos-clang-arm64-BlueprintSettings]
        craft/craft-blueprints-nextcloud.revision = 6e684481b778f177944642f588e6e6f3ed95f558
        nextcloud-client.buildType = MinSizeRel
        nextcloud-client.buildTests = Yes
        """

        try withConfiguration(contents) { file, craftMasterDirectory in
            let build = try Build.parse([])
            let settings = try build.craftSettings(at: file, target: target, craftMasterDirectory: craftMasterDirectory)

            #expect(settings.kdeBlueprintsRepository == "\(kdeBlueprints)|stable-kde|")
            #expect(settings.clientBlueprintsRepository == "\(clientBlueprints)||6e684481b778f177944642f588e6e6f3ed95f558")
            #expect(build.craftBuildTypeOptions.isEmpty)
            #expect(build.craftBuildTestsOptions.isEmpty)
            #expect(build.craftOfflineOptions.isEmpty)
        }
    }

    @Test(arguments: [
        "https://github.com/nextcloud/craft-blueprints-nextcloud.git",
        "https://github.com/nextcloud/desktop-client-blueprints.git",
        "http://github.com/nextcloud/craft-blueprints-nextcloud/",
        "https://github.com/nextcloud/desktop-client-blueprints.git/",
    ])
    func officialRepositoryAliasesUseConfiguredBranches(_ clientURL: String) throws {
        let contents = """
        [BlueprintSettings]
        craft/craft-blueprints-kde.branch = stable-kde
        craft/craft-blueprints-nextcloud.branch = stable-client
        """
        let kdeURL = "http://github.com/nextcloud/craft-blueprints-kde/"

        try withConfiguration(contents) { file, craftMasterDirectory in
            let build = try Build.parse([
                "--kde-blueprints-git-url=\(kdeURL)",
                "--client-blueprints-git-url=\(clientURL)",
            ])
            let settings = try build.craftSettings(at: file, target: target, craftMasterDirectory: craftMasterDirectory)

            #expect(settings.kdeBlueprintsRepository == "\(kdeURL)|stable-kde|")
            #expect(settings.clientBlueprintsRepository == "\(clientURL)|stable-client|")
        }
    }

    @Test
    func unrelatedRepositoriesKeepTheirDefaultBranch() throws {
        let contents = """
        [BlueprintSettings]
        craft/craft-blueprints-kde.revision = stable-kde
        craft/craft-blueprints-nextcloud.revision = stable-client
        """

        let kdeFork = "https://github.com/fork/craft-blueprints-kde.git"
        let clientFork = "https://example.test/nextcloud/craft-blueprints-nextcloud.git"

        try withConfiguration(contents) { file, craftMasterDirectory in
            let build = try Build.parse([
                "--kde-blueprints-git-url=\(kdeFork)",
                "--client-blueprints-git-url=\(clientFork)",
            ])
            let settings = try build.craftSettings(at: file, target: target, craftMasterDirectory: craftMasterDirectory)

            #expect(settings.kdeBlueprintsRepository == "\(kdeFork)|master|")
            #expect(settings.clientBlueprintsRepository == "\(clientFork)|master|")
        }
    }

    @Test(arguments: ["--build-tests", "--no-build-tests"])
    func commandLineOverridesConfiguredValues(_ testFlag: String) throws {
        let explicitBuildTests = testFlag == "--build-tests" ? "True" : "False"
        let contents = """
        [Variables]
        Revision = stable

        [BlueprintSettings]
        craft/craft-blueprints-kde.revision = ${Variables:Revision}
        craft/craft-blueprints-nextcloud.branch = stable-client
        """

        try withConfiguration(contents) { file, craftMasterDirectory in
            let build = try Build.parse([
                "--build-type=Debug",
                "--kde-blueprints-git-ref=custom-kde",
                "--client-blueprints-git-ref=custom-client",
                "--offline",
                testFlag,
            ])
            let settings = try build.craftSettings(at: file, target: target, craftMasterDirectory: craftMasterDirectory)

            #expect(settings.kdeBlueprintsRepository == "\(kdeBlueprints)|custom-kde|")
            #expect(settings.clientBlueprintsRepository == "\(clientBlueprints)|custom-client|")
            #expect(build.craftBuildTypeOptions == ["--buildtype", "Debug", "--options", "nextcloud-client.buildType=Debug"])
            #expect(build.craftBuildTestsOptions == ["--options", "nextcloud-client.buildTests=\(explicitBuildTests)"])
            #expect(build.craftOfflineOptions == ["--offline"])
        }
    }

    @Test
    func buildFallsBackWhenSettingsAreAbsent() throws {
        try withConfiguration("[macos-clang-arm64]\nGeneral/ABI = macos-clang-arm64\n") { file, craftMasterDirectory in
            let build = try Build.parse([])
            let settings = try build.craftSettings(at: file, target: target, craftMasterDirectory: craftMasterDirectory)

            #expect(settings.kdeBlueprintsRepository == "\(kdeBlueprints)|master|")
            #expect(settings.clientBlueprintsRepository == "\(clientBlueprints)|master|")
            #expect(build.craftBuildTypeOptions.isEmpty)
        }
    }

    @Test(arguments: [
        ("Compile/BuildType = Debug\n", "MissingSectionHeaderError"),
        ("[BlueprintSettings]\ncraft/craft-blueprints-kde.revision = ${Variables:Missing}\n", "InterpolationMissingOptionError"),
    ])
    func rejectsMalformedConfiguration(_ contents: String, diagnostic: String) throws {
        try withConfiguration(contents) { file, craftMasterDirectory in
            let build = try Build.parse(["--kde-blueprints-git-ref=custom-kde"])
            let error = #expect(throws: MacCrafterError.self) {
                try build.craftSettings(at: file, target: target, craftMasterDirectory: craftMasterDirectory)
            }

            #expect(error?.description.contains(diagnostic) == true)
        }
    }
}
