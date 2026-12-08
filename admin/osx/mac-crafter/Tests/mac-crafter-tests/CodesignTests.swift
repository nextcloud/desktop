// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import mac_crafter

struct CodesignTests {
    @Test(arguments: [false, true])
    func looksUpShareEntitlementsOnlyWhenExtensionIsPresent(hasShareExtension: Bool) throws {
        let root = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Nextcloud.app")
        let shareManifest = root.appendingPathComponent("ShareExt.entitlements")

        if hasShareExtension {
            try FileManager.default.createDirectory(
                at: app.appending(path: "Contents/PlugIns/ShareExt.appex"),
                withIntermediateDirectories: true
            )
            try Data().write(to: shareManifest)
        }

        let entitlements = try makeCommand(app: app, root: root).entitlements(for: app)
        let expectedShareManifest = hasShareExtension ? shareManifest : nil
        #expect(entitlements["ShareExt.appex"] == expectedShareManifest)
        #expect(entitlements["FinderSyncExt.appex"] == root.appendingPathComponent("FinderSyncExt.entitlements"))
    }

    @Test
    func failsBeforeSigningWhenShareEntitlementsAreMissing() async throws {
        let root = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Nextcloud.app")
        try FileManager.default.createDirectory(
            at: app.appending(path: "Contents/PlugIns/ShareExt.appex"),
            withIntermediateDirectories: true
        )
        var command = try makeCommand(app: app, root: root)

        let error = await #expect(throws: MacCrafterError.self) {
            try await command.run()
        }
        #expect(error?.description.contains(root.appendingPathComponent("ShareExt.entitlements").path) == true)
    }

    @Test
    func usesSharedEntitlementsForBothBrokerLoginItems() throws {
        let root = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Nextcloud.app")
        let manifest = root.appendingPathComponent("FinderSyncBroker.entitlements")
        try Data().write(to: manifest)

        let loginItems = app.appending(path: "Contents/Library/LoginItems")
        let bundles = ["TEAM.com.example.client.FinderSyncBroker.app", "TEAM.com.example.client.ShareExtensionBroker.app"]
        for bundle in bundles {
            try FileManager.default.createDirectory(at: loginItems.appendingPathComponent(bundle), withIntermediateDirectories: true)
        }

        let entitlements = try makeCommand(app: app, root: root).entitlements(for: app)
        for bundle in bundles {
            #expect(entitlements[bundle] == manifest)
        }
    }

    private func makeFixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func makeCommand(app: URL, root: URL) throws -> Codesign {
        try Codesign.parse([
            app.path,
            "-",
            root.appendingPathComponent("Nextcloud.entitlements").path,
            root.appendingPathComponent("FileProviderExt.entitlements").path,
            root.appendingPathComponent("FileProviderUIExt.entitlements").path,
            root.appendingPathComponent("FinderSyncExt.entitlements").path,
        ])
    }
}
