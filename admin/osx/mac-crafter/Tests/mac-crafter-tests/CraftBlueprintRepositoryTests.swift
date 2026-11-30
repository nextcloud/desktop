// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import mac_crafter

struct CraftBlueprintRepositoryTests {
    private enum FixtureError: Error {
        case operationFailed
    }

    private let repositoryURL = "[git]https://GitHub.com/Nextcloud/Craft-Blueprints-KDE.git/"
    private let commitArguments = [
        "-c",
        "user.name=mac-crafter tests",
        "-c",
        "user.email=mac-crafter@example.invalid",
        "-c",
        "commit.gpgsign=false",
        "-c",
        "core.hooksPath=/dev/null",
        "commit",
        "--allow-empty",
        "-m",
    ]

    @Test
    func usesExplicitBranchAndDefaultsToMaster() {
        #expect(craftBlueprintRepository(repositoryURL, branch: "custom", revision: "refs/tags/pinned") == "\(repositoryURL)|custom|")
        #expect(craftBlueprintRepository(repositoryURL, branch: nil, revision: nil) == "\(repositoryURL)|master|")
    }

    @Test(arguments: ["stable-35.0", "Stable/Release", "v1.0", "a1b2c3d"])
    func usesBareAndQualifiedBranchRevisions(_ branch: String) {
        #expect(craftBlueprintRepository(repositoryURL, branch: nil, revision: branch) == "\(repositoryURL)|\(branch)|")
        #expect(craftBlueprintRepository(repositoryURL, branch: nil, revision: "refs/heads/\(branch)") == "\(repositoryURL)|\(branch)|")
    }

    @Test(arguments: ["refs/tags/pinned", String(repeating: "a", count: 40), String(repeating: "F", count: 64)])
    func preservesExplicitPins(_ revision: String) {
        #expect(craftBlueprintRepository(repositoryURL, branch: nil, revision: revision) == "\(repositoryURL)||\(revision)")
    }

    @Test(arguments: [
        "https://github.com/nextcloud/craft-blueprints-kde.git",
        "https://github.com/nextcloud/craft-blueprints-kde",
        "http://github.com:80/nextcloud/craft-blueprints-kde/",
        "[git]HTTPS://GitHub.COM:443/Nextcloud/Craft-Blueprints-KDE.GIT/",
    ])
    func identifiesEquivalentGitHubRepositoryURLs(_ url: String) {
        #expect(craftGitRepository(url) == "nextcloud/craft-blueprints-kde")
    }

    @Test(arguments: [
        "https://mirror.example.test/nextcloud/craft-blueprints-kde.git",
        "https://github.com@mirror.example.test/nextcloud/craft-blueprints-kde.git",
        "https://github.com:8443/nextcloud/craft-blueprints-kde.git",
        "ssh://git@github.com/nextcloud/craft-blueprints-kde.git",
        "git@github.com:nextcloud/craft-blueprints-kde.git",
        "https://github.com/nextcloud/craft-blueprints-kde/tree/master",
    ])
    func ignoresURLsOutsideGitHubRepositoryHTTPRoutes(_ url: String) {
        #expect(craftGitRepository(url) == nil)
    }

    @Test(arguments: ["/tmp/blueprints with spaces/craft-blueprints-kde", "custom checkout/craft-blueprints-kde"])
    func readsCraftCheckoutAfterSetupOutput(_ path: String) async throws {
        let checkout = try await craftBlueprintCheckout(["/usr/bin/printf", "%s\n", "Generate Settings", path])

        #expect(checkout == URL(fileURLWithPath: path))
    }

