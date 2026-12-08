// SPDX-FileCopyrightText: Nextcloud GmbH
// SPDX-FileCopyrightText: 2024 Claudio Cambra
// SPDX-FileCopyrightText: 2025 Iva Horn
// SPDX-License-Identifier: GPL-2.0-or-later

import ArgumentParser
import Foundation

struct Codesign: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Codesigning script for the client.")
    
    @Argument(help: "Path to the Nextcloud desktop client app bundle.")
    var appBundlePath: String

    @Argument(help: "Code signing identity for desktop client and libs.")
    var codeSignIdentity: String

    @Argument(help: "Location of the entitlements manifest for the app.")
    var appEntitlements: String

    @Argument(help: "Location of the entitlements manifest for the file provider extension.")
    var fileProviderEntitlements: String

    @Argument(help: "Location of the entitlements manifest for the file provider UI extension.")
    var fileProviderUIEntitlements: String

    @Argument(help: "Location of the entitlements manifest for the Finder sync extension.")
    var finderSyncEntitlements: String

    mutating func run() async throws {
        let absolutePath = appBundlePath.hasPrefix("/") ? appBundlePath : "\(FileManager.default.currentDirectoryPath)/\(appBundlePath)"
        let url = URL(fileURLWithPath: absolutePath)
        let entitlements = try entitlements(for: url)
        try await Signer.signMainBundle(at: url, codeSignIdentity: codeSignIdentity, entitlements: entitlements)
    }

    func entitlements(for url: URL) throws -> [String: URL] {
        let finderSyncManifest = URL(fileURLWithPath: finderSyncEntitlements)
        let extensionEntitlementsDirectory = finderSyncManifest.deletingLastPathComponent()
        var entitlements: [String: URL] = [
            url.lastPathComponent: URL(fileURLWithPath: appEntitlements),
            "FileProviderExt.appex": URL(fileURLWithPath: fileProviderEntitlements),
            "FileProviderUIExt.appex": URL(fileURLWithPath: fileProviderUIEntitlements),
            "FinderSyncExt.appex": finderSyncManifest,
        ]

        let shareExtensionName = "ShareExt.appex"
        let shareExtension = url.appending(path: "Contents/PlugIns/\(shareExtensionName)")
        if FileManager.default.fileExists(atPath: shareExtension.path) {
            let manifest = extensionEntitlementsDirectory.appendingPathComponent("ShareExt.entitlements")
            guard FileManager.default.fileExists(atPath: manifest.path) else {
                throw MacCrafterError.signing("Share extension entitlement manifest does not exist: \(manifest.path)")
            }
            entitlements[shareExtensionName] = manifest
        }

        // Discover the branded login item names in the bundle. Both brokers use the same entitlements.
        let loginItemsLocation = url
            .appendingPathComponent("Contents")
            .appendingPathComponent("Library")
            .appendingPathComponent("LoginItems")

        if FileManager.default.fileExists(atPath: loginItemsLocation.path) {
            let loginItems = try FileManager.default.contentsOfDirectory(
                at: loginItemsLocation,
                includingPropertiesForKeys: nil
            ).filter {
                $0.pathExtension == "app"
            }

            if !loginItems.isEmpty {
                let loginItemEntitlements = extensionEntitlementsDirectory.appendingPathComponent("FinderSyncBroker.entitlements")

                guard FileManager.default.fileExists(atPath: loginItemEntitlements.path) else {
                    throw MacCrafterError.signing(
                        "Login item entitlement manifest does not exist: \(loginItemEntitlements.path)"
                    )
                }

                for loginItem in loginItems {
                    entitlements[loginItem.lastPathComponent] = loginItemEntitlements
                }
            }
        }
        return entitlements
    }
}
