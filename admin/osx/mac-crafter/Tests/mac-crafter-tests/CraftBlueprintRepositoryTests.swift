// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import mac_crafter

struct CraftBlueprintRepositoryTests {
    private let missingRepository = FileManager.default.temporaryDirectory
        .appendingPathComponent("missing mac-crafter repository \(UUID())").path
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
    func distinguishesMovingBranchesFromPinnedRevisions() async throws {
        let repository = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-crafter repository \(UUID())")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repository) }

        let branch = "stable/release"
        _ = try git(["init", "--initial-branch", branch], in: repository)
        _ = try git(commitArguments + ["Blueprint fixture"], in: repository)
        _ = try git(["-c", "tag.gpgSign=false", "tag", "pinned"], in: repository)
        _ = try git(["-c", "tag.gpgSign=false", "tag", "ambiguous"], in: repository)
        _ = try git(["branch", "topic/refs/heads/missing"], in: repository)
        let commit = try git(["rev-parse", "HEAD"], in: repository)
        _ = try git(commitArguments + ["Moving branch fixture"], in: repository)
        _ = try git(["branch", "ambiguous"], in: repository)
        let path = repository.path
        let craftURL = "[git]\(repository.absoluteString)"

        #expect(try await craftBlueprintRepository(path, branch: nil, revision: branch) == "\(path)|\(branch)|")
        #expect(try await craftBlueprintRepository(craftURL, branch: nil, revision: branch) == "\(craftURL)|\(branch)|")
        #expect(try await craftBlueprintRepository(path, branch: nil, revision: "refs/heads/\(branch)") == "\(path)|\(branch)|")
        #expect(try await craftBlueprintRepository(path, branch: nil, revision: "refs/heads/ambiguous") == "\(path)|ambiguous|")
        #expect(try await craftBlueprintRepository(path, branch: nil, revision: "pinned") == "\(path)||refs/tags/pinned")
        #expect(try await craftBlueprintRepository(path, branch: nil, revision: "ambiguous") == "\(path)||refs/tags/ambiguous")
        #expect(try await craftBlueprintRepository(path, branch: nil, revision: "refs/tags/pinned") == "\(path)||refs/tags/pinned")
        #expect(try await craftBlueprintRepository(path, branch: nil, revision: "missing") == "\(path)||missing")
        #expect(try await craftBlueprintRepository(path, branch: nil, revision: commit) == "\(path)||\(commit)")

        let mirroredRepository = try await craftBlueprintRepository(
            missingRepository,
            branch: nil,
            revision: branch,
            probeURL: craftURL,
            checkout: URL(fileURLWithPath: missingRepository, isDirectory: true)
        )
        #expect(mirroredRepository == "\(missingRepository)|\(branch)|")
    }

    @Test
    func probesTheCachedCheckoutRemoteInsteadOfTheConfiguredMirror() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-crafter cached checkout \(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let branch = "stable/release"
        let upstream = directory.appendingPathComponent("upstream")
        let checkout = directory.appendingPathComponent("cached")
        _ = try git(["init", "--initial-branch", branch, "upstream"], in: directory)
        _ = try git(commitArguments + ["Blueprint fixture"], in: upstream)
        _ = try git(["clone", "upstream", "cached"], in: directory)
        _ = try git(["remote", "set-url", "origin", missingRepository], in: checkout)
        _ = try git(["remote", "add", "working", "../upstream"], in: checkout)
        _ = try git(["config", "branch.\(branch).remote", "working"], in: checkout)

        let repository = try await craftBlueprintRepository(
            "https://example.test/blueprints.git",
            branch: nil,
            revision: branch,
            probeURL: missingRepository,
            checkout: checkout
        )
        #expect(repository == "https://example.test/blueprints.git|\(branch)|")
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

    @Test
    func usesExplicitAndFallbackBranchesWithoutContactingRemote() async throws {
        #expect(try await craftBlueprintRepository(missingRepository, branch: "custom", revision: "stable") == "\(missingRepository)|custom|")
        #expect(try await craftBlueprintRepository(missingRepository, branch: nil, revision: nil) == "\(missingRepository)|master|")
    }

    @Test(arguments: ["refs/tags/pinned", String(repeating: "a", count: 40), String(repeating: "a", count: 64)])
    func preservesExplicitPinsWithoutContactingRemote(_ revision: String) async throws {
        #expect(try await craftBlueprintRepository(missingRepository, branch: nil, revision: revision) == "\(missingRepository)||\(revision)")
    }

    @Test
    func preservesConfiguredRevisionWithoutContactingRemoteInOfflineMode() async throws {
        let repository = try await craftBlueprintRepository(
            missingRepository,
            branch: nil,
            revision: "stable",
            offline: true,
            probeURL: missingRepository
        )
        #expect(repository == "\(missingRepository)||stable")
    }

    @Test
    func failsWhenRemoteCannotBeQueried() async {
        await #expect(throws: MacCrafterError.self) {
            try await craftBlueprintRepository(missingRepository, branch: nil, revision: "stable")
        }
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
