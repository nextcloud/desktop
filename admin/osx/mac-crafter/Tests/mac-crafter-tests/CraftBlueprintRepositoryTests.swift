// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Testing
@testable import mac_crafter

struct CraftBlueprintRepositoryTests {
    private let repositoryURL = "[git]https://GitHub.com/Nextcloud/Craft-Blueprints-KDE.git/"

    @Test
    func usesConfiguredBranchAndLeavesMissingRefsToCraft() {
        #expect(craftBlueprintRepository(repositoryURL, branch: "custom", revision: "refs/tags/pinned") == "\(repositoryURL)|custom|")
        #expect(craftBlueprintRepository(repositoryURL, branch: nil, revision: nil) == repositoryURL)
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
}
