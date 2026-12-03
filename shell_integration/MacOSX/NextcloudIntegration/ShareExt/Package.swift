// swift-tools-version: 6.1
//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

// Runs the platform-neutral logic of the Share extension under `swift test`. The extension
// itself is built by the ShareExt target of NextcloudIntegration.xcodeproj.

import PackageDescription

let package = Package(
    name: "ShareExt",
    platforms: [
        .macOS(.v13)
    ],
    targets: [
        .target(
            name: "ShareExtCore",
            path: ".",
            exclude: ["Info.plist", "Info.plist.license", "Localizable.xcstrings", "Localizable.xcstrings.license", "ShareViewController.swift", "Tests", "UploadView.swift"],
            sources: ["ShareExtensionInbox.swift", "ShareTarget.swift", "StagedUpload.swift", "UploadModel.swift"]
        ),
        .testTarget(
            name: "ShareExtCoreTests",
            dependencies: ["ShareExtCore"],
            path: "Tests/ShareExtCoreTests"
        )
    ],
    swiftLanguageModes: [.v5]
)
