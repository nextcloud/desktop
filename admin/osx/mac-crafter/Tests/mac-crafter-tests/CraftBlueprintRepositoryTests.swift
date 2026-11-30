// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import mac_crafter

struct CraftBlueprintRepositoryTests {
    private let repositoryURL = "[git]https://GitHub.com/Nextcloud/Craft-Blueprints-KDE.git/"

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

    @Test
    func readsLastLineOfCraftOutput() async throws {
        let value = try await craftQuery(["/usr/bin/printf", "%s\n", "Generate Settings", "MinSizeRel"])

        #expect(value == "MinSizeRel")
    }

    @Test(arguments: ["/usr/bin/false", "/usr/bin/true"])
    func rejectsFailedOrEmptyQuery(_ command: String) async {
        await #expect(throws: MacCrafterError.self) {
            try await craftQuery([command])
        }
    }

    @Test(arguments: ["/tmp/blueprints with spaces/craft-blueprints-kde", "custom checkout/craft-blueprints-kde"])
    func overridesBranchForMatchingCheckout(_ path: String) async throws {
        let build = try Build.parse(["--kde-blueprints-git-ref=feature-$kde", "--client-blueprints-git-ref=client"])

        let override = try await build.kdeBlueprintOverride(target: "macos-clang-arm64", arguments: checkoutQuery(path))
        #expect(override == """
        [macos-clang-arm64-BlueprintSettings]
        craft/craft-blueprints-kde.branch = feature-$$kde
        craft/craft-blueprints-kde.revision =

        """)
    }

    @Test
    func keepsSettingsForDifferentCheckout() async throws {
        let build = try Build.parse(["--kde-blueprints-git-ref=custom-kde"])

        let override = try await build.kdeBlueprintOverride(
            target: "macos-clang-arm64",
            arguments: checkoutQuery("/tmp/blueprints/other-checkout")
        )
        #expect(override == nil)
    }

    @Test
    func skipsCheckoutQueryWithoutMatchingRegistrationOverride() async throws {
        let noRef = try Build.parse([])
        let otherRepo = try Build.parse([
            "--kde-blueprints-git-url=https://example.test/different.git",
            "--kde-blueprints-git-ref=custom-kde",
        ])

        for build in [noRef, otherRepo] {
            let override = try await build.kdeBlueprintOverride(target: "macos-clang-arm64", arguments: ["/usr/bin/false"])
            #expect(override == nil)
        }
    }

    private func checkoutQuery(_ path: String) -> [String] {
        [
            "/bin/sh",
            "-c",
            #"test "$*" = "--offline -q --get checkoutDir craft/craft-blueprints-kde" && printf '%s\n' "$0""#,
            path,
        ]
    }
}
