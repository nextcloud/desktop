// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

extension SendableItemMetadata {
    /// Successful properties from a single DAV response for this file ID.
    func davProperties(in responseBody: Data) -> [XMLElement]? {
        let dav = "DAV:"
        let ownCloud = "http://owncloud.org/ns"
        guard !responseBody.isEmpty,
              let document = try? XMLDocument(data: responseBody, options: [.nodeLoadExternalEntitiesNever]),
              let responses = document.rootElement()?.elements(forLocalName: "response", uri: dav),
              responses.count == 1,
              let response = responses.first
        else {
            return nil
        }

        let properties = response.elements(forLocalName: "propstat", uri: dav).compactMap { propstat -> XMLElement? in
            let status = propstat.elements(forLocalName: "status", uri: dav).first?.stringValue
            guard status?.split(separator: " ").dropFirst().first == "200" else { return nil }
            return propstat.elements(forLocalName: "prop", uri: dav).first
        }
        guard properties.contains(where: { $0.elements(forLocalName: "id", uri: ownCloud).first?.stringValue == ocId }) else {
            return nil
        }
        return properties
    }
}
