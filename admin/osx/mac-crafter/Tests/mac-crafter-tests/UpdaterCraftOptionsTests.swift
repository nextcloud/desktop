// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Testing
@testable import mac_crafter

struct UpdaterCraftOptionsTests {
    @Test
    func disablesUpdaterWithoutSparkle() {
        let options = Build.updaterCraftOptions(blueprintName: "nextcloud-client", sparkleFrameworkPath: nil)

        #expect(options == ["nextcloud-client.args=-DBUILD_UPDATER=OFF"])
    }

    @Test
    func enablesUpdaterWithSparkle() {
        let options = Build.updaterCraftOptions(
            blueprintName: "nextcloud-client",
            sparkleFrameworkPath: "/build/Sparkle.framework"
        )

        #expect(options == [
            "nextcloud-client.args=-DBUILD_UPDATER=ON",
            "nextcloud-client.sparkleLibPath=/build/Sparkle.framework",
        ])
    }
}
