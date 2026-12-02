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
        #expect(build.developerBuildOptions.isEmpty)
    }

    @Test
    func usesConfiguredDeveloperBuildTypeWhenRequested() throws {
        let build = try Build.parse(["--dev"])

        #expect(build.craftBuildTypeOptions.isEmpty)
        #expect(build.developerBuildOptions == ["--variables", "BuildType=${Variables:DeveloperBuildType}"])
    }

    @Test(arguments: [[], ["--dev"]])
    func explicitBuildTypeWinsInBothModes(_ mode: [String]) throws {
        let build = try Build.parse(mode + ["--build-type", "Release"])
        let expected = ["--buildtype", "Release", "--options", "nextcloud-client.buildType=Release"]

        #expect(build.craftBuildTypeOptions == expected)
        #expect(build.developerBuildOptions.isEmpty)
    }

    @Test(arguments: [("--build-tests", "True"), ("--no-build-tests", "False")])
    func explicitBuildTestsOptionsOverrideCraftDefaults(_ flag: String, _ value: String) throws {
        let build = try Build.parse([flag])

        #expect(build.craftBuildTestsOptions == ["--options", "nextcloud-client.buildTests=\(value)"])
    }
}