    @Test
    func rejectsFailedCheckoutQuery() async {
        await #expect(throws: MacCrafterError.self) {
            try await craftBlueprintCheckout(["false"])
        }
    }

    @Test(arguments: [false, true])
    func restoresGeneratedSettingsAfterSuccessOrFailure(_ shouldFail: Bool) async throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: directory) }

        let settings = directory.appendingPathComponent("BlueprintSettings.ini")
        let link = directory.appendingPathComponent("linked settings.ini")
        let original = Data("revision = release\n".utf8)
        try original.write(to: settings)
        try fileManager.createSymbolicLink(at: link, withDestinationURL: settings)

        do {
            let value = try await withPreservedBlueprintSettings(at: link) {
                try Data("revision =\n".utf8).write(to: link)
                if shouldFail {
                    throw FixtureError.operationFailed
                }
                return "checkout"
            }
            #expect(!shouldFail)
            #expect(value == "checkout")
        } catch FixtureError.operationFailed {
            #expect(shouldFail)
        }
        #expect(try Data(contentsOf: settings) == original)
        #expect(try fileManager.destinationOfSymbolicLink(atPath: link.path) == settings.path)
    }

    @Test(arguments: [false, true])
    func removesGeneratedSettingsWhenOriginallyAbsent(_ throughSymlink: Bool) async throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: directory) }

        let settings = directory.appendingPathComponent("BlueprintSettings.ini")
        let link = directory.appendingPathComponent("linked settings.ini")
        if throughSymlink {
            try fileManager.createSymbolicLink(at: link, withDestinationURL: settings)
        }
        let path = throughSymlink ? link : settings

        await #expect(throws: FixtureError.self) {
            try await withPreservedBlueprintSettings(at: path) {
                try Data("revision =\n".utf8).write(to: path)
                throw FixtureError.operationFailed
            }
        }
        #expect(!fileManager.fileExists(atPath: settings.path))
        if throughSymlink {
            #expect(try fileManager.destinationOfSymbolicLink(atPath: link.path) == settings.path)
        }
    }

    @Test
    func surfacesFailureToRestoreGeneratedSettings() async throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: directory) }

        let settings = directory.appendingPathComponent("BlueprintSettings.ini")
        try Data("revision = release\n".utf8).write(to: settings)

        await #expect(throws: CocoaError.self) {
            try await withPreservedBlueprintSettings(at: settings) {
                try fileManager.removeItem(at: settings)
                try fileManager.createDirectory(at: settings, withIntermediateDirectories: false)
            }
        }
    }

    @Test
    func readsPinnedCraftDefaultsWithoutChangingTheCachedCheckout() throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("mac-crafter pinned defaults \(UUID())")
        let craftMasterDirectory = directory.appendingPathComponent("craftmaster")
        try fileManager.createDirectory(at: craftMasterDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: directory) }

        let fixture = try #require(Bundle.module.url(forResource: "Config", withExtension: "py"))
        try fileManager.copyItem(at: fixture, to: craftMasterDirectory.appendingPathComponent("Config.py"))

        let checkout = directory.appendingPathComponent("craft-clone")
        let template = checkout.appendingPathComponent("CraftSettings.ini.template")
        _ = try git(["init", "--initial-branch", "master", "craft-clone"], in: directory)
        try "[Compile]\nBuildType = Debug\n".write(to: template, atomically: true, encoding: .utf8)
        _ = try git(["add", template.lastPathComponent], in: checkout)
        _ = try git(commitArguments + ["Pinned Craft defaults"], in: checkout)
        let pinnedRevision = try git(["rev-parse", "HEAD"], in: checkout)

        try "[Compile]\nBuildType = Release\n".write(to: template, atomically: true, encoding: .utf8)
        _ = try git(["add", template.lastPathComponent], in: checkout)
        _ = try git(commitArguments + ["Current Craft defaults"], in: checkout)
        let currentRevision = try git(["rev-parse", "HEAD"], in: checkout)
        let uncommittedTemplate = "[Compile]\nBuildType = RelWithDebInfo\n"
        try uncommittedTemplate.write(to: template, atomically: true, encoding: .utf8)

        let config = directory.appendingPathComponent("craftmaster.ini")
        func readSettings() throws -> CraftMasterConfiguration {
            try CraftMasterConfiguration(
                at: config,
                target: "macos-clang-arm64",
                blueprint: "nextcloud-client",
                craftMasterDirectory: craftMasterDirectory,
                prepareCraft: true
            )
        }

        let contents = """
        [General]
        CraftRevision = \(pinnedRevision)

        [Variables]
        Root = \(directory.path)
        """
        try contents.write(to: config, atomically: true, encoding: .utf8)
        #expect(try readSettings().compileBuildType == "Debug")

        let source = directory.appendingPathComponent("craft-source")
        _ = try git(["clone", checkout.absoluteString, source.path], in: directory)
        let sourceTemplate = source.appendingPathComponent(template.lastPathComponent)
        try "[Compile]\nBuildType = MinSizeRel\n".write(to: sourceTemplate, atomically: true, encoding: .utf8)
        _ = try git(["add", sourceTemplate.lastPathComponent], in: source)
        _ = try git(commitArguments + ["Refreshed Craft defaults"], in: source)
        let refreshedRevision = try git(["rev-parse", "HEAD"], in: source)

        let craftMaster = """
        from pathlib import Path
        import subprocess

        class CraftMaster:
            def _run(self, arguments, **kwargs):
                subprocess.run(arguments, check=True, **kwargs)

            def _init(self, workDir):
                checkout = str(Path(workDir) / "craft-clone")
                source = self.config.get("General", "CraftUrl")
                revision = self.config.get("General", "CraftRevision")
                self._run(["git", "clone", "--branch", "master", source, checkout])
                self._run(["git", "-C", checkout, "checkout", "--detach", revision])
        """
        try craftMaster.write(to: craftMasterDirectory.appendingPathComponent("CraftMaster.py"), atomically: true, encoding: .utf8)

        let refreshedContents = """
        [General]
        CraftUrl = \(source.absoluteString)
        CraftRevision = \(refreshedRevision)
        ForceClone = True

        [Variables]
        Root = \(directory.path)
        """
        try refreshedContents.write(to: config, atomically: true, encoding: .utf8)

        #expect(try readSettings().compileBuildType == "MinSizeRel")
        let symbolicRevision = refreshedContents.replacingOccurrences(of: refreshedRevision, with: "master")
        try symbolicRevision.write(to: config, atomically: true, encoding: .utf8)
        #expect(try readSettings().compileBuildType == "MinSizeRel")
        #expect(try git(["rev-parse", "HEAD"], in: checkout) == currentRevision)
        #expect(try String(contentsOf: template, encoding: .utf8) == uncommittedTemplate)
    }

    private func git(_ arguments: [String], in repository: URL) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-C", repository.path] + arguments
        process.standardOutput = output
        try process.run()

        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
