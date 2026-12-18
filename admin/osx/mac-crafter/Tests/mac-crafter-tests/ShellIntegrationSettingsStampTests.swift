// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import mac_crafter

struct ShellIntegrationSettingsStampTests {
    private func makeRepo() throws -> URL {
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        return repo
    }

    @Test
    func stampIsStableForUnchangedInputs() throws {
        let repo = try makeRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let options = ["nextcloud-client.devMode=True", "nextcloud-client.buildType=Debug"]
        let first = Build.shellIntegrationSettingsStamp(repoRootURL: repo, craftOptions: options)
        let second = Build.shellIntegrationSettingsStamp(repoRootURL: repo, craftOptions: options)

        #expect(first == second)
    }

    @Test
    func stampChangesWithCraftOptions() throws {
        let repo = try makeRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let dev = Build.shellIntegrationSettingsStamp(repoRootURL: repo, craftOptions: ["nextcloud-client.devMode=True"])
        let branded = Build.shellIntegrationSettingsStamp(repoRootURL: repo, craftOptions: ["nextcloud-client.devMode=False"])

        #expect(dev != branded)
    }

    @Test
    func stampChangesWithBrandingFileContent() throws {
        let repo = try makeRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let nextcloudCmake = repo.appendingPathComponent("NEXTCLOUD.cmake")
        try "set(APPLICATION_REV_DOMAIN \"com.nextcloud.desktopclient\")".write(to: nextcloudCmake, atomically: true, encoding: .utf8)
        let before = Build.shellIntegrationSettingsStamp(repoRootURL: repo, craftOptions: [])

        try "set(APPLICATION_REV_DOMAIN \"com.example.branded\")".write(to: nextcloudCmake, atomically: true, encoding: .utf8)
        let after = Build.shellIntegrationSettingsStamp(repoRootURL: repo, craftOptions: [])

        #expect(before != after)
    }

    @Test
    func wipeIsNeededWhenStampIsMissing() throws {
        let stampFile = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: false)

        #expect(Build.needsShellIntegrationWipe(stampFile: stampFile, currentStamp: "abc"))
    }

    @Test
    func wipeIsNeededOnlyWhenStampDiffers() throws {
        let stampFile = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: false)
        try "abc".write(to: stampFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: stampFile) }

        #expect(!Build.needsShellIntegrationWipe(stampFile: stampFile, currentStamp: "abc"))
        #expect(Build.needsShellIntegrationWipe(stampFile: stampFile, currentStamp: "def"))
    }
}
