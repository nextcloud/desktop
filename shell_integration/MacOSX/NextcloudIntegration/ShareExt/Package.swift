// swift-tools-version: 6.1
//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

// The extension is built by the ShareExt target of NextcloudIntegration.xcodeproj.

import PackageDescription

let package = Package(
    name: "ShareExt",
    platforms: [
        .macOS(.v13)
    ],
    dependencies: [
        .package(url: "https://github.com/nextcloud/NextcloudKit", from: "7.8.0")
    ],
    targets: [
        .target(
            name: "ShareExtCore",
            dependencies: [
                .product(name: "NextcloudKit", package: "NextcloudKit")
            ],
            path: ".",
            exclude: [
                "Info.plist",
                "Info.plist.license",
                "Localizable.xcstrings",
                "Localizable.xcstrings.license",
                "ShareAccountClient.swift",
                "ShareExt-Bridging-Header.h",
                "ShareExtensionCredentialProtocol.h",
                "ShareExtensionPeerRequirement.h",
                "ShareViewController.swift",
                "Tests",
                "UploadView.swift"
            ],
            sources: [
                "ShareAttachment.swift",
                "ShareTarget.swift",
                "ShareTransfer.swift",
                "ShareUploadSession.swift",
                "UploadModel.swift"
            ]
        ),
        .testTarget(
            name: "ShareExtCoreTests",
            dependencies: ["ShareExtCore"],
            path: "Tests/ShareExtCoreTests"
        )
    ],
    swiftLanguageModes: [.v5]
)
