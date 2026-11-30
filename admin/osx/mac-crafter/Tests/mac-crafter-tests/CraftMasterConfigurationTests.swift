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

    private func readConfiguration(
        at file: URL,
        target: String,
        craftMasterDirectory: URL,
        overrideFile: URL? = nil
    ) throws -> CraftMasterConfiguration {
        try CraftMasterConfiguration(
            at: file,
            target: target,
            blueprint: "nextcloud-client",
            craftMasterDirectory: craftMasterDirectory,
            overrideFile: overrideFile
        )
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
        BuildType = Debug

        [GeneralSettings]
        Compile/BuildType : Release

        [BlueprintSettings]
        nextcloud-client.buildtype = Debug

        [macos-clang-arm64-GeneralSettings]
        Compile/BuildType = MinSizeRel

        [macos-clang-arm64]
        General/Description = A setting with a continuation
            Compile/BuildType = RelWithDebInfo

        [macos-64-clang-GeneralSettings]
        Compile/BuildType = MinSizeRel

        [macos-64-clang]
        Compile/BuildType = ${Variables:BuildType}
        """

        try withConfiguration(contents) { file, craftMasterDirectory in
            let arm = try readConfiguration(at: file, target: target, craftMasterDirectory: craftMasterDirectory)
            let intel = try readConfiguration(at: file, target: "macos-64-clang", craftMasterDirectory: craftMasterDirectory)

            #expect(arm.kdeBlueprintsRevision == "stable-kde")
            #expect(arm.clientBlueprintsRevision == nil)
            #expect(arm.compileBuildType == "MinSizeRel")
            #expect(arm.blueprintBuildType == nil)
            #expect(intel.compileBuildType == "Debug")
            #expect(!FileManager.default.fileExists(atPath: file.appendingPathExtension("dump").path))
        }
    }

    @Test
    func readsSettingsWhenCraftMasterWritesDiagnostics() throws {
        let diagnostic = "\nimport sys\nprint('CraftMaster fixture diagnostic', file=sys.stderr)\n"

        try withConfiguration("[GeneralSettings]\nCompile/BuildType = Debug\n", fixtureSuffix: diagnostic) { file, craftMasterDirectory in
            let settings = try readConfiguration(at: file, target: target, craftMasterDirectory: craftMasterDirectory)

            #expect(settings.compileBuildType == "Debug")
        }
    }

    @Test
    func resolvesGeneratedBlueprintSettingsPathUnderConfiguredTargetRoot() throws {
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
            let settings = try readConfiguration(at: file, target: target, craftMasterDirectory: craftMasterDirectory)
            let expectedPath = workRoot.appendingPathComponent("selected target/etc/BlueprintSettings.ini").path

            #expect(settings.blueprintSettingsPath == expectedPath)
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
            "[GeneralSettings]\nCompile/BuildType = Debug\n",
            fixtureSuffix: customModule
        ) { file, craftMasterDirectory in
            let settings = try readConfiguration(at: file, target: target, craftMasterDirectory: craftMasterDirectory)

            #expect(settings.compileBuildType == "Debug")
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
            #expect(settings.compileBuildType == "Release")
            #expect(settings.buildType == "MinSizeRel")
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

    @Test
    func buildUsesDeferredCraftSettings() throws {
        let contents = """
        [GeneralSettings]
        Compile/BuildType = Release

        [\(target)-GeneralSettings]
        Compile/BuildType = MinSizeRel

        [\(target)]
        Variables/RequestedType = Debug
        Compile/BuildType = $${Variables:RequestedType}
        """

        try withConfiguration(contents) { file, craftMasterDirectory in
            let build = try Build.parse([])
            let arm = try build.craftSettings(at: file, target: target, craftMasterDirectory: craftMasterDirectory)
            let intel = try build.craftSettings(at: file, target: "macos-64-clang", craftMasterDirectory: craftMasterDirectory)

            #expect(arm.compileBuildType == "Debug")
            #expect(arm.buildType == "Debug")
            #expect(intel.compileBuildType == "Release")
        }
    }

    @Test
    func preparesFreshCraftTemplateWhenNeededForDeferredSetting() throws {
        let contents = """
        [General]
        ForceClone = True

        [GeneralSettings]
        Compile/BuildType = $${Compile:DefaultType}
        """
        let craftMaster = #"""
        from pathlib import Path

        class CraftMaster:
            def _run(self, arguments, **kwargs):
                raise AssertionError(arguments)

            def _init(self, workDir):
                assert not self.config.getBool("General", "ForceClone")
                checkout = Path(workDir) / "craft-clone"
                checkout.mkdir()
                (checkout / "CraftSettings.ini.template").write_text("[Compile]\nDefaultType = Debug\n", encoding="utf-8")
                print("Craft fixture prepared")
        """#

        try withConfiguration(contents) { file, craftMasterDirectory in
            let script = craftMasterDirectory.appendingPathComponent("CraftMaster.py")
            try craftMaster.write(to: script, atomically: true, encoding: .utf8)
            let settings = try CraftMasterConfiguration(
                at: file,
                target: target,
                blueprint: "nextcloud-client",
                craftMasterDirectory: craftMasterDirectory,
                prepareCraft: true
            )

            #expect(settings.compileBuildType == "Debug")
        }
    }

    @Test(arguments: ["--build-tests", "--no-build-tests"])
    func commandLineOverridesConfiguredValues(_ testFlag: String) throws {
        let explicitBuildTests = testFlag == "--build-tests" ? "True" : "False"
        let contents = """
        [Variables]
        Revision = stable
        BuildType = Release

        [GeneralSettings]
        Compile/BuildType = ${Variables:BuildType}

        [BlueprintSettings]
        craft/craft-blueprints-kde.revision = ${Variables:Revision}
        craft/craft-blueprints-nextcloud.branch = stable-client
        nextcloud-client.buildType = MinSizeRel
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
            #expect(settings.compileBuildType == "Debug")
            #expect(settings.buildType == "Debug")
            #expect(build.craftBuildTestsOptions == ["--options", "nextcloud-client.buildTests=\(explicitBuildTests)"])
            #expect(build.craftOfflineOptions == ["--offline"])
        }
    }

    @Test(arguments: ["etc/blueprints/locations", "custom blueprint root"])
    func matchingBlueprintOverrideReplacesConfiguredBranchAndRevision(_ blueprintRoot: String) throws {
        let contents = """
        [BlueprintSettings]
        craft/craft-blueprints-kde.branch = configured-kde
        craft/craft-blueprints-kde.revision = ${Variables:MissingRevision}
        craft/craft-blueprints-nextcloud.revision = stable-client

        [\(target)-BlueprintSettings]
        craft/craft-blueprints-kde.branch = target-kde
        craft/craft-blueprints-kde.revision = ${Variables:MissingRevision}
        """

        try withConfiguration(contents) { file, craftMasterDirectory in
            let branch = "custom-$kde"
            let build = try Build.parse([
                "--kde-blueprints-git-ref=\(branch)",
                "--client-blueprints-git-ref=custom-client",
            ])
            let checkout = file.deletingLastPathComponent()
                .appendingPathComponent(blueprintRoot)
                .appendingPathComponent("craft-blueprints-kde")
            let generatedOverride = try build.blueprintOverrides(target: target, checkout: checkout)
            let overlay = try #require(generatedOverride)
            let lines = overlay.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }

            #expect(lines.contains("[BlueprintSettings]"))
            #expect(lines.contains("[\(target)-BlueprintSettings]"))
            #expect(lines.filter { $0 == "craft/craft-blueprints-kde.branch = custom-$$kde" }.count == 2)
            #expect(lines.filter { $0 == "craft/craft-blueprints-kde.revision =" }.count == 2)
            #expect(!overlay.contains("craft/craft-blueprints-nextcloud."))

            let overrideFile = file.deletingLastPathComponent().appendingPathComponent("override.ini")
            try overlay.write(to: overrideFile, atomically: true, encoding: .utf8)
            let settings = try readConfiguration(
                at: file,
                target: target,
                craftMasterDirectory: craftMasterDirectory,
                overrideFile: overrideFile
            )

            #expect(settings.kdeBlueprintsBranch == branch)
            #expect(settings.kdeBlueprintsRevision == nil)
            #expect(settings.clientBlueprintsRevision == "stable-client")
        }
    }

    @Test
    func neutralBlueprintOverrideClearsConfiguredKDEBranchAndRevision() throws {
        let contents = """
        [BlueprintSettings]
        craft/craft-blueprints-kde.branch = release
        craft/craft-blueprints-kde.revision = stable
        craft/craft-blueprints-nextcloud.revision = stable-client

        [\(target)-BlueprintSettings]
        craft/craft-blueprints-kde.branch = target-release
        craft/craft-blueprints-kde.revision = target-stable
        """

        try withConfiguration(contents) { file, craftMasterDirectory in
            let build = try Build.parse(["--kde-blueprints-git-ref=custom-kde"])
            let generatedOverride = try build.blueprintOverrides(target: target)
            let overlay = try #require(generatedOverride)
            let lines = overlay.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }

            #expect(lines.filter { $0 == "craft/craft-blueprints-kde.branch =" }.count == 2)
            #expect(lines.filter { $0 == "craft/craft-blueprints-kde.revision =" }.count == 2)

            let overrideFile = file.deletingLastPathComponent().appendingPathComponent("override.ini")
            try overlay.write(to: overrideFile, atomically: true, encoding: .utf8)
            let settings = try readConfiguration(
                at: file,
                target: target,
                craftMasterDirectory: craftMasterDirectory,
                overrideFile: overrideFile
            )

            #expect(settings.kdeBlueprintsBranch == nil)
            #expect(settings.kdeBlueprintsRevision == nil)
            #expect(settings.clientBlueprintsRevision == "stable-client")
        }
    }

    @Test
    func unrelatedBlueprintOverrideDoesNotChangeCraftConfiguration() throws {
        let build = try Build.parse([
            "--kde-blueprints-git-url=https://example.test/different.git",
            "--kde-blueprints-git-ref=custom-kde",
            "--client-blueprints-git-ref=custom-client",
        ])
        let checkout = FileManager.default.temporaryDirectory.appendingPathComponent("craft-blueprints-kde")

        #expect(try build.blueprintOverrides(target: target, checkout: checkout) == nil)
    }

    @Test
    func selectedCheckoutMustMatchRequestedRepository() throws {
        let build = try Build.parse(["--kde-blueprints-git-ref=custom-kde"])
        let checkout = FileManager.default.temporaryDirectory.appendingPathComponent("other-blueprints")

        #expect(try build.blueprintOverrides(target: target, checkout: checkout) == nil)
    }

    @Test
    func buildFallsBackWhenSettingsAreAbsent() throws {
        try withConfiguration("[macos-clang-arm64]\nGeneral/ABI = macos-clang-arm64\n") { file, craftMasterDirectory in
            let build = try Build.parse([])
            let settings = try build.craftSettings(at: file, target: target, craftMasterDirectory: craftMasterDirectory)

            #expect(settings.kdeBlueprintsRepository == "\(kdeBlueprints)|master|")
            #expect(settings.clientBlueprintsRepository == "\(clientBlueprints)|master|")
            #expect(settings.compileBuildType == "RelWithDebInfo")
            #expect(settings.buildType == "RelWithDebInfo")
        }
    }

    @Test
    func rejectsMalformedConfiguration() throws {
        try withConfiguration("Compile/BuildType = Debug\n") { file, craftMasterDirectory in
            let error = #expect(throws: MacCrafterError.self) {
                try readConfiguration(at: file, target: target, craftMasterDirectory: craftMasterDirectory)
            }

            #expect(error?.description.contains("MissingSectionHeaderError") == true)
        }
    }
}
