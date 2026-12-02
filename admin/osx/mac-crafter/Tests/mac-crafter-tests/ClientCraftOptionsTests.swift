// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Testing
@testable import mac_crafter

struct ClientCraftOptionsTests {
    @Test
    func disablesUpdaterWithoutSparkle() {
        let options = Build.clientCraftOptions(
            blueprintName: "nextcloud-client",
            sparkleFrameworkPath: nil,
            buildCommandLineClient: true
        )

        #expect(options == ["nextcloud-client.args=-DBUILD_UPDATER=OFF -DBUILD_COMMAND_LINE_CLIENT=ON"])
    }

    @Test
    func enablesUpdaterWithSparkle() {
        let options = Build.clientCraftOptions(
            blueprintName: "nextcloud-client",
            sparkleFrameworkPath: "/build/Sparkle.framework",
            buildCommandLineClient: true
        )

        #expect(options == [
            "nextcloud-client.args=-DBUILD_UPDATER=ON -DBUILD_COMMAND_LINE_CLIENT=ON",
            "nextcloud-client.sparkleLibPath=/build/Sparkle.framework",
        ])
    }

    @Test
    func disablesCommandLineClient() {
        let options = Build.clientCraftOptions(
            blueprintName: "nextcloud-client",
            sparkleFrameworkPath: nil,
            buildCommandLineClient: false
        )

        #expect(options == ["nextcloud-client.args=-DBUILD_UPDATER=OFF -DBUILD_COMMAND_LINE_CLIENT=OFF"])
    }
}
