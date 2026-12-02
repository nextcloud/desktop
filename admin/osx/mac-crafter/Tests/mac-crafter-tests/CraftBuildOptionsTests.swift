// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Testing
@testable import mac_crafter

struct BuildOptionsTests {
    @Test
    func usesCraftDefaultsWhenOptionsAreOmitted() throws {
        let build = try Build.parse([])

        #expect(build.craftBuildTypeOptions.isEmpty)
        #expect(build.craftBuildTestsOptions.isEmpty)
    }

    @Test
    func forwardsExplicitBuildTypeToCraft() throws {
        let build = try Build.parse(["--build-type", "Release"])

        #expect(build.craftBuildTypeOptions == ["--buildtype", "Release"])
    }

    @Test(arguments: [("--build-tests", "True"), ("--no-build-tests", "False")])
    func explicitBuildTestsOptionsOverrideCraftDefaults(_ flag: String, _ value: String) throws {
        let build = try Build.parse([flag])

        #expect(build.craftBuildTestsOptions == ["--options", "nextcloud-client.buildTests=\(value)"])
    }
}
