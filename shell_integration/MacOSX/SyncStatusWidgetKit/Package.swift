// swift-tools-version: 6.1
// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import PackageDescription

let package = Package(
    name: "SyncStatusWidgetKit",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "SyncStatusWidgetKit",
            targets: ["SyncStatusWidgetKit"]
        )
    ],
    targets: [
        .target(name: "SyncStatusWidgetKit"),
        .testTarget(
            name: "SyncStatusWidgetKitTests",
            dependencies: ["SyncStatusWidgetKit"]
        )
    ]
)
