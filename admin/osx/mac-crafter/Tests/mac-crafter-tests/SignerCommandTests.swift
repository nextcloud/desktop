// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import mac_crafter

struct SignerCommandTests {
    private let location = URL(fileURLWithPath: "/build/NextcloudDev.app")

    @Test
    func omitsTimestampForDevelopmentIdentity() {
        let command = Signer.signCommand(
            for: location,
            codeSignIdentity: "Apple Development: Iva Horn (U949586L5B)",
            entitlements: nil
        )

        #expect(command.contains("--timestamp") == false)
        #expect(command.contains("--force"))
        #expect(command.contains("--options=runtime"))
        #expect(command.contains("--sign=\"Apple Development: Iva Horn (U949586L5B)\""))
        #expect(command.contains("--preserve-metadata=entitlements"))
    }

    @Test
    func keepsTimestampForDeveloperIDIdentity() {
        let command = Signer.signCommand(
            for: location,
            codeSignIdentity: "Developer ID Application: Nextcloud GmbH (NKUJUXUJ3B)",
            entitlements: nil
        )

        #expect(command.contains("--timestamp"))
    }

    @Test
    func usesEntitlementsWhenProvided() {
        let entitlements = URL(fileURLWithPath: "/build/macosx.entitlements")
        let command = Signer.signCommand(
            for: location,
            codeSignIdentity: "Apple Development: Iva Horn (U949586L5B)",
            entitlements: entitlements
        )

        #expect(command.contains("--entitlements=\"/build/macosx.entitlements\""))
        #expect(command.contains("--preserve-metadata") == false)
    }
}
