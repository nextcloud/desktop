//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

///
/// The directory in the App Group container through which the extension hands files to the
/// desktop client, see src/gui/macOS/shareextensioninbox.h for the client side.
///
struct ShareExtensionInbox {
    static let targetsFormatVersion = 1

    let location: URL

    var targetsURL: URL { location.appendingPathComponent("targets.json", isDirectory: false) }
    var requestsURL: URL { location.appendingPathComponent("Requests", isDirectory: true) }
    var stagingURL: URL { location.appendingPathComponent("Staging", isDirectory: true) }

    init(location: URL) {
        self.location = location
    }

    init?(appGroupIdentifier: String) {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) else {
            return nil
        }
        self.init(location: container.appendingPathComponent("ShareExtension", isDirectory: true))
    }

    ///
    /// The sync folders the client last published, or none when it has not published any yet.
    ///
    func loadTargets() throws -> [ShareTarget] {
        struct Targets: Decodable {
            let version: Int
            let targets: [ShareTarget]
        }

        guard FileManager.default.fileExists(atPath: targetsURL.path) else {
            return []
        }

        let decoded = try JSONDecoder().decode(Targets.self, from: Data(contentsOf: targetsURL))
        return decoded.version == Self.targetsFormatVersion ? decoded.targets : []
    }

    ///
    /// Start assembling a new upload request.
    ///
    func beginUpload() throws -> StagedUpload {
        try StagedUpload(stagingDirectory: stagingURL.appendingPathComponent(UUID().uuidString, isDirectory: true),
                         requestsDirectory: requestsURL)
    }
}
