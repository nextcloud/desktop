//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

///
/// Local bundles in a temporary folder, as the system hands them to the extension.
///
enum LocalBundleFixture {
    ///
    /// Creates a bundle with `Index.zip` at the top, `Data/image.png` in a subfolder and, optionally, a symbolic link named `Current` or an executable `run.sh`.
    ///
    static func make(named name: String, withSymbolicLink: Bool = false, withExecutable: Bool = false) throws -> URL {
        let bundleUrl = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: bundleUrl.appendingPathComponent("Data"), withIntermediateDirectories: true)
        try Data("index".utf8).write(to: bundleUrl.appendingPathComponent("Index.zip"))
        try Data("image".utf8).write(to: bundleUrl.appendingPathComponent("Data/image.png"))

        if withSymbolicLink {
            try FileManager.default.createSymbolicLink(atPath: bundleUrl.appendingPathComponent("Current").path, withDestinationPath: "Data")
        }

        if withExecutable {
            let script = bundleUrl.appendingPathComponent("run.sh")
            try Data("#!/bin/sh\n".utf8).write(to: script)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        }

        return bundleUrl
    }
}
